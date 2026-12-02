// FineTuneTests/BusEngineIntegrationTests.swift
// S8/S9: AudioEngine on the mix-bus engine, driven through SimulatedHAL. No real tap, aggregate
// or sound is ever created; time is the simulated clock.
import AppKit
import AudioToolbox
import Foundation
import Testing
@testable import FineTune

@MainActor
final class BusEngineFixture {
    let clock = SimClock()
    let hal: SimulatedHAL
    let scheduler: SimScheduler
    let sentinel = BusSentinel()
    let settings: SettingsManager
    let monitor = MockAudioDeviceMonitor()
    let volume: MockDeviceVolumeProviding
    let processes = StubProcessMonitor()
    let engine: AudioEngine
    private(set) var legacyTapsCreated = 0
    private(set) var legacyTapViolations: [String] = []
    private(set) var host: BusEngineHost?
    private var halRef: SimulatedHAL?

    static let spk = AudioDevice(id: 10, uid: "spk", name: "Speakers", icon: nil, supportsAutoEQ: false)
    static let hp = AudioDevice(id: 11, uid: "hp", name: "Headphone Jack", icon: nil, supportsAutoEQ: true)
    static let usb = AudioDevice(id: 12, uid: "usb", name: "USB DAC", icon: nil, supportsAutoEQ: true)
    static let umc = AudioDevice(id: 13, uid: "umc", name: "UMC", icon: nil, supportsAutoEQ: false)

    let music = AudioApp(id: 100, processObjectIDs: [], name: "Music", icon: NSImage(), bundleID: "com.apple.Music")
    let amp = AudioApp(id: 200, processObjectIDs: [], name: "AmpliTube", icon: NSImage(), bundleID: "com.ikmultimedia.AmpliTube5")

    init(devices: [AudioDevice] = [spk, hp, usb, umc], apps: [AudioApp]? = nil, mode: EngineMode = .bus) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BetterTuneBus-\(UUID().uuidString)")
        settings = SettingsManager(directory: dir)
        var config = SimulatedHAL.Config()
        config.seed = 7
        hal = SimulatedHAL(clock: clock, config: config)
        scheduler = SimScheduler(clock: clock)
        for d in devices {
            monitor.addOutputDevice(d)
            _ = hal.addDevice(d.uid)
        }
        hal.setDefault("spk")
        volume = MockDeviceVolumeProviding(deviceMonitor: monitor)
        volume.tracksDefaultChanges = true
        volume.defaultDeviceUID = "spk"
        volume.defaultDeviceID = 10
        processes.activeApps = apps ?? [music]
        let permission = AudioRecordingPermission()
        permission.status = .authorized
        let ids = Dictionary(uniqueKeysWithValues: devices.map { ($0.id, $0.uid) })
        let alive = AliveBox()
        alive.uids = Set(devices.map(\.uid))
        aliveBox = alive
        let box = TapCounter()
        counter = box
        engine = AudioEngine(
            permission: permission, settingsManager: settings, autoEQProfileManager: AutoEQProfileManager(),
            deviceProvider: monitor, processMonitor: processes, deviceVolumeMonitor: volume,
            tapFactory: { app, uids, _ in
                box.created += 1
                return RecordingProcessTapController(app: app, deviceUIDs: uids)
            },
            isAlive: { id in ids[id].map { alive.uids.contains($0) } ?? false },
            startMonitorsAutomatically: false)
        engine.scheduler = scheduler
        engine.busAvailability = { true }
        let sentinel = self.sentinel
        let clock = self.clock
        let hal = self.hal
        let scheduler = self.scheduler
        engine.busHostFactory = { [unowned self] in
            let host = BusEngineHost(.init(
                hal: hal, scheduler: scheduler, halExecutor: InlineBusHALExecutor(), now: { clock.now },
                sentinel: sentinel, runSentinelThread: false,
                eventSource: BusHALEventSource(hal: hal, hop: BusHALEventSource.inline), feederRunsOnTimer: false))
            self.host = host
            return host
        }
        _ = clock.addTicker(firstDue: 0.1, period: 0.1) { [sentinel] t in sentinel.poll(now: t) }
        hal.startMonitor()
        for app in processes.activeApps { addProcess(app) }
        var current = settings.appSettings
        current.engineMode = mode
        settings.appSettings = current
        engine.applyEngineMode()
        engine.applyPersistedSettings()
    }

    private let aliveBox: AliveBox
    private let counter: TapCounter

    var legacyTaps: Int { counter.created }

    func addProcess(_ app: AudioApp, device: String = "spk", amplitude: Float = 0.2) {
        _ = hal.addProcess(pid: app.id, bundle: app.bundleID ?? "x", device: device, amplitude: amplitude)
    }

    func run(_ seconds: Double) {
        var left = seconds
        while left > 1e-9 {
            let step = min(0.05, left)
            clock.run(for: step)
            left -= step
        }
    }

    func settle() {
        var t = 0.0
        while t < 30, !(host?.isQuiescent ?? true) || !(engine.busHost == nil || engine.busHost?.isQuiescent == true) {
            run(0.1); t += 0.1
        }
        run(0.5)
    }

    func makeGroup(_ members: [GroupMember], name: String = "Desk") -> OutputGroup {
        let group = OutputGroup(name: name, members: members, onMemberLoss: .continueWithRemaining, autoActivate: false)
        engine.saveOutputGroup(group)
        return group
    }

    var liveKeys: [String] { (host?.controller.livePlans ?? []).map { $0.key.description } }

    func unplug(_ device: AudioDevice) {
        aliveBox.uids.remove(device.uid)
        monitor.removeOutputDevice(uid: device.uid)
        hal.removeDevice(device.uid)
        monitor.onDeviceDisconnected?(device.uid, device.name)
    }

    func uidsOnAggregates() -> Set<String> {
        Set(hal.liveAggregates.flatMap { $0.spec.subDevices.map { $0.member.rawValue } })
    }
}

nonisolated private final class Clicker: @unchecked Sendable { var position = 0 }
@MainActor private final class SoundBox { var first: [String: TimeInterval] = [:] }
@MainActor private final class TapCounter { var created = 0 }
@MainActor private final class AliveBox { var uids: Set<String> = [] }

@Suite("Bus engine integration")
@MainActor
struct BusEngineIntegrationTests {
    @Test("legacy is the default and --legacy-engine wins over a bus setting")
    func legacyDefault() {
        #expect(BusEngineAvailability.isReady == false)
        #expect(BusEngineAvailability.launchForcesLegacy(arguments: ["BetterTune", "--legacy-engine"]))
        #expect(!BusEngineAvailability.launchForcesLegacy(arguments: ["BetterTune"]))
        #expect(AppSettings().engineMode == .legacy)

        let fix = BusEngineFixture(mode: .legacy)
        #expect(fix.engine.busHost == nil)
        #expect(fix.engine.desiredEngineMode == .legacy)
        #expect(fix.legacyTaps == 1)

        let forced = BusEngineFixture(mode: .bus)
        forced.engine.busAvailability = { false }
        #expect(forced.engine.desiredEngineMode == .legacy)
    }

    @Test("bus mode builds taps only through the controller")
    func busBuildsTapsThroughController() {
        let fix = BusEngineFixture()
        fix.settle()
        #expect(fix.engine.isBusMode)
        #expect(fix.legacyTaps == 0)
        #expect(fix.engine.taps.isEmpty)
        #expect(fix.hal.liveTaps.count == 2, "taps \(fix.hal.liveTaps.count)")  // rest tap + Music
        #expect(fix.liveKeys == ["spk"], "\(fix.liveKeys)")
        #expect(fix.hal.writeLog.writtenDeviceUIDs.isEmpty, "\(fix.hal.writeLog.writtenDeviceUIDs)")
    }

    @Test("group on and off move the system bus")
    func groupOnOff() {
        let fix = BusEngineFixture()
        fix.settle()
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp", delayMs: 23)])
        #expect(fix.engine.activateOutputGroup(group.id))
        fix.settle()
        #expect(fix.liveKeys == ["hp+spk"])
        #expect(fix.engine.taps.isEmpty)
        fix.engine.deactivateOutputGroup()
        fix.settle()
        #expect(fix.liveKeys == ["spk"])
        #expect(fix.legacyTaps == 0)
    }

    @Test("member lane settings of a routed group never leak onto the system bus device")
    func groupRouteDoesNotLeakOntoSystemDevice() {
        let fix = BusEngineFixture()
        // spk is the default output; the group overlaps it.
        let group = fix.makeGroup([GroupMember(deviceUID: "spk", delayMs: 50, isMuted: true), GroupMember(deviceUID: "hp")])
        fix.settings.setAppGroupRoute(group.id, for: "com.apple.Music")
        fix.settle()
        let lane = fix.engine.makeBusState().lanes["spk"]?.settings
        #expect(lane?.delayMs == 0)
        #expect(lane?.gain == 1)
    }

    @Test("a required member lost turns the group off and the bus follows")
    func memberLoss() {
        let fix = BusEngineFixture()
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")])
        #expect(fix.engine.activateOutputGroup(group.id))
        fix.settle()
        #expect(fix.liveKeys == ["hp+spk"])
        fix.unplug(BusEngineFixture.hp)
        fix.settle()
        #expect(fix.engine.activeOutputGroup == nil)
        #expect(fix.liveKeys == ["spk"])
        #expect(!fix.uidsOnAggregates().contains("hp"))
    }

    @Test("an app routed to a group plays in the group bus while another output is the default")
    func routeToGroup() {
        let fix = BusEngineFixture(apps: [], mode: .bus)
        fix.processes.activeApps = [fix.music, fix.amp]
        fix.addProcess(fix.music)
        fix.addProcess(fix.amp)
        let group = fix.makeGroup([GroupMember(deviceUID: "hp"), GroupMember(deviceUID: "usb", delayMs: 30)])
        fix.engine.applyPersistedSettings()
        fix.settle()
        // AmpliTube starts on the Direct list: untapped.
        #expect(fix.engine.isIgnored(identifier: "com.ikmultimedia.AmpliTube5"))
        #expect(fix.liveKeys == ["spk"], "\(fix.liveKeys)")
        // Drag it to Apps and route it to the group.
        fix.engine.unignoreApp("com.ikmultimedia.AmpliTube5")
        fix.settings.addDirectAppOptOut("com.ikmultimedia.AmpliTube5")
        fix.engine.setGroupRoute(for: fix.amp, groupID: group.id)
        fix.settle()
        #expect(Set(fix.liveKeys) == ["spk", "hp+usb"], "\(fix.liveKeys) \(fix.host?.controller.lastResult.errors ?? [])")
        #expect(fix.settings.appGroupRoute(for: "com.ikmultimedia.AmpliTube5") == group.id)
        // The group lanes carry its member settings even though the group is not the default.
        #expect(fix.host?.store.lane("usb").settings.delayMs == 30)
        // The explicit bus never touched the default output's stream, and nothing was written.
        #expect(fix.hal.writeLog.writtenDeviceUIDs.isEmpty, "\(fix.hal.writeLog.writtenDeviceUIDs)")
        #expect(fix.legacyTaps == 0)
        // Back to System Audio.
        fix.engine.setDevice(for: fix.amp, deviceUID: nil)
        fix.settle()
        #expect(fix.liveKeys == ["spk"])
        #expect(fix.settings.appGroupRoute(for: "com.ikmultimedia.AmpliTube5") == nil)
    }

    @Test("guitar scenario: performance mode keeps the group playing and never touches the UMC")
    func guitarScenario() {
        let fix = BusEngineFixture(apps: [], mode: .bus)
        let rec = AudioApp(id: 300, processObjectIDs: [], name: "Recorder", icon: NSImage(), bundleID: "com.test.recorder")
        fix.processes.activeApps = [fix.music, fix.amp, rec]
        fix.addProcess(fix.music)
        fix.addProcess(fix.amp, device: "umc")
        fix.addProcess(rec, device: "umc")
        var s = fix.settings.appSettings
        s.performanceModeAutoDeviceUIDs = ["umc"]
        fix.settings.appSettings = s
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp", delayMs: 23)])
        #expect(fix.engine.activateOutputGroup(group.id))
        fix.engine.applyPersistedSettings()
        fix.processes.inputRunningPIDs = [300]
        fix.processes.onInputActivityChanged?([300])
        fix.settle()
        #expect(fix.liveKeys == ["hp+spk"], "\(fix.liveKeys)")

        fix.engine.setPerformanceMode(true)
        fix.settle()
        // Group playback continues on both members with its alignment.
        #expect(fix.liveKeys == ["hp+spk"], "\(fix.liveKeys)")
        #expect(fix.host?.store.lane("hp").settings.delayMs == 23)
        #expect(!fix.hal.liveTaps.isEmpty)
        #expect(fix.legacyTaps == 0)
        // The input app and the Direct-list amp stay direct; the UMC is never touched.
        let dispositions = fix.host?.controller.lastResult.dispositions ?? [:]
        #expect(dispositions[BusAppIdentity("com.test.recorder")] == .direct)
        #expect(dispositions[BusAppIdentity("com.ikmultimedia.AmpliTube5")] == .direct)
        #expect(!fix.uidsOnAggregates().contains("umc"))
        #expect(!fix.hal.liveTaps.contains { $0.spec.source.rawValue == "umc" })
        #expect(fix.hal.writeLog.writtenDeviceUIDs.isEmpty)

        fix.engine.setPerformanceMode(false)
        fix.settle()
        #expect(fix.liveKeys == ["hp+spk"], "\(fix.liveKeys)")
        #expect(!fix.uidsOnAggregates().contains("umc"))
        #expect(!fix.hal.liveTaps.contains { $0.spec.source.rawValue == "umc" })
        #expect(fix.hal.writeLog.writtenDeviceUIDs.isEmpty)
    }

    @Test("performance mode bypasses tonal DSP on the bus and restores it exactly")
    func performanceDSPBypass() {
        let fix = BusEngineFixture()
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")])
        #expect(fix.engine.activateOutputGroup(group.id))
        fix.settle()
        let store = fix.host!.store
        let id = BusAppIdentity("com.apple.Music")
        var eq = EQSettings(isEnabled: true)
        eq.bandGains[0] = 3
        fix.engine.setEQSettings(eq, for: fix.music)
        fix.engine.setMasterEQ(eq)
        fix.engine.setGroupMemberEQ(eq, groupID: group.id, deviceUID: "spk")
        fix.settings.setAppLevelerEnabled(true, for: "com.apple.Music")
        var s = fix.settings.appSettings
        s.loudnessCompensationEnabled = true
        s.loudnessEqualizationEnabled = true
        fix.settings.appSettings = s
        fix.engine.setVolume(for: fix.music, to: 0.5)
        fix.engine.setMute(for: fix.music, to: false)
        fix.engine.busSync()
        #expect(store.app(id).eq.isEnabled && store.master.eq.isEnabled)
        #expect(store.lane("spk").settings.deviceEQ.isEnabled)

        fix.engine.setPerformanceMode(true)
        #expect(!store.app(id).eq.isEnabled)
        #expect(!store.app(id).leveler.enabled)
        #expect(!store.master.eq.isEnabled)
        #expect(!store.master.leveler.enabled)
        #expect(!store.lane("spk").settings.deviceEQ.isEnabled)
        #expect(!store.lane("spk").settings.loudnessCompensationEnabled)
        #expect(store.app(id).volume == 0.5, "volume is kept")

        fix.engine.setPerformanceMode(false)
        #expect(store.app(id).eq.isEnabled)
        #expect(store.app(id).leveler.enabled)
        #expect(store.master.eq.isEnabled)
        #expect(store.master.leveler.enabled)
        #expect(store.lane("spk").settings.deviceEQ.isEnabled)
        #expect(store.lane("spk").settings.loudnessCompensationEnabled)
    }

    @Test("settings reach the parameter store, not taps")
    func parametersGoToTheStore() {
        let fix = BusEngineFixture()
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp", delayMs: 23, isMuted: true)])
        #expect(fix.engine.activateOutputGroup(group.id))
        fix.settle()
        let store = fix.host!.store
        let id = BusAppIdentity("com.apple.Music")

        fix.engine.setVolume(for: fix.music, to: 0.5)
        fix.engine.setBoost(for: fix.music, to: .x2)
        fix.engine.setMute(for: fix.music, to: true)
        #expect(store.app(id).volume == 0.5)
        #expect(store.app(id).boost == 2)
        #expect(store.app(id).isMuted)

        fix.settings.setAppBalance(-0.5, for: "com.apple.Music")
        fix.settings.setAppLevelerEnabled(true, for: "com.apple.Music")
        #expect(store.app(id).balance == -0.5)
        #expect(store.app(id).leveler.enabled)

        var eq = EQSettings(isEnabled: true)
        eq.bandGains[0] = 3
        fix.engine.setEQSettings(eq, for: fix.music)
        #expect(store.app(id).eq.isEnabled)

        fix.engine.setMasterVolume(0.4)
        #expect(store.master.volume == 0.4)
        fix.engine.setMasterMuted(true)
        #expect(store.master.isMuted)
        fix.engine.setMasterEQ(eq)
        #expect(store.master.eq.isEnabled)

        // Lane: member delay and mute, device EQ and balance.
        #expect(store.lane("hp").settings.delayMs == 23)
        #expect(store.lane("hp").settings.gain == 0)
        fix.engine.setGroupMemberEQ(eq, groupID: group.id, deviceUID: "spk")
        #expect(store.lane("spk").settings.deviceEQ.isEnabled)
        fix.settings.setDeviceBalance(0.25, for: "spk")
        #expect(store.lane("spk").balance == 0.25)
        fix.engine.setSoloedDevice("spk")
        #expect(store.lane("hp").settings.gain == 0)
        fix.engine.updateGroupMember(groupID: group.id, member: GroupMember(deviceUID: "hp", delayMs: 40, trimDB: -6))
        #expect(store.lane("hp").settings.delayMs == 40)

        // Group master and ducking.
        fix.engine.setDuckedForTestTone(true)
        #expect(store.master.groupVolume == 0)
        fix.engine.setDuckedForTestTone(false)
        #expect(store.master.groupVolume == 1)
        #expect(fix.legacyTaps == 0)
    }

    @Test("a device's balance reaches its lane live, with no group")
    func deviceBalanceReachesSingleDeviceLane() {
        let fix = BusEngineFixture()
        fix.settle()
        let store = fix.host!.store
        fix.settings.setDeviceBalance(-0.5, for: "spk")
        #expect(store.lane("spk").balance == -0.5)
        fix.settings.setDeviceBalance(0, for: "spk")
        #expect(store.lane("spk").balance == 0)
    }

    @Test("bus lane EQ is the member's group EQ while the group is active")
    func busLaneUsesMemberEQ() {
        let fix = BusEngineFixture()
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")])
        let deviceEQ = EQSettings(bandGains: [3, 0, 0, 0, 0, 0, 0, 0, 0, 0])
        let memberEQ = EQSettings(bandGains: [0, 0, 0, 0, 0, 0, 0, 0, 0, -4])
        fix.engine.setDeviceEQ(deviceEQ, for: "hp")
        fix.engine.setGroupMemberEQ(memberEQ, groupID: group.id, deviceUID: "hp")
        #expect(fix.engine.activateOutputGroup(group.id))
        fix.settle()
        let store = fix.host!.store
        #expect(store.lane("hp").settings.deviceEQ == memberEQ)
        fix.engine.setGroupMemberEQ(EQSettings(bandGains: [1, 0, 0, 0, 0, 0, 0, 0, 0, 0]), groupID: group.id, deviceUID: "hp")
        #expect(store.lane("hp").settings.deviceEQ.bandGains[0] == 1)
        fix.engine.deactivateOutputGroup()
        fix.settle()
        #expect(store.lane("hp").settings.deviceEQ == deviceEQ)
    }

    @Test("bus lane trim follows the group volume between balance points")
    func busLaneFollowsBalancePoints() {
        let fix = BusEngineFixture()
        fix.volume.volumes[BusEngineFixture.spk.id] = 0.2
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")])
        #expect(fix.engine.activateOutputGroup(group.id))
        fix.settle()
        let store = fix.host!.store
        fix.engine.setMemberTrim(groupID: group.id, deviceUID: "spk", db: -6)
        fix.volume.volumes[BusEngineFixture.spk.id] = 0.6
        fix.volume.onVolumeChanged?(BusEngineFixture.spk.id, 0.6)
        fix.engine.setMemberTrim(groupID: group.id, deviceUID: "spk", db: 0)
        #expect(abs(store.lane("spk").settings.gain - 1) < 1e-3)

        fix.volume.volumes[BusEngineFixture.spk.id] = 0.4
        fix.volume.onVolumeChanged?(BusEngineFixture.spk.id, 0.4)
        #expect(abs(store.lane("spk").settings.gain - powf(10, -3 / 20)) < 1e-3)
        #expect(abs(store.lane("hp").settings.gain - 1) < 1e-3)
    }

    @Test("the metronome reaches both lanes with lane delay and member mute applied")
    func metronomeThroughGroup() {
        let fix = BusEngineFixture(apps: [], mode: .bus)
        fix.processes.activeApps = []
        let group = fix.makeGroup([
            GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp", delayMs: 40),
            GroupMember(deviceUID: "usb", isRequired: false, isMuted: true),
        ])
        #expect(fix.engine.activateOutputGroup(group.id))
        fix.settle()
        #expect(fix.liveKeys == ["hp+spk+usb"])

        let clicker = Clicker()
        let started = fix.clock.now
        let sounds = SoundBox()
        _ = fix.clock.addTicker(firstDue: started + 0.005, period: 0.005) { [weak fix] t in
            guard let fix else { return }
            MainActor.assumeIsolated {
                fix.host?.stepInternalFeeder()
                for a in fix.hal.liveAggregates {
                    for (uid, p) in a.lastPeak where p.peak > 0.01 && sounds.first[uid] == nil && t - p.time < 0.02 { sounds.first[uid] = p.time }
                }
            }
        }
        let ok = fix.engine.startBusInternal { mono, frames, _ in
            for i in 0..<frames {
                let n = clicker.position + i
                mono[i] = (n >= 800 && n < 880) ? 0.5 : 0  // one click 0.1 s after the stream starts
            }
            clicker.position += frames
        }
        #expect(ok)
        fix.run(1)
        let firstSound = sounds.first
        let spk = firstSound["spk"]
        let hp = firstSound["hp"]
        #expect(spk != nil && hp != nil)
        if let spk, let hp { #expect(hp - spk >= 0.03, "hp is delayed by its lane: \(hp - spk)") }
        #expect(firstSound["usb"] == nil, "a muted member stays silent")
        #expect(fix.legacyTaps == 0)

        // Stopping releases the source.
        fix.engine.stopBusInternal()
        #expect(fix.host?.isInternalActive == false)
    }

    @Test("the feeder keeps about two IO cycles queued and writes zeros between clicks")
    func feederQueueDepth() {
        let fix = BusEngineFixture(apps: [], mode: .bus)
        fix.processes.activeApps = []
        fix.settle()
        #expect(fix.engine.startBusInternal { mono, frames, _ in for i in 0..<frames { mono[i] = 0 } })
        fix.host?.stepInternalFeeder()
        let cycle = fix.host?.controller.io(for: BusKey(members: ["spk"]))?.cycleFrames ?? 0
        let queued = fix.host?.internalQueuedFrames ?? 0
        #expect(cycle > 0)
        #expect(queued >= min(2 * cycle, BusInternalFeeder.maxTargetFrames) - 1)
        #expect(queued <= max(2 * cycle, BusInternalFeeder.minTargetFrames) + BusInternalFeeder.chunkFrames)
    }

    @Test("switching modes live tears one engine down completely before building the other")
    func modeSwitch() {
        let fix = BusEngineFixture()
        fix.settle()
        #expect(fix.engine.isBusMode)
        #expect(!fix.hal.liveAggregates.isEmpty)

        var current = fix.settings.appSettings
        current.engineMode = .legacy
        fix.settings.appSettings = current
        fix.engine.engineModeChanged()
        fix.run(5)
        #expect(fix.engine.busHost == nil)
        #expect(fix.hal.liveTaps.isEmpty)
        #expect(fix.hal.liveAggregates.isEmpty)
        #expect(fix.legacyTaps == 1, "legacy engine built its tap after the bus was gone")

        current.engineMode = .bus
        fix.settings.appSettings = current
        fix.engine.engineModeChanged()
        fix.settle()
        #expect(fix.engine.isBusMode)
        #expect(fix.engine.taps.isEmpty, "legacy taps were invalidated before the bus started")
        #expect(fix.hal.liveTaps.count == 2)
        // Quit: everything is destroyed at once.
        fix.engine.stop()
        fix.run(1)
        #expect(fix.engine.busHost == nil)
        #expect(fix.hal.liveTaps.isEmpty)
        #expect(fix.hal.liveAggregates.isEmpty)
    }

    @Test("a bus that gives up falls back to legacy taps for its apps after teardown")
    func legacyFallback() {
        let fix = BusEngineFixture()
        fix.hal.failAlways("createTap")
        fix.engine.busSync()
        fix.run(120)
        #expect(fix.hal.liveTaps.isEmpty)
        #expect(fix.legacyTaps >= 1, "L4 started legacy taps")
        #expect(fix.engine.taps[100] != nil)
        // Leaving bus mode drops the fallback bookkeeping.
        var current = fix.settings.appSettings
        current.engineMode = .legacy
        fix.settings.appSettings = current
        fix.engine.engineModeChanged()
        fix.run(5)
        #expect(fix.engine.busFallback.isEmpty)
    }

    @Test("effects controls follow whether any bus still runs the engine")
    func effectsGateFollowsLadder() {
        let fix = BusEngineFixture()
        let model = EffectsUIModel.shared(for: fix.settings)
        #expect(model.busRunning)
        fix.hal.failAlways("createTap")
        fix.engine.busSync()
        fix.run(120)
        #expect(fix.host?.controller.statuses.first?.level == .legacy)
        #expect(!model.busRunning)
        fix.hal.clearFailures()
        fix.host?.controller.retryFailed()
        fix.settle()
        fix.engine.busSync()
        #expect(model.busRunning)
    }

    @Test("settings schema: group routes round-trip and old files still decode")
    func settingsSchema() throws {
        var s = SettingsManager.Settings()
        let id = UUID()
        s.appGroupRoutes["com.apple.Music"] = id
        let data = try JSONEncoder().encode(s)
        let decoded = try JSONDecoder().decode(SettingsManager.Settings.self, from: data)
        #expect(decoded.appGroupRoutes["com.apple.Music"] == id)
        #expect(decoded.version == 19)
        let old = try JSONDecoder().decode(SettingsManager.Settings.self, from: Data("{\"version\": 16}".utf8))
        #expect(old.appGroupRoutes.isEmpty)
        let bad = try JSONDecoder().decode(SettingsManager.Settings.self, from: Data("{\"appGroupRoutes\": 5}".utf8))
        #expect(bad.appGroupRoutes.isEmpty)
    }

    @Test("a route to a deleted group disappears")
    func deletedGroupRoute() {
        let fix = BusEngineFixture(mode: .legacy)
        let group = fix.makeGroup([GroupMember(deviceUID: "hp"), GroupMember(deviceUID: "usb")])
        fix.engine.setGroupRoute(for: fix.music, groupID: group.id)
        #expect(fix.settings.appGroupRoute(for: "com.apple.Music") == group.id)
        fix.engine.deleteOutputGroup(group.id)
        #expect(fix.settings.appGroupRoute(for: "com.apple.Music") == nil)
    }
}

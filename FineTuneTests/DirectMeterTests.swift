// FineTuneTests/DirectMeterTests.swift
// Direct-app level meters: listen-only tap and aggregate shape, which apps get a meter, the
// create/destroy lifecycle, and orphan naming. Fakes only: no tap, aggregate or sound is created.
import AppKit
import AudioToolbox
import Foundation
import Testing
@testable import FineTune

@Suite("Direct meter: description and policy")
struct DirectMeterShapeTests {
    @Test("the tap is unmuted, private, a stereo mixdown of only that app")
    func tapDescription() {
        let spec = MeterTapSpec(processes: [41, 42])
        let d = spec.makeDescription()
        #expect(d.muteBehavior == .unmuted)
        #expect(d.isPrivate)
        #expect(d.isMixdown)
        #expect(d.processes.map { UInt32($0) } == [41, 42])
        #expect(d.uuid == spec.uuid)
    }

    @Test("the aggregate is private, carries only the tap, and has no sub-device, main or clock device")
    func aggregateDescription() {
        let tap = UUID()
        let d = MeterAggregateSpec(name: "BetterTune-meter-1-2", tapUUID: tap).makeDescription()
        #expect(d[kAudioAggregateDeviceIsPrivateKey] as? Bool == true)
        #expect((d[kAudioAggregateDeviceSubDeviceListKey] as? [[String: Any]])?.isEmpty == true)
        #expect(d[kAudioAggregateDeviceMainSubDeviceKey] == nil)
        #expect(d[kAudioAggregateDeviceClockDeviceKey] == nil)
        let taps = d[kAudioAggregateDeviceTapListKey] as? [[String: Any]]
        #expect(taps?.count == 1)
        #expect(taps?.first?[kAudioSubTapUIDKey] as? String == tap.uuidString)
    }

    private func input(running: Bool = true, performance: Bool = false, call: Bool = false,
                       protectedDevice: Bool = false, own: Bool = false, hidden: Bool = false) -> DirectMeterInput {
        DirectMeterInput(isRunningOutput: running, performanceModeActive: performance, isCallApp: call,
                         onProtectedDevice: protectedDevice, isOwnProcess: own, isHidden: hidden)
    }

    @Test("a playing Direct app gets a meter")
    func playing() { #expect(DirectMeterPolicy.allows(input())) }

    @Test("stopped, performance mode, call app, protected device, own process and hidden apps get none")
    func exclusions() {
        #expect(!DirectMeterPolicy.allows(input(running: false)))
        #expect(!DirectMeterPolicy.allows(input(performance: true)))
        #expect(!DirectMeterPolicy.allows(input(call: true)))
        #expect(!DirectMeterPolicy.allows(input(protectedDevice: true)))
        #expect(!DirectMeterPolicy.allows(input(own: true)))
        #expect(!DirectMeterPolicy.allows(input(hidden: true)))
    }

    @Test("the call rules cover FaceTime, Zoom, Teams and Discord")
    func callRules() {
        let rules = DirectAppRules.default
        for id in ["com.apple.FaceTime", "us.zoom.xos", "com.microsoft.teams2", "com.hnc.Discord"] {
            #expect(rules.rule(for: id)?.category == .call)
        }
        #expect(rules.rule(for: "com.apple.logic10")?.category == .daw)
    }

    @Test("level model: peak over every channel, smoothed like the legacy tap")
    func levelModel() {
        #expect(MeterLevel.smooth(previous: 0, rawPeak: 1) == MeterLevel.smoothingFactor)
        #expect(MeterLevel.smooth(previous: 0.5, rawPeak: 5) == 0.5 + MeterLevel.smoothingFactor * 0.5)
        var left: [Float] = [0.1, -0.2]
        var right: [Float] = [0.05, -0.6]
        left.withUnsafeMutableBytes { l in
            right.withUnsafeMutableBytes { r in
                let list = AudioBufferList.allocate(maximumBuffers: 2)
                defer { free(list.unsafeMutablePointer) }
                list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 8, mData: l.baseAddress)
                list[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 8, mData: r.baseAddress)
                #expect(MeterLevel.peak(of: UnsafePointer(list.unsafeMutablePointer)) == 0.6)
            }
        }
    }
}

@Suite("Direct meter: cleanup naming")
struct DirectMeterNameTests {
    @Test("a meter aggregate name round-trips and names its owner")
    func classify() {
        let name = BusAggregateName.makeMeter(ownerPID: 4242, target: 77)
        #expect(name == "BetterTune-meter-4242-77")
        #expect(BusAggregateName.classify(name) == .meter(ownerPID: 4242, target: 77))
    }

    @Test("malformed meter names are legacy leftovers, never a guessed owner")
    func malformed() {
        for name in ["BetterTune-meter-", "BetterTune-meter-x-1", "BetterTune-meter-5", "BetterTune-meter-0-1", "BetterTune-meter-5-1-2"] {
            #expect(BusAggregateName.classify(name) == .legacy)
        }
    }

    @Test("the sweep destroys a dead owner's meter aggregate, keeps a live or own one")
    func sweep() {
        let name = BusAggregateName.makeMeter(ownerPID: 900, target: 5)
        #expect(OrphanSweepPolicy.shouldDestroy(name: name, ownPID: 1, otherInstanceRunning: false, isPIDAlive: { _ in false }))
        #expect(!OrphanSweepPolicy.shouldDestroy(name: name, ownPID: 1, otherInstanceRunning: false, isPIDAlive: { _ in true }))
        #expect(!OrphanSweepPolicy.shouldDestroy(name: name, ownPID: 900, otherInstanceRunning: false, isPIDAlive: { _ in false }))
    }
}

@Suite("Direct meter: lifecycle")
@MainActor
struct DirectMeterLifecycleTests {
    private func make() -> (DirectMeterManager, FakeAudioHAL) {
        let hal = FakeAudioHAL()
        return (DirectMeterManager(hal: hal, ownerPID: 321, executor: { $0() }), hal)
    }

    @Test("a wanted app gets one tap, one aggregate and a started IO proc; nothing is written to hardware")
    func create() {
        let (manager, hal) = make()
        manager.reconcile([.init(pid: 10, processObjects: [501])])
        #expect(manager.activePIDs == [10])
        #expect(hal.liveTaps.count == 1 && hal.liveAggregates.count == 1 && hal.liveIOProcs.count == 1)
        #expect(hal.calls.contains("start"))
        #expect(hal.createdMeterTapSpecs.first?.processes == [501])
        #expect(hal.createdMeterAggregateSpecs.first?.name == "BetterTune-meter-321-10")
        #expect(hal.createdTapSpecs.isEmpty && hal.createdAggregateSpecs.isEmpty)  // never the muting paths
        #expect(hal.writeLog.records.isEmpty)  // no sample rate, buffer size or stream usage write
        #expect(manager.level(for: 10) == 0)
    }

    @Test("when the app stops, everything is destroyed in order: stop, IO proc, aggregate, tap")
    func destroyOnStop() {
        let (manager, hal) = make()
        manager.reconcile([.init(pid: 10, processObjects: [501])])
        manager.reconcile([])
        #expect(manager.activePIDs.isEmpty)
        #expect(manager.level(for: 10) == nil)
        #expect(hal.liveTaps.isEmpty && hal.liveAggregates.isEmpty && hal.liveIOProcs.isEmpty)
        let tail = hal.calls.suffix(4)
        #expect(Array(tail) == ["stop", "destroyIOProc", "destroyAggregate", "destroyTap"])
    }

    @Test("one meter per playing app, repeated passes change nothing, a new app adds one")
    func perApp() {
        let (manager, hal) = make()
        let a = DirectMeterManager.Target(pid: 10, processObjects: [501])
        let b = DirectMeterManager.Target(pid: 11, processObjects: [502])
        manager.reconcile([a])
        manager.reconcile([a])
        #expect(hal.liveTaps.count == 1)
        manager.reconcile([a, b])
        #expect(hal.liveTaps.count == 2 && hal.liveAggregates.count == 2)
        manager.reconcile([b])
        #expect(manager.activePIDs == [11] && hal.liveTaps.count == 1)
    }

    @Test("a failed build leaves nothing behind and is not retried every pass")
    func failure() {
        let (manager, hal) = make()
        hal.failNext("createMeterAggregate")
        let t = DirectMeterManager.Target(pid: 10, processObjects: [501])
        manager.reconcile([t])
        #expect(hal.liveTaps.isEmpty && hal.liveAggregates.isEmpty)
        manager.reconcile([t])  // sees the failure, drops the slot
        manager.reconcile([t])
        #expect(hal.calls.filter { $0 == "createMeterTap" }.count == 1)
        manager.reconcile([])  // app stopped: next start tries again
        manager.reconcile([t])
        #expect(hal.liveTaps.count == 1)
    }

    @Test("quitting destroys the meters on the calling thread")
    func stopAllBlocking() {
        let (manager, hal) = make()
        manager.reconcile([.init(pid: 10, processObjects: [501]), .init(pid: 11, processObjects: [502])])
        manager.stopAllBlocking()
        #expect(hal.liveTaps.isEmpty && hal.liveAggregates.isEmpty)
    }
}

@Suite("Direct meter: engine targets")
@MainActor
struct DirectMeterEngineTests {
    private let amp = AudioApp(id: 200, processObjectIDs: [701], name: "AmpliTube", icon: NSImage(), bundleID: "com.ikmultimedia.AmpliTube5")
    private let zoom = AudioApp(id: 201, processObjectIDs: [702], name: "Zoom", icon: NSImage(), bundleID: "us.zoom.xos")
    private let music = AudioApp(id: 202, processObjectIDs: [703], name: "Music", icon: NSImage(), bundleID: "com.apple.Music")

    private func makeEngine() -> (AudioEngine, SettingsManager, StubProcessMonitor, FakeAudioHAL) {
        let settings = SettingsManager(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let monitor = MockAudioDeviceMonitor()
        monitor.addOutputDevice(AudioDevice(id: 13, uid: "umc", name: "UMC", icon: nil, supportsAutoEQ: false))
        let processes = StubProcessMonitor()
        processes.activeApps = [amp, zoom, music]
        let permission = AudioRecordingPermission()
        permission.status = .authorized
        let engine = AudioEngine(
            permission: permission, settingsManager: settings, autoEQProfileManager: AutoEQProfileManager(),
            deviceProvider: monitor, processMonitor: processes,
            deviceVolumeMonitor: MockDeviceVolumeProviding(deviceMonitor: monitor), startMonitorsAutomatically: false)
        let hal = FakeAudioHAL()
        engine.directMeters = DirectMeterManager(hal: hal, executor: { $0() })
        engine.meterProcessRunning = { _ in true }
        engine.meterProcessDevices = { _ in [] }
        for app in [amp, zoom] {
            settings.ignoreApp(app.persistenceIdentifier, info: IgnoredAppInfo(
                persistenceIdentifier: app.persistenceIdentifier, displayName: app.name, bundleID: app.bundleID))
        }
        return (engine, settings, processes, hal)
    }

    @Test("playing Direct apps get a meter, call apps and tapped (Sounds) apps do not")
    func targets() {
        let (engine, _, _, hal) = makeEngine()
        engine.directMeterSweep()
        #expect(engine.directMeters?.activePIDs == [amp.id])
        #expect(hal.liveTaps.count == 1)
        #expect(engine.directMeterLevel(forIdentifier: amp.persistenceIdentifier) == 0)
        #expect(engine.directMeterLevel(forIdentifier: zoom.persistenceIdentifier) == nil)
        #expect(engine.directMeterLevel(forIdentifier: music.persistenceIdentifier) == nil)
    }

    @Test("stopping output destroys the meter")
    func stops() {
        let (engine, _, _, hal) = makeEngine()
        engine.directMeterSweep()
        engine.meterProcessRunning = { _ in false }
        engine.directMeterSweep()
        #expect(engine.directMeters?.activePIDs.isEmpty == true)
        #expect(hal.liveTaps.isEmpty && hal.liveAggregates.isEmpty)
    }

    @Test("leaving Direct, hiding the app, or a protected output device removes the meter")
    func leavesAndProtected() {
        let (engine, settings, _, hal) = makeEngine()
        engine.directMeterSweep()
        settings.setAppHidden(amp.persistenceIdentifier, hidden: true)
        engine.directMeterSweep()
        #expect(hal.liveTaps.isEmpty)
        settings.setAppHidden(amp.persistenceIdentifier, hidden: false)
        engine.directMeterSweep()
        #expect(hal.liveTaps.count == 1)
        settings.unignoreApp(amp.persistenceIdentifier)
        engine.directMeterSweep()
        #expect(hal.liveTaps.isEmpty)
    }

    @Test("an app playing to a protected device gets no meter")
    func protectedDevice() {
        let (engine, settings, _, hal) = makeEngine()
        var s = settings.appSettings
        s.performanceModeAutoDeviceUIDs = ["umc"]
        settings.appSettings = s
        engine.meterProcessDevices = { _ in [13] }
        engine.directMeterSweep()
        #expect(hal.liveTaps.isEmpty)
        engine.meterProcessDevices = { _ in [99] }
        engine.directMeterSweep()
        #expect(hal.liveTaps.count == 1)
    }

    @Test("performance mode tears the meters down at once and keeps them off")
    func performanceMode() {
        let (engine, _, _, hal) = makeEngine()
        engine.directMeterSweep()
        #expect(hal.liveTaps.count == 1)
        engine.setPerformanceMode(true)
        #expect(hal.liveTaps.isEmpty && hal.liveAggregates.isEmpty)
        engine.directMeterSweep()
        #expect(hal.liveTaps.isEmpty)
        engine.setPerformanceMode(false)
        engine.directMeterSweep()
        #expect(hal.liveTaps.count == 1)
    }

    @Test("without enableDirectMeters nothing is created")
    func off() {
        let (engine, _, _, hal) = makeEngine()
        engine.directMeters = nil
        engine.directMeterSweep()
        #expect(hal.liveTaps.isEmpty)
        #expect(engine.directMeterLevel(forIdentifier: amp.persistenceIdentifier) == nil)
    }
}

// FineTuneTests/AlertSourceTests.swift
// The alert daemon (systemsoundserverd) as a source of its own. Mock taps only: no real tap is
// created and no sound plays.
import AppKit
import AudioToolbox
import Foundation
import Testing
@testable import FineTune

@MainActor
private final class AlertFixture {
    let engine: AudioEngine
    let settings: SettingsManager
    let processes = StubProcessMonitor()
    let volume: MockDeviceVolumeProviding
    let monitor = MockAudioDeviceMonitor()
    private(set) var taps: [RecordingProcessTapController] = []

    let spk = AudioDevice(id: 10, uid: "spk", name: "Speakers", icon: nil, supportsAutoEQ: false)
    let hp = AudioDevice(id: 11, uid: "hp", name: "Headphones", icon: nil, supportsAutoEQ: false)
    let music = AudioApp(id: 100, processObjectIDs: [], name: "Music", icon: NSImage(), bundleID: "com.apple.Music")

    init() {
        settings = SettingsManager(directory: FileManager.default.temporaryDirectory.appendingPathComponent("AlertSource-\(UUID().uuidString)"))
        monitor.addOutputDevice(spk)
        monitor.addOutputDevice(hp)
        volume = MockDeviceVolumeProviding(deviceMonitor: monitor)
        volume.defaultDeviceUID = "spk"
        volume.defaultDeviceID = 10
        let permission = AudioRecordingPermission()
        permission.status = .authorized
        let box = TapLog()
        log = box
        engine = AudioEngine(
            permission: permission, settingsManager: settings, autoEQProfileManager: AutoEQProfileManager(),
            deviceProvider: monitor, processMonitor: processes, deviceVolumeMonitor: volume,
            tapFactory: { app, uids, _ in
                let tap = RecordingProcessTapController(app: app, deviceUIDs: uids)
                box.taps.append(tap)
                return tap
            },
            startMonitorsAutomatically: false)
        processes.activeApps = [music]
    }

    private let log: TapLog
    var created: [RecordingProcessTapController] { log.taps }
    var alertTaps: [RecordingProcessTapController] { log.taps.filter { $0.app.isAlertSource } }

    func startDaemon(pid: pid_t = 777) -> AudioApp {
        let app = AudioApp.alertSource(pid: pid)
        processes.alertApp = app
        engine.applyPersistedSettings()
        return app
    }
}

@MainActor private final class TapLog { var taps: [RecordingProcessTapController] = [] }

/// The re-route runs in a Task; a fixed sleep was too short when the full suite ran in parallel.
/// Polls the main actor until the condition holds (or 2 s pass, and the #expect reports it).
@MainActor private func waitUntil(_ condition: () -> Bool) async {
    for _ in 0..<200 where !condition() {
        try? await Task.sleep(for: .milliseconds(10))
    }
}

@Suite("Alert sounds as a source")
@MainActor
struct AlertSourceTests {
    @Test("the alert source never reaches the displayable apps")
    func hiddenFromLists() {
        let fix = AlertFixture()
        _ = fix.startDaemon()
        #expect(fix.engine.apps.allSatisfy { !$0.isAlertSource })
        #expect(fix.engine.displayableApps.allSatisfy { $0.id != AudioApp.alertSourceIdentifier })
        #expect(fix.engine.directAppInfos.isEmpty)
    }

    @Test("untouched alerts stay untapped; a boost taps the idle daemon on the default output")
    func tappedWhileIdle() {
        let fix = AlertFixture()
        let app = fix.startDaemon()
        #expect(fix.alertTaps.isEmpty)
        fix.engine.setAlertBoost(.x2)
        #expect(fix.alertTaps.count == 1)
        #expect(fix.engine.taps[app.id]?.currentDeviceUIDs == ["spk"])
        fix.engine.setAlertBoost(.x1)
        #expect(fix.engine.taps[app.id] == nil)
    }

    @Test("boost and EQ reach the alert tap")
    func boostAndEQ() {
        let fix = AlertFixture()
        let app = fix.startDaemon()
        fix.engine.setAlertBoost(.x2)
        #expect(fix.engine.taps[app.id]?.volume == 2)
        var eq = EQSettings()
        eq.isEnabled = true
        fix.engine.setAlertEQSettings(eq)
        #expect(fix.alertTaps[0].events.contains(.updateEQSettings(eq)))
        #expect(fix.engine.alertBoost == .x2)
        #expect(fix.engine.alertEQSettings.isEnabled)
    }

    @Test("saved boost and EQ are in the first activation")
    func savedSettingsApplyFromFirstSample() {
        let fix = AlertFixture()
        fix.settings.setBoost(for: AudioApp.alertSourceIdentifier, to: .x3)
        var eq = EQSettings()
        eq.isEnabled = true
        fix.settings.setEQSettings(eq, for: AudioApp.alertSourceIdentifier)
        let app = fix.startDaemon()
        #expect(fix.engine.taps[app.id]?.volume == 3)
        if case .activate(let snap)? = fix.alertTaps.first?.events.first {
            #expect(snap.eqSettings.isEnabled)
        } else {
            Issue.record("no activate event")
        }
    }

    @Test("an explicit system device wins over the default and follows changes")
    func explicitSystemDevice() async {
        let fix = AlertFixture()
        fix.volume.isSystemFollowingDefault = false
        fix.volume.systemDeviceUID = "hp"
        fix.settings.setBoost(for: AudioApp.alertSourceIdentifier, to: .x2)
        let app = fix.startDaemon()
        #expect(fix.engine.taps[app.id]?.currentDeviceUIDs == ["hp"])

        fix.volume.systemDeviceUID = "spk"
        fix.engine.alertRouteChanged()
        await waitUntil { fix.engine.taps[app.id]?.currentDeviceUIDs == ["spk"] }
        #expect(fix.engine.taps[app.id]?.currentDeviceUIDs == ["spk"])

        fix.volume.isSystemFollowingDefault = true
        fix.volume.defaultDeviceUID = "hp"
        fix.engine.alertRouteChanged()
        await waitUntil { fix.engine.taps[app.id]?.currentDeviceUIDs == ["hp"] }
        #expect(fix.engine.taps[app.id]?.currentDeviceUIDs == ["hp"])
        #expect(fix.engine.followsDefault.contains(app.id))
    }

    @Test("a restarted daemon (new pid) gets a fresh tap and the old one is dropped")
    func daemonRestart() {
        let fix = AlertFixture()
        fix.settings.setBoost(for: AudioApp.alertSourceIdentifier, to: .x2)
        let first = fix.startDaemon(pid: 777)
        let old = fix.engine.taps[first.id]
        let second = fix.startDaemon(pid: 888)
        #expect(fix.engine.taps[first.id] == nil)
        #expect(old?.app.id == first.id)
        #expect(fix.engine.taps[second.id] != nil)
        #expect(fix.alertTaps.count == 2)
    }

    @Test("an ignored alert source stays untapped")
    func ignoredStaysUntapped() {
        let fix = AlertFixture()
        fix.settings.ignoreApp(AudioApp.alertSourceIdentifier, info: IgnoredAppInfo(persistenceIdentifier: AudioApp.alertSourceIdentifier, displayName: "Alert Sounds", bundleID: AudioApp.alertSourceIdentifier))
        _ = fix.startDaemon()
        #expect(fix.alertTaps.isEmpty)
    }
}

@Suite("Alert sounds on the mix bus")
@MainActor
struct AlertSourceBusTests {
    @Test("a configured alert source gets a slot and the rest tap excludes it")
    func slotAndRestExclusion() {
        let fix = BusEngineFixture()
        let alert = AudioApp.alertSource(pid: 777)
        fix.processes.alertApp = alert
        fix.addProcess(alert)
        fix.engine.setAlertBoost(.x2)
        fix.settle()

        let identity = BusAppIdentity(AudioApp.alertSourceIdentifier)
        let result = fix.host?.controller.lastResult
        #expect(result?.dispositions[identity] == .slot(BusKey(members: ["spk"])))
        let plan = result?.plans.first
        #expect(plan?.tap(for: identity) != nil)
        #expect(plan?.restTap?.excludedProcesses.contains(BusProcessID(777)) == true)
        #expect(fix.engine.taps.isEmpty)
    }

    @Test("the alert source plays to the system sound device when it differs from the default")
    func alertPlaysToSystemDevice() {
        let fix = BusEngineFixture()
        fix.volume.isSystemFollowingDefault = false
        fix.volume.systemDeviceUID = "hp"
        let alert = AudioApp.alertSource(pid: 777)
        fix.processes.alertApp = alert
        fix.addProcess(alert)
        fix.engine.setAlertBoost(.x2)
        fix.settle()
        let identity = BusAppIdentity(AudioApp.alertSourceIdentifier)
        let input = fix.engine.makeBusState().input
        #expect(input.apps.first { $0.identity == identity }?.playsToDeviceUID == "hp")
    }

    @Test("an unconfigured alert source takes no slot")
    func unconfiguredTakesNoSlot() {
        let fix = BusEngineFixture()
        let alert = AudioApp.alertSource(pid: 777)
        fix.processes.alertApp = alert
        fix.addProcess(alert)
        fix.engine.applyPersistedSettings()
        fix.settle()
        let identity = BusAppIdentity(AudioApp.alertSourceIdentifier)
        let disposition = fix.host?.controller.lastResult.dispositions[identity]
        if case .slot? = disposition { Issue.record("unconfigured alert took a slot") }
    }
}

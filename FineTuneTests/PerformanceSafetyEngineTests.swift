// Engine-level tests for BetterTune's performance safety (PS-3, PS-4, PS-5, #463), using fakes only.

import Testing
import Foundation
import AppKit
import AudioToolbox
@testable import FineTune

// MARK: - Fakes

@MainActor
private final class SafetyProcessMonitor: AudioProcessMonitoring, AudioInputActivityProviding {
    var activeApps: [AudioApp] = []
    var onAppsChanged: (([AudioApp]) -> Void)?
    var inputRunningPIDs: Set<pid_t> = []
    var onInputActivityChanged: ((Set<pid_t>) -> Void)?

    func start() {}
    func stop() {}

    func setInput(_ pids: Set<pid_t>) {
        inputRunningPIDs = pids
        onInputActivityChanged?(pids)
    }

    func setApps(_ apps: [AudioApp]) {
        activeApps = apps
        onAppsChanged?(apps)
    }
}

@MainActor
private final class FakePerformanceSource: PerformanceConditionSource {
    var onChange: (() -> Void)?
    var runningDevices: Set<AudioDeviceID> = []
    /// Devices with a process capturing input or in the configured list (the "real" use).
    var externalDevices: Set<AudioDeviceID> = []
    var bundles: Set<String> = []
    private(set) var watched: Set<AudioDeviceID> = []

    func isRunningSomewhere(deviceID: AudioDeviceID) -> Bool { runningDevices.contains(deviceID) }
    func externalClientRunning(deviceID: AudioDeviceID, bundleIDs: Set<String>) -> Bool {
        externalDevices.contains(deviceID)
    }
    func runningBundleIDs() -> Set<String> { bundles }
    func watch(deviceIDs: Set<AudioDeviceID>) { watched = deviceIDs }
    func start() {}
    func stop() {}

    func fire() { onChange?() }
}

@MainActor
private final class SafetyTap: ProcessTapControlling {
    let app: AudioApp
    var volume: Float = 1
    var isMuted = false
    var currentDeviceVolume: Float = 1
    var isDeviceMuted = false
    var audioLevel: Float = 0
    var currentDeviceUIDs: [String]
    var currentDeviceUID: String? { currentDeviceUIDs.first }
    var tapSourceDeviceUID: String?
    private(set) var invalidations = 0
    private(set) var rateRecreations = 0
    var failRateRecreation = false

    init(app: AudioApp, deviceUIDs: [String]) {
        self.app = app
        self.currentDeviceUIDs = deviceUIDs
    }

    func activate(initial: TapInitialState) throws {}
    func invalidate() { invalidations += 1 }
    private(set) var eq: EQSettings?
    private(set) var masterEQ: EQSettings?
    private(set) var deviceEQ: EQSettings?
    private(set) var loudnessCompensation: Bool?
    private(set) var leveler: Bool?
    func updateEQSettings(_ settings: EQSettings) { eq = settings }
    func updateAutoEQProfile(_ profile: AutoEQProfile?) {}
    func setAutoEQPreampEnabled(_ enabled: Bool) {}
    func updateLoudnessCompensation(volume: Float, enabled: Bool) { loudnessCompensation = enabled }
    func updateLoudnessEqualization(_ settings: LoudnessEqualizerSettings) { leveler = settings.enabled }
    func updateMasterEQ(_ settings: EQSettings) { masterEQ = settings }
    func updateDeviceEQ(_ settings: EQSettings) { deviceEQ = settings }
    func switchDevice(to newDeviceUID: String, preferredTapSourceDeviceUID: String?, sourceDeviceDead: Bool) async throws {
        currentDeviceUIDs = [newDeviceUID]
    }
    func updateDevices(to newDeviceUIDs: [String], preferredTapSourceDeviceUID: String?, sourceDeviceDead: Bool) async throws {
        currentDeviceUIDs = newDeviceUIDs
    }
    func hasRecentAudioCallback(within seconds: Double) -> Bool { true }
    func isHealthCheckEligible(minActiveSeconds: Double) -> Bool { false }
    func recreateForOutputRateChange() async throws {
        rateRecreations += 1
        if failRateRecreation { throw NSError(domain: "test", code: 1) }
    }
}

@MainActor
private final class TapLog {
    var taps: [SafetyTap] = []
    var live: [SafetyTap] { taps.filter { $0.invalidations == 0 } }
    func live(forPID pid: pid_t) -> [SafetyTap] { live.filter { $0.app.id == pid } }
}

@MainActor
private final class Notices {
    var items: [(title: String, body: String)] = []
}

// MARK: - Fixture

@MainActor
private struct Rig {
    let engine: AudioEngine
    let settings: SettingsManager
    let processes: SafetyProcessMonitor
    let source: FakePerformanceSource
    let log: TapLog
    let notices: Notices
    let clock: ManualEngineScheduler
    let device: AudioDevice
    let guitarApp: AudioApp   // pid 500, AmpliTube-like (rule match)
    let player: AudioApp      // pid 600, ordinary app
    let recorder: AudioApp    // pid 700, ordinary app that will capture input
}

@MainActor
private func makeRig() -> Rig {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let settings = SettingsManager(directory: dir)

    let deviceMonitor = MockAudioDeviceMonitor()
    let device = AudioDevice(id: AudioDeviceID(77), uid: "uid-umc", name: "UMC202HD", icon: nil, supportsAutoEQ: false)
    deviceMonitor.addOutputDevice(device)
    let volume = MockDeviceVolumeProviding(deviceMonitor: deviceMonitor)
    volume.volumes[device.id] = 1
    volume.defaultDeviceUID = device.uid
    volume.defaultDeviceID = device.id

    let processes = SafetyProcessMonitor()
    let source = FakePerformanceSource()
    let log = TapLog()
    let notices = Notices()
    let clock = ManualEngineScheduler()

    let permission = AudioRecordingPermission()
    permission.status = .authorized

    let engine = AudioEngine(
        permission: permission,
        settingsManager: settings,
        autoEQProfileManager: AutoEQProfileManager(),
        deviceProvider: deviceMonitor,
        processMonitor: processes,
        deviceVolumeMonitor: volume,
        tapFactory: { app, uids, _ in
            let tap = SafetyTap(app: app, deviceUIDs: uids)
            log.taps.append(tap)
            return tap
        },
        isAlive: { _ in true },
        performanceSource: source,
        startMonitorsAutomatically: false
    )
    engine.ownProcessID = 1
    engine.autoDirectRetapDelay = 0.05
    engine.performanceExitDelay = 0.05
    engine.scheduler = clock
    engine.performanceNotifier = { title, body in notices.items.append((title, body)) }

    func app(_ pid: pid_t, _ name: String, _ bundle: String) -> AudioApp {
        AudioApp(id: pid, processObjectIDs: [], name: name, icon: NSImage(), bundleID: bundle)
    }
    return Rig(
        engine: engine, settings: settings, processes: processes, source: source, log: log, notices: notices,
        clock: clock, device: device,
        guitarApp: app(500, "AmpliTube 5", "com.ikmultimedia.AmpliTube5"),
        player: app(600, "Player", "com.test.player"),
        recorder: app(700, "Recorder", "com.test.recorder")
    )
}

/// Deterministic clock for the engine's delayed work: tests advance time explicitly.
@MainActor
final class ManualEngineScheduler: EngineScheduling {
    private struct Item { let due: TimeInterval; let order: Int; let work: @MainActor () -> Void; let token: Token }
    private final class Token { var cancelled = false }
    private var items: [Item] = []
    private var nextOrder = 0
    private(set) var now: TimeInterval = 0

    func schedule(after seconds: TimeInterval, _ work: @escaping @MainActor () -> Void) -> EngineScheduledWork {
        let token = Token()
        items.append(Item(due: now + max(0, seconds), order: nextOrder, work: work, token: token))
        nextOrder += 1
        return EngineScheduledWork { token.cancelled = true }
    }

    /// Runs every due item in time order, including items scheduled by the work itself.
    func advance(by seconds: TimeInterval) {
        let target = now + seconds
        while let next = items.filter({ !$0.token.cancelled && $0.due <= target }).min(by: { ($0.due, $0.order) < ($1.due, $1.order) }) {
            items.removeAll { $0.order == next.order }
            now = next.due
            next.work()
        }
        items.removeAll { $0.token.cancelled }
        now = target
    }
}



// MARK: - Default direct list

@Suite("Engine: default direct list (PS-3)")
@MainActor
struct EngineDirectListTests {
    @Test("A matching app is ignored and never tapped; an ordinary app is tapped")
    func matchingAppStaysUntapped() {
        let rig = makeRig()
        rig.processes.setApps([rig.guitarApp, rig.player])

        #expect(rig.settings.isIgnored(rig.guitarApp.persistenceIdentifier))
        #expect(rig.log.live(forPID: 500).isEmpty)
        #expect(rig.log.live(forPID: 600).count == 1)
    }

    @Test("Un-ignoring records an opt-out and the app is tapped from then on")
    func unignoreOptsOut() {
        let rig = makeRig()
        rig.processes.setApps([rig.guitarApp])
        #expect(rig.log.live(forPID: 500).isEmpty)

        rig.engine.unignoreApp(rig.guitarApp.persistenceIdentifier)

        #expect(rig.settings.isDirectAppOptOut(rig.guitarApp.persistenceIdentifier))
        #expect(rig.log.live(forPID: 500).count == 1)
        rig.processes.setApps([rig.guitarApp, rig.player])
        #expect(!rig.settings.isIgnored(rig.guitarApp.persistenceIdentifier), "rules must not re-add an opted-out app")
    }

    @Test("A tap that already exists is released when the app turns out to match a rule")
    func existingTapReleased() {
        let rig = makeRig()
        let optedOut = rig.guitarApp
        rig.settings.addDirectAppOptOut(optedOut.persistenceIdentifier)
        rig.processes.setApps([optedOut])
        #expect(rig.log.live(forPID: 500).count == 1)

        // User ignores by hand: tap goes away, opt-out is cleared.
        rig.engine.ignoreApp(optedOut)
        #expect(rig.log.live(forPID: 500).isEmpty)
        #expect(!rig.settings.isDirectAppOptOut(optedOut.persistenceIdentifier))
    }
}

// MARK: - Auto-direct

@Suite("Engine: input apps in performance mode (PS-4)")
@MainActor
struct EngineAutoDirectTests {
    @Test("Outside performance mode a recording app is tapped like any other")
    func recorderTappedOutsidePerformance() {
        let rig = makeRig()
        rig.processes.inputRunningPIDs = [700]
        rig.processes.setApps([rig.recorder])
        #expect(rig.log.live(forPID: 700).count == 1)
        rig.processes.setInput([700])
        rig.processes.setInput([])
        rig.processes.setInput([700])
        #expect(rig.log.live(forPID: 700).count == 1)
        #expect(rig.engine.isUsingInput(rig.recorder))
        #expect(!rig.engine.isAutoDirect(rig.recorder))
        #expect(AppStatusNote.resolve(for: rig.recorder, engine: rig.engine, locale: Locale(identifier: "en")) == nil)
    }

    @Test("Input starting tears the tap down at once in performance mode")
    func inputStartReleasesTap() {
        let rig = makeRig()
        rig.processes.setApps([rig.recorder])
        rig.engine.setPerformanceMode(true)
        #expect(rig.log.live(forPID: 700).count == 1)

        rig.processes.setInput([700])

        #expect(rig.log.live(forPID: 700).isEmpty)
        #expect(rig.engine.isUsingInput(rig.recorder))
        #expect(rig.engine.isAutoDirect(rig.recorder))
    }

    @Test("An app that appears while already capturing input is never tapped in performance mode")
    func appearsWithInputRunning() {
        let rig = makeRig()
        rig.engine.setPerformanceMode(true)
        rig.processes.inputRunningPIDs = [700]
        rig.processes.setApps([rig.recorder, rig.player])

        #expect(rig.log.live(forPID: 700).isEmpty)
        #expect(rig.log.live(forPID: 600).count == 1)
    }

    @Test("Input stopping re-taps only after the debounce")
    func retapAfterDebounce() async {
        let rig = makeRig()
        rig.engine.autoDirectRetapDelay = 0.15
        rig.engine.setPerformanceMode(true)
        rig.processes.setApps([rig.recorder])
        rig.processes.setInput([700])
        rig.processes.setInput([])

        #expect(rig.engine.isAutoDirect(rig.recorder), "still held during the debounce")
        #expect(rig.log.live(forPID: 700).isEmpty)

        rig.clock.advance(by: 1)
        let retapped = !rig.engine.isAutoDirect(rig.recorder)

        #expect(retapped)
        #expect(rig.log.live(forPID: 700).count == 1)
    }

    @Test("Input resuming inside the debounce cancels the re-tap")
    func inputResumesDuringDebounce() async {
        let rig = makeRig()
        rig.engine.autoDirectRetapDelay = 0.15
        rig.engine.setPerformanceMode(true)
        rig.processes.setApps([rig.recorder])
        rig.processes.setInput([700])
        rig.processes.setInput([])
        rig.processes.setInput([700])

        rig.clock.advance(by: 1)

        #expect(rig.log.live(forPID: 700).isEmpty)
        #expect(rig.engine.isAutoDirect(rig.recorder))
    }

    @Test("Other apps keep their taps while one app captures input")
    func otherAppsUnaffected() {
        let rig = makeRig()
        rig.engine.setPerformanceMode(true)
        rig.processes.setApps([rig.recorder, rig.player])
        rig.processes.setInput([700])
        #expect(rig.log.live(forPID: 600).count == 1)
        #expect(!rig.engine.isAutoDirect(rig.player))
    }

    @Test("Entering and leaving performance mode releases and re-taps the input app live, others untouched")
    func enterLeaveLive() {
        let rig = makeRig()
        rig.processes.setApps([rig.recorder, rig.player])
        rig.processes.setInput([700])
        #expect(rig.log.live(forPID: 700).count == 1)
        let player = rig.log.live(forPID: 600)[0]

        rig.engine.setPerformanceMode(true)
        #expect(rig.log.live(forPID: 700).isEmpty)
        #expect(player.invalidations == 0)

        rig.engine.setPerformanceMode(false)
        #expect(rig.log.live(forPID: 700).count == 1)
        #expect(player.invalidations == 0)
        #expect(rig.log.live(forPID: 600).count == 1)
    }

    @Test("Exception: the app stays tapped while recording in performance mode, others keep their taps")
    func sendToGroupsOverride() {
        let rig = makeRig()
        rig.processes.setApps([rig.recorder, rig.player])
        rig.processes.setInput([700])
        rig.engine.setPerformanceMode(true)
        #expect(rig.log.live(forPID: 700).isEmpty)
        let playerTaps = rig.log.live(forPID: 600)
        #expect(rig.engine.offersSendToGroupsOverride(rig.recorder))

        rig.engine.setSendsToGroupsWhileInput(true, for: rig.recorder)
        #expect(!rig.engine.isAutoDirect(rig.recorder))
        #expect(rig.log.live(forPID: 700).count == 1)
        #expect(rig.log.live(forPID: 600).count == playerTaps.count, "other apps are not restarted")
        #expect(rig.engine.offersSendToGroupsOverride(rig.recorder), "stays offered so it can be turned off")

        rig.engine.setSendsToGroupsWhileInput(false, for: rig.recorder)
        #expect(rig.engine.isAutoDirect(rig.recorder))
        #expect(rig.log.live(forPID: 700).isEmpty)
        #expect(rig.log.live(forPID: 600).count == playerTaps.count)
    }

    @Test("Exception: an app with it on keeps its tap when performance mode starts")
    func exceptionAtEntry() {
        let rig = makeRig()
        rig.engine.setSendsToGroupsWhileInput(true, for: rig.recorder)
        rig.processes.setApps([rig.recorder, rig.player])
        rig.processes.setInput([700])
        let tap = rig.log.live(forPID: 700)[0]
        rig.engine.setPerformanceMode(true)
        #expect(tap.invalidations == 0)
        #expect(rig.log.live(forPID: 700).count == 1)
        #expect(tap.eq?.isEnabled != true, "tone DSP is bypassed like the others")
    }

    @Test("The switch is offered only when it can matter")
    func offeredWhenRelevant() {
        let rig = makeRig()
        rig.processes.setApps([rig.player, rig.recorder, rig.guitarApp])
        #expect(!rig.engine.offersSendToGroupsOverride(rig.player))
        #expect(!rig.engine.offersSendToGroupsOverride(rig.recorder))
        #expect(rig.engine.offersSendToGroupsOverride(rig.guitarApp), "matches a built-in rule")
        rig.processes.setInput([700])
        #expect(rig.engine.offersSendToGroupsOverride(rig.recorder))
    }

    @Test("Exception: a built-in rule app is not auto-ignored outside performance mode")
    func sendToGroupsRuleApp() {
        let rig = makeRig()
        rig.engine.setSendsToGroupsWhileInput(true, for: rig.guitarApp)
        rig.processes.setApps([rig.guitarApp])
        #expect(!rig.settings.isIgnored(rig.guitarApp.persistenceIdentifier))
        #expect(rig.log.live(forPID: 500).count == 1)

        rig.processes.setInput([500])
        #expect(rig.log.live(forPID: 500).count == 1)
    }

    @Test("Exception persists per app and survives a reload")
    func sendToGroupsPersists() throws {
        var s = AppSettings()
        s.sendToGroupsWhileInputApps = ["com.ikmultimedia.AmpliTube5"]
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s))
        #expect(back.sendToGroupsWhileInputApps == ["com.ikmultimedia.AmpliTube5"])
        let old = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        #expect(old.sendToGroupsWhileInputApps.isEmpty)
    }

    @Test("Old files with the removed global switch decode; the new switches default on")
    func oldKeyIgnored() throws {
        let old = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"autoDirectInputApps": false}"#.utf8))
        #expect(old.performanceDirectInputApps && old.performanceBypassEffects && old.performanceBypassLoudness)
        var s = AppSettings()
        s.performanceDirectInputApps = false
        s.performanceBypassEffects = false
        s.performanceBypassLoudness = false
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s))
        #expect(!back.performanceDirectInputApps && !back.performanceBypassEffects && !back.performanceBypassLoudness)
    }

    @Test("Input apps play directly OFF: the app stays tapped in performance mode; toggling applies live")
    func directInputSwitch() {
        let rig = makeRig()
        var s = rig.settings.appSettings
        s.performanceDirectInputApps = false
        rig.settings.updateAppSettings(s)
        rig.processes.setApps([rig.recorder, rig.player])
        rig.processes.setInput([700])
        rig.engine.setPerformanceMode(true)
        #expect(rig.log.live(forPID: 700).count == 1)
        #expect(!rig.engine.isAutoDirect(rig.recorder))
        #expect(rig.log.live(forPID: 600).count == 1)

        s.performanceDirectInputApps = true
        rig.settings.updateAppSettings(s)
        rig.engine.performanceBehaviorChanged()
        #expect(rig.log.live(forPID: 700).isEmpty)
        #expect(rig.log.live(forPID: 600).count == 1)

        s.performanceDirectInputApps = false
        rig.settings.updateAppSettings(s)
        rig.engine.performanceBehaviorChanged()
        #expect(rig.log.live(forPID: 700).count == 1)
    }

    @Test("Turn off EQ and effects OFF keeps EQ while loudness stays bypassed; live toggle")
    func effectsSwitch() {
        let rig = makeRig()
        var eq = EQSettings(isEnabled: true)
        eq.bandGains[0] = 4
        rig.settings.setEQSettings(eq, for: rig.player.persistenceIdentifier)
        rig.settings.setMasterEQ(eq)
        var s = rig.settings.appSettings
        s.performanceBypassEffects = false
        s.loudnessCompensationEnabled = true
        s.loudnessEqualizationEnabled = true
        rig.settings.updateAppSettings(s)
        rig.processes.setApps([rig.player])
        let tap = rig.log.live(forPID: 600)[0]

        rig.engine.setPerformanceMode(true)
        #expect(tap.eq == eq)
        #expect(tap.masterEQ == eq)
        #expect(tap.loudnessCompensation == false)
        #expect(tap.leveler == false)

        s.performanceBypassEffects = true
        rig.settings.updateAppSettings(s)
        rig.engine.performanceBehaviorChanged()
        #expect(tap.eq?.isEnabled == false)
        #expect(tap.masterEQ?.isEnabled == false)
        #expect(tap.invalidations == 0)
    }

    @Test("Turn off loudness and leveler OFF keeps them while EQ stays bypassed; live toggle")
    func loudnessSwitch() {
        let rig = makeRig()
        var eq = EQSettings(isEnabled: true)
        eq.bandGains[0] = 4
        rig.settings.setEQSettings(eq, for: rig.player.persistenceIdentifier)
        var s = rig.settings.appSettings
        s.performanceBypassLoudness = false
        s.loudnessCompensationEnabled = true
        s.loudnessEqualizationEnabled = true
        rig.settings.updateAppSettings(s)
        rig.processes.setApps([rig.player])
        let tap = rig.log.live(forPID: 600)[0]

        rig.engine.setPerformanceMode(true)
        #expect(tap.eq?.isEnabled == false)
        #expect(tap.loudnessCompensation == true)
        #expect(tap.leveler == true)

        s.performanceBypassLoudness = true
        rig.settings.updateAppSettings(s)
        rig.engine.performanceBehaviorChanged()
        #expect(tap.loudnessCompensation == false)
        #expect(tap.leveler == false)
        #expect(tap.eq?.isEnabled == false)
    }

    @Test("BetterTune's own PID is never auto-directed")
    func excludesOwnProcess() {
        let rig = makeRig()
        rig.engine.ownProcessID = 600
        rig.processes.setApps([rig.player])
        rig.processes.setInput([600])
        #expect(rig.log.live(forPID: 600).count == 1)
        #expect(!rig.engine.isUsingInput(rig.player))
        #expect(!rig.engine.isAutoDirect(rig.player))
    }
}

// MARK: - Performance mode

@Suite("Engine: performance mode (PS-5)")
@MainActor
struct EnginePerformanceModeTests {
    @Test("Manual on keeps non-input apps tapped and releases the input app; off re-taps it")
    func manualCycle() {
        let rig = makeRig()
        rig.processes.setApps([rig.player, rig.recorder])
        rig.processes.setInput([700])
        #expect(rig.log.live.map(\.app.id) == [600, 700])
        let player = rig.log.live(forPID: 600)[0]

        rig.engine.setPerformanceMode(true)
        #expect(rig.engine.isPerformanceModeActive)
        #expect(player.invalidations == 0, "the playing app is never torn down")
        #expect(rig.log.live.map(\.app.id) == [600])

        // Input stops while performance mode is on: still direct after the debounce is not needed
        // to stay tapped-free; a new input app is released at once.
        rig.processes.setInput([600, 700])
        #expect(rig.log.live.isEmpty)
        rig.processes.setInput([700])

        rig.engine.setPerformanceMode(false)
        rig.clock.advance(by: 1)
        #expect(!rig.engine.isPerformanceModeActive)
        #expect(rig.log.live(forPID: 700).count == 1, "outside performance mode a recording app is tapped")
        #expect(rig.log.live(forPID: 600).count == 1)
    }

    @Test("Input apps are direct in performance mode")
    func inputDirectInPerformance() {
        let rig = makeRig()
        rig.processes.setApps([rig.player, rig.recorder])
        rig.processes.setInput([700])
        #expect(rig.log.live.count == 2)
        rig.engine.setPerformanceMode(true)
        #expect(rig.log.live(forPID: 700).isEmpty)
        #expect(rig.log.live(forPID: 600).count == 1)
    }

    @Test("Performance mode never taps a configured instrument device and restores it afterwards")
    func protectedDevice() {
        let rig = makeRig()
        var s = rig.settings.appSettings
        s.performanceModeAutoDeviceUIDs = [rig.device.uid]
        rig.settings.updateAppSettings(s)
        rig.processes.setApps([rig.player])
        #expect(rig.log.live.count == 1)
        let first = rig.log.live[0]
        rig.engine.setPerformanceMode(true)
        #expect(first.invalidations == 1)
        let created = rig.log.taps.count
        rig.engine.applyPersistedSettings()
        rig.processes.setApps([rig.player, rig.recorder])
        #expect(rig.log.taps.count == created, "no tap is created on the protected device")
        #expect(rig.log.live.isEmpty)
        rig.engine.setPerformanceMode(false)
        #expect(rig.log.live.count == 2)
    }

    @Test("Tonal DSP is bypassed while on and restored exactly when off")
    func dspBypass() {
        let rig = makeRig()
        var eq = EQSettings(isEnabled: true)
        eq.bandGains[0] = 4
        rig.settings.setEQSettings(eq, for: rig.player.persistenceIdentifier)
        rig.settings.setMasterEQ(eq)
        rig.settings.setDeviceEQ(eq, for: rig.device.uid)
        var s = rig.settings.appSettings
        s.loudnessCompensationEnabled = true
        s.loudnessEqualizationEnabled = true
        rig.settings.updateAppSettings(s)
        rig.processes.setApps([rig.player])
        let tap = rig.log.live(forPID: 600)[0]

        rig.engine.setPerformanceMode(true)
        #expect(tap.invalidations == 0)
        #expect(tap.eq?.isEnabled == false)
        #expect(tap.masterEQ?.isEnabled == false)
        #expect(tap.deviceEQ?.isEnabled == false)
        #expect(tap.loudnessCompensation == false)
        #expect(tap.leveler == false)

        // Edits made while on stay stored but stay bypassed on the tap.
        rig.engine.setEQSettings(eq, for: rig.player)
        #expect(tap.eq?.isEnabled == false)
        #expect(rig.settings.getEQSettings(for: rig.player.persistenceIdentifier).isEnabled)

        rig.engine.setPerformanceMode(false)
        #expect(tap.eq == eq)
        #expect(tap.masterEQ == eq)
        #expect(tap.deviceEQ == eq)
        #expect(tap.loudnessCompensation == true)
        #expect(tap.leveler == true)
    }

    @Test("Toggling is idempotent and reports manual state")
    func toggle() {
        let rig = makeRig()
        rig.engine.togglePerformanceMode()
        #expect(rig.engine.isPerformanceModeManual)
        rig.engine.setPerformanceMode(true)
        #expect(rig.notices.items.count == 1, "no second notification for a repeated enable")
        rig.engine.togglePerformanceMode()
        #expect(!rig.engine.isPerformanceModeActive)
    }

    @Test("Notifications fire on enter and exit, and respect the alerts setting")
    func notifications() {
        let rig = makeRig()
        rig.engine.setPerformanceMode(true)
        rig.engine.setPerformanceMode(false)
        #expect(rig.notices.items.map(\.title) == ["Performance Mode On", "Performance Mode Off"])

        var s = rig.settings.appSettings
        s.showDeviceDisconnectAlerts = false
        rig.settings.updateAppSettings(s)
        rig.engine.setPerformanceMode(true)
        rig.engine.setPerformanceMode(false)
        #expect(rig.notices.items.count == 2)
    }

    @Test("A configured app running enters performance mode; quitting leaves it after the debounce")
    func autoBundle() async {
        let rig = makeRig()
        var s = rig.settings.appSettings
        s.performanceModeAutoBundleIDs = ["com.test.daw"]
        rig.settings.updateAppSettings(s)
        rig.processes.setApps([rig.player])
        #expect(rig.log.live.count == 1)

        rig.source.bundles = ["com.test.daw"]
        rig.source.fire()
        #expect(rig.engine.isPerformanceModeActive)
        #expect(rig.log.live.count == 1, "playback continues")

        rig.source.bundles = []
        rig.source.fire()
        #expect(rig.engine.isPerformanceModeActive, "exit waits for continuous quiet")
        rig.clock.advance(by: 1)
        #expect(!rig.engine.isPerformanceModeActive)
        #expect(rig.log.live.count == 1)
    }

    @Test("A flapping condition does not exit performance mode")
    func debounceCancelledByReturn() async {
        let rig = makeRig()
        rig.engine.performanceExitDelay = 0.15
        var s = rig.settings.appSettings
        s.performanceModeAutoBundleIDs = ["com.test.daw"]
        rig.settings.updateAppSettings(s)
        rig.source.bundles = ["com.test.daw"]
        rig.engine.performanceSettingsChanged()
        #expect(rig.engine.isPerformanceModeActive)

        rig.source.bundles = []
        rig.source.fire()
        rig.source.bundles = ["com.test.daw"]
        rig.source.fire()
        rig.clock.advance(by: 1)

        #expect(rig.engine.isPerformanceModeActive)
    }

    @Test("A configured device running elsewhere enters performance mode")
    func autoDevice() async {
        let rig = makeRig()
        var s = rig.settings.appSettings
        s.performanceModeAutoDeviceUIDs = [rig.device.uid]
        rig.settings.updateAppSettings(s)
        rig.processes.setApps([rig.player])
        #expect(rig.log.live.count == 1)

        // The device only runs because of plain output (ours or another app's): not external.
        rig.source.runningDevices = [rig.device.id]
        rig.source.fire()
        #expect(!rig.engine.isPerformanceModeActive)

        // Our tap goes away, the device keeps running: someone else is using it.
        rig.engine.setPerformanceMode(true)
        rig.engine.setPerformanceMode(false)
        rig.engine.performanceSettingsChanged()
        // Taps were recreated on exit, so ownership suppresses again.
        #expect(!rig.engine.isPerformanceModeActive)

        rig.engine.ignoreApp(rig.player)
        rig.source.externalDevices = [rig.device.id]
        rig.source.fire()
        #expect(rig.engine.isPerformanceModeActive)

        // The capturing client leaves while an output-only app keeps the device running:
        // performance mode must not stay latched on.
        rig.source.externalDevices = []
        rig.source.fire()
        rig.clock.advance(by: 1)
        #expect(rig.source.runningDevices.contains(rig.device.id))
        #expect(!rig.engine.isPerformanceModeActive)
    }

    @Test("An external client is seen even while BetterTune taps play to the same device")
    func externalWhileOwnTapsPlay() {
        let rig = makeRig()
        var s = rig.settings.appSettings
        s.performanceModeAutoDeviceUIDs = [rig.device.uid]
        rig.settings.updateAppSettings(s)
        rig.processes.setApps([rig.player])
        #expect(rig.log.live.count == 1)

        rig.source.runningDevices = [rig.device.id]
        rig.source.externalDevices = [rig.device.id]
        rig.source.fire()
        #expect(rig.engine.isPerformanceModeActive)
    }

    @Test("Auto conditions keep performance mode on after manual is switched off")
    func manualPlusAuto() {
        let rig = makeRig()
        var s = rig.settings.appSettings
        s.performanceModeAutoBundleIDs = ["com.test.daw"]
        rig.settings.updateAppSettings(s)
        rig.source.bundles = ["com.test.daw"]
        rig.engine.performanceSettingsChanged()
        rig.engine.setPerformanceMode(true)
        rig.engine.setPerformanceMode(false)
        #expect(rig.engine.isPerformanceModeActive)
        #expect(!rig.engine.isPerformanceModeManual)
        #expect(rig.notices.items.count == 1, "one continuous session, one notification")
    }

    @Test("Changing the configured lists re-evaluates immediately")
    func settingsChange() {
        let rig = makeRig()
        rig.source.bundles = ["com.test.daw"]
        rig.engine.performanceSettingsChanged()
        #expect(!rig.engine.isPerformanceModeActive, "not configured yet")

        var s = rig.settings.appSettings
        s.performanceModeAutoBundleIDs = ["com.test.daw"]
        rig.settings.updateAppSettings(s)
        rig.engine.performanceSettingsChanged()
        #expect(rig.engine.isPerformanceModeActive)

        s.performanceModeAutoBundleIDs = []
        rig.settings.updateAppSettings(s)
        rig.engine.performanceSettingsChanged()
        #expect(!rig.engine.isPerformanceModeActive)
    }

    @Test("Settings reset leaves performance mode that came from the cleared lists")
    func resetClearsAutoPerformance() {
        let rig = makeRig()
        var s = rig.settings.appSettings
        s.performanceModeAutoBundleIDs = ["com.test.daw"]
        rig.settings.updateAppSettings(s)
        rig.source.bundles = ["com.test.daw"]
        rig.engine.performanceSettingsChanged()
        #expect(rig.engine.isPerformanceModeActive)

        rig.engine.handleSettingsReset()
        #expect(!rig.engine.isPerformanceModeActive)
    }

    @Test("Settings reset restores the performance behaviour defaults")
    func resetRestoresBehaviour() {
        let rig = makeRig()
        var s = rig.settings.appSettings
        s.performanceDirectInputApps = false
        s.performanceBypassEffects = false
        s.performanceBypassLoudness = false
        rig.settings.updateAppSettings(s)
        rig.engine.handleSettingsReset()
        let after = rig.settings.appSettings
        #expect(after.performanceDirectInputApps && after.performanceBypassEffects && after.performanceBypassLoudness)
    }

    @Test("Performance mode applies on top of direct rules and leaves input apps tapped afterwards")
    func keepsRulesAcrossTheCycle() {
        let rig = makeRig()
        rig.processes.setApps([rig.guitarApp, rig.player, rig.recorder])
        rig.processes.setInput([700])
        #expect(rig.log.live.map(\.app.id) == [600, 700])

        rig.engine.setPerformanceMode(true)
        rig.engine.setPerformanceMode(false)

        // The direct list still applies after the cycle; the recording app is tapped again.
        #expect(rig.log.live(forPID: 500).isEmpty)
        #expect(rig.log.live(forPID: 700).count == 1)
        #expect(rig.log.live(forPID: 600).count == 1)
    }
}

// MARK: - Sample-rate handling

@Suite("Engine: output sample-rate changes (#463)")
@MainActor
struct EngineSampleRateTests {
    @Test("Only taps on the changed device are recreated")
    func recreatesAffectedTaps() async {
        let rig = makeRig()
        rig.processes.setApps([rig.player])
        let tap = rig.log.live(forPID: 600)[0]

        await rig.engine.handleOutputDeviceSampleRateChanged(uid: "other-device", newRate: 96_000)
        #expect(tap.rateRecreations == 0)

        await rig.engine.handleOutputDeviceSampleRateChanged(uid: rig.device.uid, newRate: 96_000)
        #expect(tap.rateRecreations == 1)
    }

    @Test("A failed in-place recreation falls back to a full tap recreate")
    func fallsBackToFullRecreate() async {
        let rig = makeRig()
        rig.processes.setApps([rig.player])
        let tap = rig.log.live(forPID: 600)[0]
        tap.failRateRecreation = true

        await rig.engine.handleOutputDeviceSampleRateChanged(uid: rig.device.uid, newRate: 48_000)

        #expect(tap.invalidations == 1)
        #expect(rig.log.live(forPID: 600).count == 1, "a fresh tap replaces the failed one")
    }

    @Test("Rate changes still recreate taps while performance mode is active")
    func rateChangeInPerformanceMode() async {
        let rig = makeRig()
        rig.processes.setApps([rig.player])
        let tap = rig.log.live(forPID: 600)[0]
        rig.engine.setPerformanceMode(true)

        await rig.engine.handleOutputDeviceSampleRateChanged(uid: rig.device.uid, newRate: 96_000)

        #expect(tap.rateRecreations == 1)
    }
}

// Shared fixture for the legacy-engine audit regressions (fakes only, no real taps or sound).

import Foundation
import AppKit
import AudioToolbox
@testable import FineTune

@MainActor
final class AuditPerformanceSource: PerformanceConditionSource {
    var onChange: (() -> Void)?
    var runningDevices: Set<AudioDeviceID> = []
    var bundles: Set<String> = []
    func isRunningSomewhere(deviceID: AudioDeviceID) -> Bool { runningDevices.contains(deviceID) }
    func runningBundleIDs() -> Set<String> { bundles }
    func watch(deviceIDs: Set<AudioDeviceID>) {}
    func start() {}
    func stop() {}
}

/// Tap fake whose switches can be held open so tests can interleave a second request.
@MainActor
final class AuditTap: ProcessTapControlling {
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
    private(set) var updateCalls: [[String]] = []
    private(set) var deadFlags: [Bool] = []
    /// While true, `updateDevices` suspends before changing `currentDeviceUIDs`.
    var holdSwitches = false
    private var held: [CheckedContinuation<Void, Never>] = []

    init(app: AudioApp, deviceUIDs: [String]) {
        self.app = app
        self.currentDeviceUIDs = deviceUIDs
    }

    func activate(initial: TapInitialState) throws {}
    func invalidate() { invalidations += 1 }
    func invalidateAsync() async { invalidations += 1 }
    private(set) var blockingInvalidations = 0
    func invalidateBlocking(timeout: TimeInterval) { invalidations += 1; blockingInvalidations += 1 }
    func updateEQSettings(_ settings: EQSettings) {}
    func updateAutoEQProfile(_ profile: AutoEQProfile?) {}
    func setAutoEQPreampEnabled(_ enabled: Bool) {}
    func updateLoudnessCompensation(volume: Float, enabled: Bool) {}
    func updateLoudnessEqualization(_ settings: LoudnessEqualizerSettings) {}
    func updateMasterEQ(_ settings: EQSettings) {}
    func updateDeviceEQ(_ settings: EQSettings) {}
    func switchDevice(to newDeviceUID: String, preferredTapSourceDeviceUID: String?, sourceDeviceDead: Bool) async throws {
        try await updateDevices(to: [newDeviceUID], preferredTapSourceDeviceUID: preferredTapSourceDeviceUID, sourceDeviceDead: sourceDeviceDead)
    }
    /// Mirrors ProcessTapController: a repeat of the running switch is a no-op, and a request back
    /// to the set the tap still plays abandons the running switch.
    private(set) var inFlightDeviceUIDs: [String]?
    private var abandoned = false
    func updateDevices(to newDeviceUIDs: [String], preferredTapSourceDeviceUID: String?, sourceDeviceDead: Bool) async throws {
        if newDeviceUIDs == inFlightDeviceUIDs { return }
        updateCalls.append(newDeviceUIDs)
        deadFlags.append(sourceDeviceDead)
        if newDeviceUIDs == currentDeviceUIDs {
            if inFlightDeviceUIDs != nil {
                inFlightDeviceUIDs = nil
                abandoned = true
                releaseHeld()
            }
            return
        }
        inFlightDeviceUIDs = newDeviceUIDs
        if holdSwitches { await withCheckedContinuation { held.append($0) } }
        if abandoned { abandoned = false; return }
        currentDeviceUIDs = newDeviceUIDs
        inFlightDeviceUIDs = nil
    }
    func hasRecentAudioCallback(within seconds: Double) -> Bool { true }
    func isHealthCheckEligible(minActiveSeconds: Double) -> Bool { false }
    func recreateForOutputRateChange() async throws {}
    func releaseHeld() {
        holdSwitches = false
        let waiting = held
        held.removeAll()
        waiting.forEach { $0.resume() }
    }
}

@MainActor
final class AuditRig {
    let engine: AudioEngine
    let settings: SettingsManager
    let monitor = MockAudioDeviceMonitor()
    let volume: MockDeviceVolumeProviding
    let processes = StubProcessMonitor()
    let source = AuditPerformanceSource()
    let scheduler = ManualEngineScheduler()
    private(set) var taps: [AuditTap] = []
    private(set) var factoryUIDs: [[String]] = []

    static let spk = AudioDevice(id: 10, uid: "spk", name: "Speakers", icon: nil, supportsAutoEQ: false)
    static let hp = AudioDevice(id: 11, uid: "hp", name: "Headphone Jack", icon: nil, supportsAutoEQ: true)
    static let usb = AudioDevice(id: 12, uid: "usb", name: "USB DAC", icon: nil, supportsAutoEQ: true)

    func tap(for pid: pid_t) -> AuditTap? { taps.last { $0.app.id == pid } }

    static func makeApp(_ pid: pid_t, bundle: String = "com.test.app", processObjectIDs: [AudioObjectID] = []) -> AudioApp {
        AudioApp(id: pid, processObjectIDs: processObjectIDs, name: "App\(pid)", icon: NSImage(), bundleID: bundle)
    }

    private final class Box { var onCreate: ((AuditTap, [String]) -> Void)? }
    private let box = Box()

    init(devices: [AudioDevice] = [spk, hp], defaultUID: String = "spk", apps: [AudioApp] = []) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BTAudit-\(UUID().uuidString)")
        let settings = SettingsManager(directory: dir)
        self.settings = settings
        for device in devices { monitor.addOutputDevice(device) }
        let volume = MockDeviceVolumeProviding(deviceMonitor: monitor)
        self.volume = volume
        volume.tracksDefaultChanges = true
        volume.defaultDeviceUID = defaultUID
        volume.defaultDeviceID = devices.first { $0.uid == defaultUID }?.id ?? 0
        processes.activeApps = apps
        let permission = AudioRecordingPermission()
        permission.status = .authorized
        let box = self.box
        engine = AudioEngine(
            permission: permission,
            settingsManager: settings,
            autoEQProfileManager: AutoEQProfileManager(),
            deviceProvider: monitor,
            processMonitor: processes,
            deviceVolumeMonitor: volume,
            tapFactory: { app, uids, _ in
                let tap = AuditTap(app: app, deviceUIDs: uids)
                box.onCreate?(tap, uids)
                return tap
            },
            isAlive: { _ in true },
            performanceSource: source,
            startMonitorsAutomatically: false
        )
        engine.ownProcessID = 1
        engine.scheduler = scheduler
        box.onCreate = { [unowned self] tap, uids in
            self.taps.append(tap)
            self.factoryUIDs.append(uids)
        }
    }

    func settle(until condition: () -> Bool) async -> Bool {
        for _ in 0..<2000 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }
}

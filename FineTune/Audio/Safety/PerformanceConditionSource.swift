// FineTune/Audio/Safety/PerformanceConditionSource.swift
import AppKit
import AudioToolbox
import os

/// BetterTune: where performance mode learns about the outside world (PS-5). A protocol so the
/// engine's state machine can be tested without touching Core Audio or NSWorkspace.
@MainActor
protocol PerformanceConditionSource: AnyObject {
    /// Fired (on the main actor) when a watched device or the running-app set may have changed.
    var onChange: (() -> Void)? { get set }

    func isRunningSomewhere(deviceID: AudioDeviceID) -> Bool
    /// True when a process other than BetterTune that counts as "using the device for real" is
    /// running on it: one capturing input, or one whose bundle ID is in `bundleIDs`. Plain
    /// output-only apps do not count: `isRunningSomewhere` is true for any of them, so using it
    /// alone would latch performance mode on for as long as a browser plays to the interface.
    func externalClientRunning(deviceID: AudioDeviceID, bundleIDs: Set<String>) -> Bool
    func runningBundleIDs() -> Set<String>
    /// Replaces the set of devices whose running state is observed.
    func watch(deviceIDs: Set<AudioDeviceID>)
    func start()
    func stop()
}

extension PerformanceConditionSource {
    /// Sources without per-process knowledge fall back to the device-level flag.
    func externalClientRunning(deviceID: AudioDeviceID, bundleIDs: Set<String>) -> Bool {
        isRunningSomewhere(deviceID: deviceID)
    }
}

/// Real source: `kAudioDevicePropertyDeviceIsRunningSomewhere` listeners (no polling) and
/// NSWorkspace launch/terminate notifications.
@MainActor
final class SystemPerformanceConditionSource: PerformanceConditionSource {
    var onChange: (() -> Void)?

    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "BetterTune", category: "PerformanceConditions")
    private var deviceListeners: [AudioDeviceID: AudioObjectPropertyListenerBlock] = [:]
    private var workspaceObservers: [NSObjectProtocol] = []

    private static var runningAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    func isRunningSomewhere(deviceID: AudioDeviceID) -> Bool {
        (try? deviceID.readBool(kAudioDevicePropertyDeviceIsRunningSomewhere)) ?? false
    }

    func externalClientRunning(deviceID: AudioDeviceID, bundleIDs: Set<String>) -> Bool {
        guard isRunningSomewhere(deviceID: deviceID) else { return false }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        for process in (try? AudioObjectID.readProcessList()) ?? [] {
            guard let pid = try? process.readProcessPID(), pid != ownPID else { continue }
            let capturing = (try? process.readBool(kAudioProcessPropertyIsRunningInput)) ?? false
            let listed = process.readProcessIsRunningOutput()
                && process.readProcessBundleID().map(bundleIDs.contains) == true
            guard capturing || listed else { continue }
            for scope in [AudioScope.input, .output] {
                let devices = (try? process.readArray(
                    kAudioProcessPropertyDevices, scope: scope, defaultValue: AudioDeviceID.unknown
                )) ?? []
                if devices.contains(deviceID) { return true }
            }
        }
        return false
    }

    func runningBundleIDs() -> Set<String> {
        Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
    }

    func start() {
        guard workspaceObservers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            workspaceObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.onChange?() }
            })
        }
    }

    func stop() {
        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.forEach { center.removeObserver($0) }
        workspaceObservers.removeAll()
        watch(deviceIDs: [])
    }

    func watch(deviceIDs: Set<AudioDeviceID>) {
        let current = Set(deviceListeners.keys)
        for id in current.subtracting(deviceIDs) {
            removeListener(for: id)
        }
        for id in deviceIDs.subtracting(current) {
            var address = Self.runningAddress
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.onChange?() }
            }
            let status = AudioObjectAddPropertyListenerBlock(id, &address, .main, block)
            if status == noErr {
                deviceListeners[id] = block
            } else {
                logger.warning("Failed to watch running state of device \(id): \(status)")
            }
        }
    }

    private func removeListener(for id: AudioDeviceID) {
        guard let block = deviceListeners.removeValue(forKey: id) else { return }
        var address = Self.runningAddress
        let status = AudioObjectRemovePropertyListenerBlock(id, &address, .main, block)
        // The device may already be gone (kAudioHardwareBadObjectError).
        if status != noErr && status != OSStatus(kAudioHardwareBadObjectError) {
            logger.warning("Failed to unwatch running state of device \(id): \(status)")
        }
    }
}

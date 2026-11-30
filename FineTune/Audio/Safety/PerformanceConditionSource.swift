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
    func runningBundleIDs() -> Set<String>
    /// Replaces the set of devices whose running state is observed.
    func watch(deviceIDs: Set<AudioDeviceID>)
    func start()
    func stop()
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

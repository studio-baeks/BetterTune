// FineTune/Audio/Monitors/HardwareVolumeWriter.swift
// BetterTune: hardware volume writes off the main thread, last value wins.
import AudioToolbox
import Foundation
import os

/// A CoreAudio volume write blocks its caller for 1-150 ms (a USB DAC measured 15 ms median,
/// 146 ms worst), once per group member and per key repeat. Done on the main thread that is
/// a backlog the HUD only drains after the keys are released. This writer takes the newest
/// value per device onto a background queue: writes of one device stay in order, a value
/// that is overtaken before it was written is skipped, and devices do not wait for each other.
nonisolated final class HardwareVolumeWriter: @unchecked Sendable {
    typealias Write = @Sendable (AudioDeviceID, Float) -> Bool

    private struct State {
        var latest: [AudioDeviceID: Float] = [:]
        /// Devices with a drain running (or queued). `latest` entries of these are picked up by it.
        var draining: Set<AudioDeviceID> = []
        var failed: Set<AudioDeviceID> = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let queue = DispatchQueue(label: "com.studiobaeks.BetterTune.volume-writes", qos: .userInitiated, attributes: .concurrent)
    private let write: Write
    private let onIdle: @Sendable (AudioDeviceID, Bool) -> Void

    /// - Parameters:
    ///   - write: the blocking HAL write; true on success.
    ///   - onIdle: called on the main queue once a device has nothing left to write; `true`
    ///     when its last write failed.
    init(write: @escaping Write, onIdle: @escaping @Sendable (AudioDeviceID, Bool) -> Void) {
        self.write = write
        self.onIdle = onIdle
    }

    /// Queues `volume` for `deviceID`; returns immediately.
    func enqueue(_ deviceID: AudioDeviceID, _ volume: Float) {
        let start = state.withLock { state -> Bool in
            state.latest[deviceID] = volume
            return state.draining.insert(deviceID).inserted
        }
        guard start else { return }
        queue.async { [self] in drain(deviceID) }
    }

    /// True while a write for `deviceID` is queued or running. Listener echoes read during
    /// this window would report an older value than the one just requested.
    func isBusy(_ deviceID: AudioDeviceID) -> Bool {
        state.withLock { $0.draining.contains(deviceID) }
    }

    private func drain(_ deviceID: AudioDeviceID) {
        while true {
            let next = state.withLock { state -> Float? in
                if let value = state.latest.removeValue(forKey: deviceID) { return value }
                state.draining.remove(deviceID)
                return nil
            }
            guard let value = next else { break }
            let ok = write(deviceID, value)
            state.withLock { state in
                if ok { state.failed.remove(deviceID) } else { state.failed.insert(deviceID) }
            }
        }
        let failed = state.withLock { $0.failed.remove(deviceID) != nil }
        let idle = onIdle
        DispatchQueue.main.async { idle(deviceID, failed) }
    }
}

// FineTune/Audio/Safety/SampleRateChangePlanner.swift
import Foundation

/// BetterTune: which taps must be recreated when an output device changes its nominal rate (#463).
enum SampleRateChangePlanner {
    /// PIDs whose tap plays through `deviceUID`, sorted for deterministic handling.
    static func affectedPIDs(tapDevices: [pid_t: [String]], deviceUID: String) -> [pid_t] {
        tapDevices.filter { $0.value.contains(deviceUID) }.map(\.key).sorted()
    }

    /// Whether a device's rate should be observed. BetterTune's own private aggregates change rate
    /// only because we built them, so they are never watched.
    static func shouldObserve(deviceName: String, isAggregate: Bool) -> Bool {
        !(isAggregate && deviceName.hasPrefix("BetterTune-"))
    }
}

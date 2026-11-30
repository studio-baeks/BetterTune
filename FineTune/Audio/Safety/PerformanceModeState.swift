// FineTune/Audio/Safety/PerformanceModeState.swift
import Foundation

/// BetterTune: performance mode state (PS-5). Active = manual OR any auto condition.
struct PerformanceModeState: Equatable, Sendable {
    /// The user turned performance mode on from the header button or hotkey.
    var manual = false
    /// Configured devices that are in use by something other than BetterTune.
    var autoDeviceUIDs: Set<String> = []
    /// Configured bundle IDs that are currently running.
    var autoBundleIDs: Set<String> = []

    enum Transition: Equatable, Sendable {
        case entered
        case exited
    }

    var isActive: Bool {
        manual || !autoDeviceUIDs.isEmpty || !autoBundleIDs.isEmpty
    }

    var hasAutoCondition: Bool {
        !autoDeviceUIDs.isEmpty || !autoBundleIDs.isEmpty
    }

    /// The transition between two states, nil when the active flag did not change.
    static func transition(from old: PerformanceModeState, to new: PerformanceModeState) -> Transition? {
        switch (old.isActive, new.isActive) {
        case (false, true): return .entered
        case (true, false): return .exited
        default: return nil
        }
    }

    /// Configured devices that count as "in use elsewhere".
    ///
    /// A device that BetterTune's own taps play through always reports running-somewhere because
    /// its aggregate wraps it, so it is not counted while any tap uses it.
    static func externallyUsedDevices(
        configured: [String],
        isRunningSomewhere: (String) -> Bool,
        usedByOwnTaps: Set<String>
    ) -> Set<String> {
        Set(configured.filter { !usedByOwnTaps.contains($0) && isRunningSomewhere($0) })
    }

    /// Configured bundle IDs that are running.
    static func runningConfiguredBundles(configured: [String], running: Set<String>) -> Set<String> {
        Set(configured.filter { running.contains($0) })
    }
}

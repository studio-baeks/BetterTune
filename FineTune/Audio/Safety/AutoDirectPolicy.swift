// FineTune/Audio/Safety/AutoDirectPolicy.swift
import Foundation

/// BetterTune: monitors that can report which apps are capturing input (PS-4).
/// Kept separate from `AudioProcessMonitoring` so existing monitor fakes stay valid.
@MainActor
protocol AudioInputActivityProviding: AnyObject {
    /// Parent-app PIDs with at least one process running input, excluding BetterTune itself.
    var inputRunningPIDs: Set<pid_t> { get }
    /// Fired when `inputRunningPIDs` changes.
    var onInputActivityChanged: ((Set<pid_t>) -> Void)? { get set }
}

/// BetterTune: pure rules for auto-direct input apps (PS-4).
enum AutoDirectPolicy {
    /// How long input must stay stopped before an app is tapped again.
    static let retapDelay: TimeInterval = 2.0

    /// An app is held direct (never tapped) while it runs input, or during the re-tap debounce.
    static func isHeldDirect(
        enabled: Bool,
        pid: pid_t,
        ownPID: pid_t,
        inputPIDs: Set<pid_t>,
        debouncingPIDs: Set<pid_t>
    ) -> Bool {
        guard enabled, pid != ownPID else { return false }
        return inputPIDs.contains(pid) || debouncingPIDs.contains(pid)
    }

    /// PIDs that started and stopped running input between two snapshots.
    static func diff(old: Set<pid_t>, new: Set<pid_t>) -> (started: Set<pid_t>, stopped: Set<pid_t>) {
        (new.subtracting(old), old.subtracting(new))
    }
}

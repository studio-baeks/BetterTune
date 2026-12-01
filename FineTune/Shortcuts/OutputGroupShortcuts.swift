// FineTune/Shortcuts/OutputGroupShortcuts.swift
// BetterTune: output-group shortcut decisions ("Toggle Output Group", "Next Output Group").
import Foundation

/// The AudioEngine surface the output-group shortcuts use.
@MainActor
protocol OutputGroupControlling: AnyObject {
    var outputGroups: [OutputGroup] { get }
    var activeOutputGroup: OutputGroup? { get }
    func isOutputGroupAvailable(_ group: OutputGroup) -> Bool
    @discardableResult func activateOutputGroup(_ id: UUID) -> Bool
    func deactivateOutputGroup()
    /// The group most recently turned on from anywhere (shortcut, popup, URL) this session.
    var lastActiveOutputGroupID: UUID? { get }
}

extension OutputGroupControlling {
    var lastActiveOutputGroupID: UUID? { nil }
}

extension AudioEngine: OutputGroupControlling {}

/// What a group shortcut should do.
nonisolated enum OutputGroupShortcutPlan: Equatable, Sendable {
    case activate(UUID)
    case deactivate
    case none
}

nonisolated enum OutputGroupShortcutPlanner {
    /// "Toggle Output Group": turns the active group off, or turns on the most recently used
    /// group (falling back to the first available one).
    ///
    /// - Parameters:
    ///   - available: IDs of groups that can be turned on now, in display order.
    ///   - active: the group that is on, if any.
    ///   - lastUsed: the group last toggled or seen on.
    static func toggle(available: [UUID], active: UUID?, lastUsed: UUID?) -> OutputGroupShortcutPlan {
        if active != nil { return .deactivate }
        if let lastUsed, available.contains(lastUsed) { return .activate(lastUsed) }
        if let first = available.first { return .activate(first) }
        return .none
    }

    /// "Next Output Group": steps through the available groups in order, then to the single
    /// device (group off), then back to the first group.
    static func next(available: [UUID], active: UUID?) -> OutputGroupShortcutPlan {
        guard !available.isEmpty else {
            // Nothing to cycle to; a group that is on but no longer available still turns off.
            return active != nil ? .deactivate : .none
        }
        guard let active else { return .activate(available[0]) }
        guard let index = available.firstIndex(of: active) else {
            // The active group dropped out of the available list: restart at the first group.
            return .activate(available[0])
        }
        let nextIndex = index + 1
        return nextIndex < available.count ? .activate(available[nextIndex]) : .deactivate
    }
}

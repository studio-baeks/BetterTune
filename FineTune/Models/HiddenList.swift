// FineTune/Models/HiddenList.swift
// BetterTune: the "Hidden" section of the popup's edit mode. Hidden devices, groups, apps and the
// alert row leave their own sections and are listed together, alphabetically. Hiding never
// changes a stored order, so unhiding returns an item to the place it had.
import Foundation

nonisolated enum HiddenKind: Int, Sendable {
    case device, group, app, alert
}

nonisolated struct HiddenItem: Identifiable, Equatable, Sendable {
    let kind: HiddenKind
    /// Device UID, group priority entry UID, app identifier, or `SoundsOrdering.alertID`.
    let key: String
    let name: String

    var id: String { "\(kind.rawValue)-\(key)" }
}

nonisolated enum HiddenList {
    /// By display name with `localizedStandardCompare` (가나다 for Korean, alphabetical for
    /// English); equal names keep devices, groups, apps, alert order, then their input order.
    static func sorted(_ items: [HiddenItem]) -> [HiddenItem] {
        items.enumerated().sorted { a, b in
            let c = a.element.name.localizedStandardCompare(b.element.name)
            if c != .orderedSame { return c == .orderedAscending }
            if a.element.kind != b.element.kind { return a.element.kind.rawValue < b.element.kind.rawValue }
            return a.offset < b.offset
        }.map(\.element)
    }

    /// Normal-mode output/input list: hidden devices are left out, but the one in use stays.
    /// If nothing is left, the whole list is shown.
    static func normalModeDevices(all: [AudioDevice], defaultUID: String?, isHidden: (String) -> Bool) -> [AudioDevice] {
        let filtered = all.filter { $0.uid == defaultUID || !isHidden($0.uid) }
        return filtered.isEmpty ? all : filtered
    }

    /// Normal-mode groups: hidden groups are left out, but the one that is on stays (same rule
    /// as devices).
    static func normalModeGroups(_ groups: [OutputGroup], activeID: UUID?, isHidden: (UUID) -> Bool) -> [OutputGroup] {
        groups.filter { $0.id == activeID || !isHidden($0.id) }
    }

    /// `full` is a stored order that still holds the hidden entries; `visible` is the same list
    /// without them. Index in `full` (after `id` is taken out of it) that puts `id` at
    /// `visibleTarget` of the visible list: right before the visible entry it displaces, or right
    /// after the last visible one.
    static func fullInsertionIndex(full: [String], visible: [String], id: String, visibleTarget: Int) -> Int {
        let rest = full.filter { $0 != id }
        let visibleRest = visible.filter { $0 != id }
        guard !visibleRest.isEmpty else { return min(max(visibleTarget, 0), rest.count) }
        if visibleTarget >= visibleRest.count {
            let last = visibleRest[visibleRest.count - 1]
            return (rest.firstIndex(of: last) ?? (rest.count - 1)) + 1
        }
        return rest.firstIndex(of: visibleRest[max(visibleTarget, 0)]) ?? rest.count
    }

    /// `full` after dragging `id` to `visibleTarget` of the visible list; hidden entries keep
    /// their positions relative to the rows around them.
    static func moved(full: [String], visible: [String], id: String, visibleTarget: Int) -> [String] {
        guard full.contains(id) else { return full }
        let index = fullInsertionIndex(full: full, visible: visible, id: id, visibleTarget: visibleTarget)
        var result = full.filter { $0 != id }
        result.insert(id, at: min(index, result.count))
        return result
    }
}

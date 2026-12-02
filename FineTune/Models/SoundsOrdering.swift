// FineTune/Models/SoundsOrdering.swift
// BetterTune: the order of the Sounds rows. Pinned apps (and the alert row once it was placed)
// keep the user's order at the top; every other app follows in the default order.
import Foundation

nonisolated enum SoundsOrdering {
    static let alertID = "systemsoundserverd"

    /// `pinned` and `unpinned` are in their default order. The alert row is the last row until
    /// it appears in `order`.
    static func arrange(pinned: [String], unpinned: [String], includeAlert: Bool, order: [String]) -> [String] {
        let pinnedSet = Set(pinned).union(includeAlert ? [alertID] : [])
        var ordered: [String] = []
        for id in order where pinnedSet.contains(id) && !ordered.contains(id) { ordered.append(id) }
        var result = ordered + pinned.filter { !ordered.contains($0) } + unpinned
        if includeAlert && !ordered.contains(alertID) { result.append(alertID) }
        return result
    }

    /// The list after dragging `id` to index `target` of the resulting list, and the new stored
    /// order. An app dropped anywhere becomes pinned; the alert row only joins the order once it
    /// was dragged (or already was in it).
    static func afterDrag(list: [String], id: String, to target: Int, pinned: Set<String>, order: [String])
        -> (list: [String], order: [String]) {
        guard let from = list.firstIndex(of: id) else { return (list, order) }
        var moved = list
        moved.remove(at: from)
        moved.insert(id, at: min(max(target, 0), moved.count))
        let keepAlert = id == alertID || order.contains(alertID)
        let keep = pinned.union([id]).union(keepAlert ? [alertID] : [])
        return (moved, moved.filter { keep.contains($0) })
    }
}

// FineTune/Models/DirectListing.swift
// BetterTune: which Direct rows the popup lists and in what order. Same rules as Sounds:
// pinned apps keep the user's order at the top, the rest follow by name; the normal popup lists
// running and pinned apps and leaves hidden ones out; edit mode lists every app.
import Foundation

nonisolated struct DirectEntry: Equatable, Sendable {
    let id: String
    let name: String
    let isRunning: Bool
    let isPinned: Bool
    let isHidden: Bool
}

nonisolated enum DirectListing {
    private static func byName(_ a: DirectEntry, _ b: DirectEntry) -> Bool {
        a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
    }

    /// Every entry, hidden ones included: pinned in the stored order (new pins by name), then
    /// unpinned running apps by name, then the apps that are not running by name.
    static func arrange(_ entries: [DirectEntry], order: [String]) -> [String] {
        let pinned = entries.filter(\.isPinned).sorted(by: byName).map(\.id)
        let running = entries.filter { !$0.isPinned && $0.isRunning }.sorted(by: byName).map(\.id)
        let idle = entries.filter { !$0.isPinned && !$0.isRunning }.sorted(by: byName).map(\.id)
        return SoundsOrdering.arrange(pinned: pinned, unpinned: running + idle, includeAlert: false, order: order)
    }

    /// The normal popup: running or pinned, never hidden. `arranged` is `arrange`'s result.
    static func normalMode(_ entries: [DirectEntry], arranged: [String]) -> [String] {
        let byID = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return arranged.filter { id in byID[id].map { !$0.isHidden && ($0.isRunning || $0.isPinned) } ?? false }
    }

    /// Edit mode's draggable rows: every app that is not hidden.
    static func editMode(_ entries: [DirectEntry], arranged: [String]) -> [String] {
        let hidden = Set(entries.filter(\.isHidden).map(\.id))
        return arranged.filter { !hidden.contains($0) }
    }

    /// Hidden apps, by name: the bottom of the Direct section in edit mode.
    static func hidden(_ entries: [DirectEntry]) -> [String] {
        entries.filter(\.isHidden).sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }.map(\.id)
    }
}

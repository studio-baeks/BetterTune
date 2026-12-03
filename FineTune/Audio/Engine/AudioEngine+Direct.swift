// FineTune/Audio/Engine/AudioEngine+Direct.swift
// BetterTune: the Direct section's rows. Direct apps are never tapped; they get the same pin and
// hide rules as Sounds (flags are keyed by persistence id, so they survive a move to Sounds).
import Foundation

extension AudioEngine {
    /// One Direct app: the stored info plus its live state.
    struct DirectRow: Identifiable, Equatable {
        let info: IgnoredAppInfo
        let isRunning: Bool
        let isPinned: Bool
        let isHidden: Bool
        var id: String { info.persistenceIdentifier }
        var entry: DirectEntry {
            DirectEntry(id: id, name: info.displayName, isRunning: isRunning, isPinned: isPinned, isHidden: isHidden)
        }
    }

    /// Every Direct app in list order (hidden ones included).
    var directRows: [DirectRow] {
        let running = Set(apps.map(\.persistenceIdentifier))
        let rows = settingsManager.getIgnoredAppInfo().map {
            DirectRow(
                info: $0,
                isRunning: running.contains($0.persistenceIdentifier),
                isPinned: settingsManager.isPinned($0.persistenceIdentifier),
                isHidden: settingsManager.isAppHidden($0.persistenceIdentifier))
        }
        let byID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return DirectListing.arrange(rows.map(\.entry), order: settingsManager.directOrder).compactMap { byID[$0] }
    }

    /// The normal popup's Direct rows: running or pinned apps, hidden ones left out.
    var normalDirectRows: [DirectRow] {
        let rows = directRows
        let ids = Set(DirectListing.normalMode(rows.map(\.entry), arranged: rows.map(\.id)))
        return rows.filter { ids.contains($0.id) }
    }

    /// Edit mode's draggable Direct rows: every app that is not hidden.
    var editDirectRows: [DirectRow] {
        directRows.filter { !$0.isHidden }
    }

    /// Edit mode's hidden Direct apps, by name (bottom of the section).
    var hiddenDirectRows: [DirectRow] {
        let rows = directRows
        let byID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return DirectListing.hidden(rows.map(\.entry)).compactMap { byID[$0] }
    }

    func setDirectPinned(id: String, pinned: Bool) {
        if pinned {
            guard let info = settingsManager.getIgnoredAppInfo().first(where: { $0.persistenceIdentifier == id }) else { return }
            settingsManager.pinApp(id, info: PinnedAppInfo(
                persistenceIdentifier: id, displayName: info.displayName, bundleID: info.bundleID))
        } else {
            settingsManager.unpinApp(id)
        }
    }

    /// Edit-mode drag within Direct: `visibleTarget` is a slot of the list without hidden rows.
    /// The dropped app becomes pinned and the new order is stored; hidden pinned apps keep their
    /// positions.
    func moveVisibleDirectRow(id: String, visibleTarget: Int) {
        let rows = directRows
        let full = rows.map(\.id)
        guard full.contains(id) else { return }
        let visible = editDirectRows.map(\.id)
        let target = HiddenList.fullInsertionIndex(full: full, visible: visible, id: id, visibleTarget: visibleTarget)
        let pinned = Set(rows.filter(\.isPinned).map(\.id))
        if !pinned.contains(id) { setDirectPinned(id: id, pinned: true) }
        let result = SoundsOrdering.afterDrag(list: full, id: id, to: target, pinned: pinned, order: settingsManager.directOrder)
        settingsManager.setDirectOrder(result.order)
    }
}

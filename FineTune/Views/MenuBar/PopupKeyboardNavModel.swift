// FineTune/Views/MenuBar/PopupKeyboardNavModel.swift
import Foundation

@MainActor
@Observable
final class PopupKeyboardNavModel {
    enum RowID: Hashable {
        case group(id: UUID)
        case device(uid: String)
        case app(persistenceID: String)
    }

    private(set) var orderedRowIDs: [RowID] = []

    func syncOrder(
        groupIDs: [UUID] = [],
        priorityOrder: [String] = [],
        activeDevices: [AudioDevice],
        appPersistenceIDs: [String],
        isEditingPriority: Bool
    ) {
        guard !isEditingPriority else {
            orderedRowIDs = []
            return
        }
        var next: [RowID] = []
        next.reserveCapacity(activeDevices.count + appPersistenceIDs.count)
        if priorityOrder.isEmpty {
            for id in groupIDs { next.append(.group(id: id)) }
            for device in activeDevices { next.append(.device(uid: device.uid)) }
        } else {
            // Groups and devices interleave by the merged priority order.
            let entries = groupIDs.map { ($0, OutputGroup.priorityEntry(for: $0)) }
            let rank = Dictionary(priorityOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
            var merged: [(rank: Int, row: RowID)] = []
            for (id, entry) in entries { merged.append((rank[entry] ?? -1, .group(id: id))) }
            for device in activeDevices { merged.append((rank[device.uid] ?? Int.max, .device(uid: device.uid))) }
            // Stable: ties keep insertion order (groups first, then devices as sorted).
            let indexed = merged.enumerated().sorted { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }
            next.append(contentsOf: indexed.map(\.element.row))
        }
        for id in appPersistenceIDs {
            next.append(.app(persistenceID: id))
        }
        orderedRowIDs = next
    }

    /// An expanded EQ panel whose row left the list (app stopped, unpinned or ignored) must
    /// not linger as invisible state: Escape would only clear it and the row would come back
    /// already expanded. Returns the id to keep.
    static func reconcileExpanded(_ id: String?, validIDs: Set<String>) -> String? {
        guard let id else { return nil }
        return validIDs.contains(id) ? id : nil
    }

    func next(after current: RowID?) -> RowID? {
        guard !orderedRowIDs.isEmpty else { return nil }
        guard let current else { return orderedRowIDs.first }
        guard let index = orderedRowIDs.firstIndex(of: current) else {
            return orderedRowIDs.first
        }
        let nextIndex = index + 1
        return nextIndex < orderedRowIDs.count ? orderedRowIDs[nextIndex] : nil
    }

    func previous(before current: RowID?) -> RowID? {
        guard !orderedRowIDs.isEmpty else { return nil }
        guard let current else { return nil }
        guard let index = orderedRowIDs.firstIndex(of: current) else {
            return nil
        }
        return index > 0 ? orderedRowIDs[index - 1] : nil
    }

    func defaultFocus(defaultOutputUID: String?, engagedGroupID: UUID? = nil) -> RowID? {
        guard !orderedRowIDs.isEmpty else { return nil }
        if let engagedGroupID, orderedRowIDs.contains(.group(id: engagedGroupID)) {
            return .group(id: engagedGroupID)
        }
        if let uid = defaultOutputUID {
            let candidate = RowID.device(uid: uid)
            if orderedRowIDs.contains(candidate) {
                return candidate
            }
        }
        return orderedRowIDs.first
    }
}

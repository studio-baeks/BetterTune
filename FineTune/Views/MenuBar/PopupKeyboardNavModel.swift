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
        for id in groupIDs {
            next.append(.group(id: id))
        }
        for device in activeDevices {
            next.append(.device(uid: device.uid))
        }
        for id in appPersistenceIDs {
            next.append(.app(persistenceID: id))
        }
        orderedRowIDs = next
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

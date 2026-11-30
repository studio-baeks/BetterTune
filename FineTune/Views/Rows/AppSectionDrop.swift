// FineTune/Views/Rows/AppSectionDrop.swift
// BetterTune: drag & drop between the Apps and Direct sections (edit mode).
import Foundation

enum AppSection: Equatable {
    case apps, direct
}

enum AppSectionDrop {
    enum Action: Equatable {
        case moveToDirect(String)
        case moveToApps(String)
    }

    private static let prefix = "bt-app:"

    /// Drag payload for an app row, tagged so device-reorder drags are never mistaken for it.
    static func payload(for persistenceID: String) -> String { prefix + persistenceID }

    static func decode(_ payload: String) -> String? {
        guard payload.hasPrefix(prefix) else { return nil }
        let id = String(payload.dropFirst(prefix.count))
        return id.isEmpty ? nil : id
    }

    /// What dropping `payload` on `target` should do, given which apps are currently direct.
    /// Dropping on the section the app is already in is a no-op.
    static func resolve(payload: String, target: AppSection, directIDs: Set<String>) -> Action? {
        guard let id = decode(payload) else { return nil }
        let isDirect = directIDs.contains(id)
        switch target {
        case .direct: return isDirect ? nil : .moveToDirect(id)
        case .apps: return isDirect ? .moveToApps(id) : nil
        }
    }
}

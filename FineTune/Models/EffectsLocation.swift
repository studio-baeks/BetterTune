// FineTune/Models/EffectsLocation.swift
// BetterTune: where an Audio Unit effect chain lives (design §9).
import Foundation

nonisolated enum EffectsLocation: Hashable, Sendable, CustomStringConvertible {
    /// Per-app strip (persistence identifier).
    case app(String)
    /// Per-device lane (device UID).
    case device(String)
    /// Master chain of the system bus.
    case master

    /// Stable persistence key: "app:<id>", "device:<uid>", "master".
    var key: String {
        switch self {
        case .app(let id): "app:\(id)"
        case .device(let uid): "device:\(uid)"
        case .master: "master"
        }
    }

    init?(key: String) {
        if key == "master" { self = .master; return }
        if key.hasPrefix("app:"), key.count > 4 { self = .app(String(key.dropFirst(4))); return }
        if key.hasPrefix("device:"), key.count > 7 { self = .device(String(key.dropFirst(7))); return }
        return nil
    }

    var description: String { key }
}

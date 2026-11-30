// FineTune/Audio/HAL/EngineMode.swift
// Master switch between the legacy per-app engine and the mix-bus engine (design §13).
import Foundation

/// Which audio engine builds the signal path. Persisted in `AppSettings.engineMode`.
///
/// Decoding is deliberately tolerant: an unknown string, a wrong JSON type or `null` all
/// decode to `.legacy`, so a settings file written by a newer build (or damaged by hand)
/// can never push the user onto the experimental engine or fail to load.
nonisolated enum EngineMode: String, Codable, Sendable, CaseIterable {
    /// One tap + aggregate + IOProc per app (the shipping engine).
    case legacy
    /// One aggregate per bus; effects on the mix run once per output.
    case bus

    init(from decoder: Decoder) throws {
        guard let container = try? decoder.singleValueContainer(),
              let raw = try? container.decode(String.self),
              let mode = EngineMode(rawValue: raw) else {
            self = .legacy
            return
        }
        self = mode
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

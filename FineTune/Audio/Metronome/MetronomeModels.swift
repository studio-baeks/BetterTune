// FineTune/Audio/Metronome/MetronomeModels.swift
// BetterTune: metronome settings, enums and URL command parsing (pure values, no audio).
import Foundation

nonisolated enum MetronomeSubdivision: Int, Codable, CaseIterable, Sendable {
    case none = 1, eighths = 2, triplets = 3, sixteenths = 4

    /// Clicks per beat.
    var ticksPerBeat: Int { rawValue }

    func displayName(_ locale: Locale) -> String {
        switch self {
        case .none: l10n("Quarter notes", locale)
        case .eighths: l10n("8th notes", locale)
        case .triplets: l10n("Triplets", locale)
        case .sixteenths: l10n("16th notes", locale)
        }
    }
}

nonisolated enum MetronomeSound: Int, Codable, CaseIterable, Sendable {
    case click = 0, wood, beep

    func displayName(_ locale: Locale) -> String {
        switch self {
        case .click: l10n("Click", locale)
        case .wood: l10n("Wood", locale)
        case .beep: l10n("Beep", locale)
        }
    }
}

nonisolated struct MetronomeSettings: Codable, Equatable, Sendable {
    static let bpmRange = 30...300
    static let beatsRange = 1...12

    var bpm: Int = 100
    var beatsPerBar: Int = 4
    var accentEnabled: Bool = true
    var subdivision: MetronomeSubdivision = .none
    var sound: MetronomeSound = .click
    var volume: Double = 1.0
    /// nil = "BetterTune Output" (follows the macOS default, so it goes through the active group).
    var outputDeviceUID: String? = nil
    /// Whether the popup shows the metronome strip.
    var showStrip: Bool = false

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = MetronomeSettings()
        bpm = Self.clampBPM(try c.decodeIfPresent(Int.self, forKey: .bpm) ?? d.bpm)
        beatsPerBar = min(max(try c.decodeIfPresent(Int.self, forKey: .beatsPerBar) ?? d.beatsPerBar, 1), 12)
        accentEnabled = try c.decodeIfPresent(Bool.self, forKey: .accentEnabled) ?? d.accentEnabled
        subdivision = (try? c.decodeIfPresent(MetronomeSubdivision.self, forKey: .subdivision)) ?? d.subdivision
        sound = (try? c.decodeIfPresent(MetronomeSound.self, forKey: .sound)) ?? d.sound
        let v = try c.decodeIfPresent(Double.self, forKey: .volume) ?? d.volume
        volume = v.isFinite ? min(max(v, 0), 1) : d.volume
        outputDeviceUID = try c.decodeIfPresent(String.self, forKey: .outputDeviceUID)
        showStrip = try c.decodeIfPresent(Bool.self, forKey: .showStrip) ?? d.showStrip
    }

    static func clampBPM(_ bpm: Int) -> Int { min(max(bpm, bpmRange.lowerBound), bpmRange.upperBound) }
}

/// A parsed `bettertune://metronome?...` request.
nonisolated struct MetronomeURLCommand: Equatable, Sendable {
    enum Power: Equatable, Sendable { case on, off, toggle }

    var power: Power?
    var bpm: Int?

    /// nil when a parameter is present but invalid.
    /// `on` may be true|false|toggle (also 1/0/yes/no); a bare `bettertune://metronome` toggles.
    static func parse(_ items: [URLQueryItem]) -> MetronomeURLCommand? {
        func value(_ name: String) -> String? {
            items.first { $0.name.lowercased() == name && !($0.value ?? "").isEmpty }?.value
        }
        var command = MetronomeURLCommand()
        if let raw = value("on")?.lowercased() {
            switch raw {
            case "toggle": command.power = .toggle
            case "true", "1", "yes": command.power = .on
            case "false", "0", "no": command.power = .off
            default: return nil
            }
        }
        if let raw = value("bpm") {
            guard let bpm = Int(raw), MetronomeSettings.bpmRange.contains(bpm) else { return nil }
            command.bpm = bpm
        }
        if command.power == nil && command.bpm == nil { command.power = .toggle }
        return command
    }
}

// FineTune/Views/Effects/EffectsLogic.swift
// BetterTune: UI-independent rules for the effects, balance and leveler controls.
import AudioToolbox
import Foundation

// MARK: - Engine gating

/// Effects, balance and leveler render only in the mix-bus engine (design 9.1).
nonisolated enum EffectsGating {
    static var requiresBusNote: String { String(localized: "Requires the Mix bus engine") }
    static var busUnavailableNote: String { String(localized: "Available after hardware validation") }

    /// The engine that is really in charge. A persisted `.bus` is ignored until the bus
    /// engine has been declared ready.
    static func effectiveMode(requested: EngineMode, busReady: Bool) -> EngineMode {
        requested == .bus && busReady ? .bus : .legacy
    }

    /// The controls take effect only while the bus engine is the one that is running; the
    /// persisted engine setting alone says nothing (the bus may be unavailable or have failed).
    static func controlsEnabled(busRunning: Bool) -> Bool { busRunning }

    /// Whether the user may pick `mode` in the Engine row.
    static func isSelectable(_ mode: EngineMode, busReady: Bool) -> Bool {
        mode == .legacy || busReady
    }

    /// Value to store when the user clicks `mode`; nil when the click must be ignored.
    static func selection(_ mode: EngineMode, busReady: Bool) -> EngineMode? {
        isSelectable(mode, busReady: busReady) ? mode : nil
    }

    static func displayName(_ mode: EngineMode) -> String {
        switch mode {
        case .legacy: String(localized: "Legacy")
        case .bus: BusEngineAvailability.isReady ? String(localized: "Mix bus") : String(localized: "Mix bus (beta)")
        }
    }

    static func summary(_ mode: EngineMode) -> String {
        switch mode {
        case .legacy: String(localized: "One tap per app. Stable, no effects, balance or leveler.")
        case .bus: String(localized: "One mix per output. Adds effects, balance and the leveler.")
        }
    }
}

// MARK: - Balance

/// Mapping between the stored balance (-1 left ... +1 right), the slider position and
/// the label. The slider has a detent around the centre.
nonisolated enum BalanceMapping {
    /// Half-width of the centre detent, in percent of full deflection.
    static let detentPercent = 4.0

    static func clamped(_ value: Float) -> Float {
        value.isFinite ? min(max(value, -1), 1) : 0
    }

    /// Whole percent, -100 ... 100.
    static func percent(for value: Float) -> Int {
        Int((Double(clamped(value)) * 100).rounded())
    }

    /// Stored value for a raw slider percent, with the detent applied.
    static func value(forPercent percent: Double) -> Float {
        guard percent.isFinite else { return 0 }
        let p = min(max(percent, -100), 100)
        if abs(p) <= detentPercent { return 0 }
        return Float((p.rounded()) / 100)
    }

    /// Stored value for a slider position 0 ... 1 (0 = full left).
    static func value(forFraction fraction: Double) -> Float {
        guard fraction.isFinite else { return 0 }
        return value(forPercent: (min(max(fraction, 0), 1) * 2 - 1) * 100)
    }

    static func fraction(for value: Float) -> Double {
        (Double(clamped(value)) + 1) / 2
    }

    /// Keyboard and VoiceOver step, in percent.
    static let stepPercent = 5.0

    static func stepped(_ stored: Float, by steps: Int) -> Float {
        let current = Double(clamped(stored)) * 100
        // Stepping out of the detent lands on the first step beyond it.
        var target = current + Double(steps) * stepPercent
        if current == 0, abs(target) <= detentPercent {
            target = steps > 0 ? detentPercent + 1 : -(detentPercent + 1)
        }
        return value(forPercent: target)
    }

    static func label(for value: Float) -> String {
        let p = percent(for: value)
        if p == 0 { return String(localized: "Center") }
        return p < 0 ? String(localized: "L \(-p)") : String(localized: "R \(p)")
    }
}

// MARK: - Latency text

nonisolated enum EffectsFormatting {
    /// "5.8 ms" for a latency in frames, empty when there is none.
    static func latency(frames: Int, sampleRate: Double = 48_000) -> String {
        guard frames > 0, sampleRate > 0 else { return "" }
        let ms = Double(frames) / sampleRate * 1000
        return ms < 10 ? String(format: "%.1f ms", ms) : String(format: "%.0f ms", ms)
    }
}

// MARK: - Plugin browser

/// One selectable row of the plugin browser.
struct PluginBrowserEntry: Identifiable, Equatable {
    var info: AUPluginInfo
    /// Non-nil when the plugin cannot be added (quarantined), shown under the name.
    var disabledReason: String?
    var id: AUComponentID { info.id }
    var isDisabled: Bool { disabledReason != nil }
}

struct PluginBrowserGroup: Identifiable, Equatable {
    var manufacturer: String
    var entries: [PluginBrowserEntry]
    var id: String { manufacturer }
}

nonisolated enum PluginBrowserModel {
    /// Apple effect units that make no sense in a mix chain: network and codec test units.
    static let hiddenAppleSubTypes: Set<UInt32> = [
        AUComponentID.code("nsnd"),   // AUNetSend
        AUComponentID.code("raac"),   // AURoundTripAAC
        AUComponentID.code("ipte"),   // AUiPodEQ
        AUComponentID.code("ipto"),   // AUiPodTimeOther
        AUComponentID.code("ipti"),   // AUiPodTime
        AUComponentID.code("ipsp"),   // AUiPodSpeed
    ]
    static let hiddenAppleNames: Set<String> = [
        "AUNetSend", "AURoundTripAAC", "AUiPodEQ", "AUiPodTimeOther", "AUiPodTime", "AUiPodSpeed",
    ]

    static func isHidden(_ info: AUPluginInfo) -> Bool {
        guard info.isAppleBuiltIn else { return false }
        return hiddenAppleSubTypes.contains(info.id.subType)
            || hiddenAppleNames.contains(info.name)
            || hiddenAppleNames.contains(info.name.replacingOccurrences(of: " ", with: ""))
    }

    static func matches(_ info: AUPluginInfo, query: String) -> Bool {
        let terms = query.split(whereSeparator: \.isWhitespace)
        guard !terms.isEmpty else { return true }
        let haystack = "\(info.name) \(info.manufacturerName)"
        return terms.allSatisfy {
            haystack.range(of: String($0), options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
    }

    /// Plugins grouped by manufacturer (alphabetical, plugins alphabetical inside), with
    /// hidden units removed and the search query applied.
    static func groups(plugins: [AUPluginInfo],
                       query: String,
                       disabledReason: (AUComponentID) -> String?) -> [PluginBrowserGroup] {
        var byManufacturer: [String: [PluginBrowserEntry]] = [:]
        for info in plugins where !isHidden(info) && matches(info, query: query) {
            let maker = info.manufacturerName.isEmpty ? String(localized: "Unknown") : info.manufacturerName
            byManufacturer[maker, default: []].append(
                PluginBrowserEntry(info: info, disabledReason: disabledReason(info.id)))
        }
        return byManufacturer
            .map { maker, entries in
                PluginBrowserGroup(
                    manufacturer: maker,
                    entries: entries.sorted {
                        $0.info.name.localizedCaseInsensitiveCompare($1.info.name) == .orderedAscending
                    })
            }
            .sorted { $0.manufacturer.localizedCaseInsensitiveCompare($1.manufacturer) == .orderedAscending }
    }
}

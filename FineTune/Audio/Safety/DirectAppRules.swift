// FineTune/Audio/Safety/DirectAppRules.swift
import Foundation

/// BetterTune: apps that are never tapped by default (PS-3).
///
/// Amp sims, DAWs and call apps need the shortest possible path to the hardware, so BetterTune
/// leaves them alone. Rules are exact bundle IDs or prefixes (for vendors that ship a new bundle
/// ID per major version, e.g. `com.apple.logic10`, `com.steinberg.cubase13`). Matching is
/// case-insensitive. Helper processes resolve to their parent app before matching.
struct DirectAppRule: Equatable, Sendable {
    enum Category: String, Sendable {
        case instrument  // amp sims and plug-in hosts
        case daw
        case call
    }

    enum Match: Equatable, Sendable {
        case exact(String)
        case prefix(String)
    }

    let name: String
    let category: Category
    let match: Match

    func matches(_ bundleID: String) -> Bool {
        let id = bundleID.lowercased()
        switch match {
        case .exact(let value): return id == value.lowercased()
        case .prefix(let value): return id.hasPrefix(value.lowercased())
        }
    }
}

struct DirectAppRules: Sendable {
    let rules: [DirectAppRule]

    init(rules: [DirectAppRule]) {
        self.rules = rules
    }

    /// Default list. IDs marked (verified) were read from apps installed on the development Mac;
    /// the rest come from vendor bundles/docs. Prefixes cover versioned bundle IDs.
    static let `default` = DirectAppRules(rules: [
        // Amp sims and instrument hosts
        DirectAppRule(name: "AmpliTube / IK Multimedia", category: .instrument, match: .prefix("com.ikmultimedia.")),  // com.ikmultimedia.AmpliTube5 (verified)
        DirectAppRule(name: "Guitar Rig / Native Instruments", category: .instrument, match: .prefix("com.native-instruments.")),
        DirectAppRule(name: "BIAS FX / Positive Grid", category: .instrument, match: .prefix("com.positivegrid.")),
        DirectAppRule(name: "Neural DSP", category: .instrument, match: .prefix("com.neuraldsp.")),
        DirectAppRule(name: "MainStage", category: .instrument, match: .prefix("com.apple.mainstage")),
        // DAWs
        DirectAppRule(name: "Logic Pro", category: .daw, match: .prefix("com.apple.logic")),
        DirectAppRule(name: "GarageBand", category: .daw, match: .prefix("com.apple.garageband")),
        DirectAppRule(name: "Ableton Live", category: .daw, match: .prefix("com.ableton.live")),
        DirectAppRule(name: "Pro Tools", category: .daw, match: .prefix("com.avid.protools")),
        DirectAppRule(name: "Cubase", category: .daw, match: .prefix("com.steinberg.cubase")),
        DirectAppRule(name: "Nuendo", category: .daw, match: .prefix("com.steinberg.nuendo")),
        DirectAppRule(name: "Studio One", category: .daw, match: .prefix("com.presonus.studioone")),
        DirectAppRule(name: "Reaper", category: .daw, match: .prefix("com.cockos.reaper")),
        DirectAppRule(name: "Bitwig Studio", category: .daw, match: .prefix("com.bitwig.")),
        DirectAppRule(name: "FL Studio", category: .daw, match: .prefix("com.image-line.")),
        // Calls (echo cancellation depends on an untouched output path)
        DirectAppRule(name: "FaceTime", category: .call, match: .exact("com.apple.FaceTime")),  // verified
        DirectAppRule(name: "Zoom", category: .call, match: .prefix("us.zoom.")),
        DirectAppRule(name: "Microsoft Teams", category: .call, match: .prefix("com.microsoft.teams")),
        DirectAppRule(name: "Discord", category: .call, match: .prefix("com.hnc.Discord")),  // verified
    ])

    /// First rule matching the bundle ID. Apps without a bundle ID never match.
    func rule(for bundleID: String?) -> DirectAppRule? {
        guard let bundleID, !bundleID.isEmpty else { return nil }
        return rules.first { $0.matches(bundleID) }
    }

    func matches(bundleID: String?) -> Bool {
        rule(for: bundleID) != nil
    }

    /// True when an app that just appeared should be put on the direct (ignored) list.
    /// `sendToGroups` (the per-app override) keeps a rule-matched app tapped, except in performance mode.
    func shouldAutoIgnore(bundleID: String?, isIgnored: Bool, isOptedOut: Bool,
                          sendToGroups: Bool = false, performanceActive: Bool = false) -> Bool {
        guard !isIgnored, !isOptedOut else { return false }
        if sendToGroups && !performanceActive { return false }
        return matches(bundleID: bundleID)
    }
}

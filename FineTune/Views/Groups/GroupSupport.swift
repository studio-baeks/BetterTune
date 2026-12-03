// FineTune/Views/Groups/GroupSupport.swift
// BetterTune: small shared pieces of the Output Groups UI (text helpers, device names for
// members that are offline, popup → settings navigation).
import Foundation
import Observation

// MARK: - Summaries

nonisolated enum GroupSummary {
    /// "Speakers + Headphones", "Speakers + Headphones + 1 more", "No devices".
    static func members(names: [String], maxNames: Int = 2, locale: Locale) -> String {
        guard !names.isEmpty else { return l10n("No devices", locale) }
        let shown = names.prefix(max(1, maxNames))
        var text = shown.joined(separator: " + ")
        let rest = names.count - shown.count
        if rest > 0 { text += l10n(" + \(rest) more", locale) }
        return text
    }

    /// Why a group cannot be turned on, or nil when it can.
    /// `missing` are the names of required members that are not connected.
    static func unavailableReason(connectedCount: Int, missing: [String], locale: Locale) -> String? {
        if connectedCount == 0 { return l10n("No devices connected", locale) }
        guard !missing.isEmpty else { return nil }
        return missing.count == 1 ? l10n("\(missing[0]) is not connected", locale) : l10n("\(missing.count) devices are not connected", locale)
    }

    /// Default name for a group created without one: "Group", "Group 2", "Group 3"…
    static func newGroupName(existing: [String], locale: Locale) -> String {
        let taken = Set(existing.map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
        let base = l10n("Group", locale)
        if !taken.contains(base.lowercased()) { return base }
        var n = 2
        while taken.contains("\(base) \(n)".lowercased()) { n += 1 }
        return "\(base) \(n)"
    }

    /// Members for a group created from the popup: the current default device first, then the
    /// next device in priority order. A group needs two devices to be useful, so fewer
    /// connected devices simply give a smaller starting set.
    static func initialMemberUIDs(defaultUID: String?, orderedUIDs: [String], limit: Int = 2) -> [String] {
        var picked: [String] = []
        if let defaultUID, orderedUIDs.contains(defaultUID) { picked.append(defaultUID) }
        for uid in orderedUIDs where picked.count < limit && !picked.contains(uid) {
            picked.append(uid)
        }
        return Array(picked.prefix(limit))
    }

    /// A trimmed name, or the fallback when the text is blank.
    static func cleanedName(_ text: String, fallback: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : trimmed
    }
}

// MARK: - Remembered device names

/// Group members are stored by UID only. This remembers the last name seen for each UID so a
/// disconnected member still reads "Desk Speakers" instead of a UID.
nonisolated enum GroupDeviceNames {
    private static let defaultsKey = "BetterTuneKnownDeviceNames"

    static func remember(_ pairs: [(uid: String, name: String)], defaults: UserDefaults = .standard) {
        var known = defaults.dictionary(forKey: defaultsKey) as? [String: String] ?? [:]
        var changed = false
        for pair in pairs where !pair.name.isEmpty && known[pair.uid] != pair.name {
            known[pair.uid] = pair.name
            changed = true
        }
        if changed { defaults.set(known, forKey: defaultsKey) }
    }

    static func name(for uid: String, defaults: UserDefaults = .standard) -> String? {
        (defaults.dictionary(forKey: defaultsKey) as? [String: String])?[uid]
    }
}

// MARK: - Popup → Settings navigation

/// Lets the popup open the Settings window on a given tab and group. The settings root
/// consumes the request when it appears or when a new one arrives while it is open.
@MainActor
@Observable
final class SettingsNavigator {
    static let shared = SettingsNavigator()

    var requestedSection: SettingsRootView.Section?
    var requestedGroupID: UUID?
    /// The popup's "+ Add Group": Settings opens on Output Groups with the New Group sheet.
    var requestedNewGroup = false

    init() {}

    func showOutputGroups(groupID: UUID? = nil, newGroup: Bool = false) {
        requestedGroupID = groupID
        requestedNewGroup = newGroup
        requestedSection = .outputGroups
    }

    /// Returns and clears the request to present the New Group sheet.
    func takeRequestedNewGroup() -> Bool {
        defer { requestedNewGroup = false }
        return requestedNewGroup
    }

    func clearSectionRequest() {
        requestedSection = nil
    }

    /// Returns and clears the group the popup asked to edit.
    func takeRequestedGroupID() -> UUID? {
        defer { requestedGroupID = nil }
        return requestedGroupID
    }
}

// FineTune/Views/Groups/GroupDraft.swift
// BetterTune: the editable state behind the popup's inline group editor. Pure value logic
// (membership, validation, building the group to save) so it can be tested without the UI.
import Foundation

nonisolated struct GroupDraft: Equatable, Sendable, Identifiable {
    /// The group as it was when the editor opened. Fields the inline editor does not show
    /// (icon, per-device delay and trim) are carried over untouched.
    private(set) var base: OutputGroup
    var name: String
    let isNew: Bool
    /// Members unchecked in this editor session, so checking them again restores their
    /// delay, trim, EQ and channel mode instead of starting from defaults.
    private var removed: [String: GroupMember] = [:]

    static let minimumMembers = 2

    init(editing group: OutputGroup) {
        base = group
        name = group.name
        isNew = false
    }

    /// A new group: default name, starting members chosen like the old one-tap flow.
    init(existingNames: [String], defaultUID: String?, orderedUIDs: [String], locale: Locale) {
        let name = GroupSummary.newGroupName(existing: existingNames, locale: locale)
        let members = GroupSummary.initialMemberUIDs(defaultUID: defaultUID, orderedUIDs: orderedUIDs)
        base = OutputGroup(name: name, members: members.map { GroupMember(deviceUID: $0) })
        self.name = name
        isNew = true
    }

    var id: UUID { base.id }
    var members: [GroupMember] { base.members }
    var clockDeviceUID: String? { base.clockDeviceUID }
    var onMemberLoss: MemberLossPolicy { get { base.onMemberLoss } set { base.onMemberLoss = newValue } }
    var autoActivate: Bool { get { base.autoActivate } set { base.autoActivate = newValue } }

    func member(for uid: String) -> GroupMember? { base.member(for: uid) }

    mutating func setMember(_ uid: String, included: Bool) {
        if included {
            guard base.member(for: uid) == nil else { return }
            base.members.append(removed.removeValue(forKey: uid) ?? GroupMember(deviceUID: uid))
        } else {
            if let member = base.member(for: uid) { removed[uid] = member }
            base.members.removeAll { $0.deviceUID == uid }
            if base.clockDeviceUID == uid { base.clockDeviceUID = nil }
        }
    }

    mutating func setRequired(_ uid: String, _ required: Bool) {
        guard let index = base.members.firstIndex(where: { $0.deviceUID == uid }) else { return }
        base.members[index].isRequired = required
    }

    /// nil is Auto. A device that is not a member is ignored.
    mutating func setClock(_ uid: String?) {
        if let uid, base.member(for: uid) == nil { return }
        base.clockDeviceUID = uid
    }

    // MARK: Validation

    var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Why the draft cannot be saved yet, or nil. Duplicate names are allowed: groups are
    /// identified by id, and Settings has always allowed them.
    func validationMessage(_ locale: Locale) -> String? {
        if trimmedName.isEmpty { return l10n("Enter a name for the group.", locale) }
        if base.members.count < Self.minimumMembers { return l10n("Choose at least two devices.", locale) }
        return nil
    }

    var canSave: Bool { !trimmedName.isEmpty && base.members.count >= Self.minimumMembers }

    /// The group to hand to the engine, or nil while invalid.
    ///
    /// For an existing group pass the stored `latest` copy: only what this editor edits
    /// (name, membership, required flags, clock, loss policy, auto-activate) is applied to
    /// it, so alignment or trim changed elsewhere while the editor was open survive Save.
    func makeGroup(merging latest: OutputGroup? = nil) -> OutputGroup? {
        guard canSave else { return nil }
        var group = base
        group.name = trimmedName
        guard !isNew, var merged = latest, merged.id == base.id else { return group }
        merged.name = group.name
        merged.clockDeviceUID = group.clockDeviceUID
        merged.onMemberLoss = group.onMemberLoss
        merged.autoActivate = group.autoActivate
        merged.members = group.members.map { drafted in
            guard var current = merged.member(for: drafted.deviceUID) else { return drafted }
            current.isRequired = drafted.isRequired
            return current
        }
        return merged
    }
}

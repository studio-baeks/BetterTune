// FineTuneTests/GroupDraftTests.swift
// BetterTune: validation and editing rules of the popup's inline group editor.

import Testing
import Foundation
@testable import FineTune

@Suite("GroupDraft")
struct GroupDraftTests {
    private func newDraft(devices: [String] = ["a", "b", "c"]) -> GroupDraft {
        GroupDraft(existingNames: [], defaultUID: "b", orderedUIDs: devices, locale: enLocale)
    }

    @Test("new group starts with the default device plus the next one")
    func initialMembers() {
        let draft = newDraft()
        #expect(draft.members.map(\.deviceUID) == ["b", "a"])
        #expect(draft.name == "Group")
        #expect(draft.isNew)
        #expect(draft.canSave)
    }

    @Test("needs at least two devices")
    func minimumDevices() {
        var draft = newDraft()
        draft.setMember("a", included: false)
        #expect(!draft.canSave)
        #expect(draft.makeGroup() == nil)
        draft.setMember("c", included: true)
        #expect(draft.canSave)
        #expect(newDraft(devices: ["a"]).canSave == false)
    }

    @Test("blank or whitespace name is invalid, a padded name is trimmed")
    func nameRules() {
        var draft = newDraft()
        draft.name = "   \n"
        #expect(draft.validationMessage(enLocale) == "Enter a name for the group.")
        draft.name = "  Living room  "
        #expect(draft.makeGroup()?.name == "Living room")
    }

    @Test("duplicate names are allowed")
    func duplicateNames() {
        var draft = GroupDraft(existingNames: ["Group"], defaultUID: nil, orderedUIDs: ["a", "b"], locale: enLocale)
        #expect(draft.name == "Group 2")
        draft.name = "Group"
        #expect(draft.canSave)
    }

    @Test("removing the clock device resets the clock to Auto")
    func clockReset() {
        var draft = newDraft()
        draft.setClock("a")
        #expect(draft.clockDeviceUID == "a")
        draft.setMember("a", included: false)
        #expect(draft.clockDeviceUID == nil)
        draft.setClock("zzz")
        #expect(draft.clockDeviceUID == nil)
    }

    @Test("required flag and re-adding a member")
    func requiredFlag() {
        var draft = newDraft()
        draft.setRequired("a", false)
        #expect(draft.member(for: "a")?.isRequired == false)
        draft.setMember("a", included: true)
        #expect(draft.members.count == 2)
    }

    @Test("editing keeps fields the editor does not show")
    func editingKeepsAlignment() {
        var member = GroupMember(deviceUID: "a")
        member.delayMs = 12
        let group = OutputGroup(name: "Old", iconSymbol: "tv.fill", members: [member, GroupMember(deviceUID: "b")])
        var draft = GroupDraft(editing: group)
        #expect(!draft.isNew)
        draft.name = " New "
        let saved = draft.makeGroup()
        #expect(saved?.id == group.id)
        #expect(saved?.name == "New")
        #expect(saved?.iconSymbol == "tv.fill")
        #expect(saved?.member(for: "a")?.delayMs == 12)
    }

    @Test("saving merges onto the latest group: alignment changed meanwhile survives")
    func saveMergesLatest() {
        var b = GroupMember(deviceUID: "b")
        b.delayMs = 12
        let group = OutputGroup(name: "Old", iconSymbol: "tv.fill", members: [GroupMember(deviceUID: "a"), b])
        var draft = GroupDraft(editing: group)
        draft.name = "New"
        draft.setRequired("a", false)

        // Auto align / Settings moved b's delay and trimmed a while the popup editor was open.
        var latest = group
        latest.members[1].delayMs = 30
        latest.members[0].trimDB = -4
        latest.iconSymbol = "hifispeaker.fill"

        let saved = draft.makeGroup(merging: latest)
        #expect(saved?.name == "New")
        #expect(saved?.member(for: "b")?.delayMs == 30)
        #expect(saved?.member(for: "a")?.trimDB == -4)
        #expect(saved?.member(for: "a")?.isRequired == false)
        #expect(saved?.iconSymbol == "hifispeaker.fill")
    }

    @Test("removing then re-adding a member restores its settings")
    func readdRestoresMember() {
        var b = GroupMember(deviceUID: "b")
        b.delayMs = 12
        var draft = GroupDraft(editing: OutputGroup(name: "G", members: [GroupMember(deviceUID: "a"), b]))
        draft.setMember("b", included: false)
        draft.setMember("b", included: true)
        #expect(draft.member(for: "b")?.delayMs == 12)
    }
}

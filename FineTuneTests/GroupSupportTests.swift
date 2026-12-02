// FineTuneTests/GroupSupportTests.swift
// BetterTune: text helpers, remembered device names and buffer labels of the Output Groups UI.

import Testing
import Foundation
@testable import FineTune

@Suite("Group UI support")
struct GroupSupportTests {

    @Test("member summary shows two names then a count")
    func memberSummary() {
        #expect(GroupSummary.members(names: [], locale: enLocale) == "No devices")
        #expect(GroupSummary.members(names: ["A"], locale: enLocale) == "A")
        #expect(GroupSummary.members(names: ["A", "B"], locale: enLocale) == "A + B")
        #expect(GroupSummary.members(names: ["A", "B", "C"], locale: enLocale) == "A + B + 1 more")
        #expect(GroupSummary.members(names: ["A", "B", "C", "D"], locale: enLocale) == "A + B + 2 more")
    }

    @Test("unavailable reasons")
    func unavailable() {
        #expect(GroupSummary.unavailableReason(connectedCount: 0, missing: ["A"], locale: enLocale) == "No devices connected")
        #expect(GroupSummary.unavailableReason(connectedCount: 1, missing: ["Desk Speakers"], locale: enLocale) == "Desk Speakers is not connected")
        #expect(GroupSummary.unavailableReason(connectedCount: 1, missing: ["A", "B"], locale: enLocale) == "2 devices are not connected")
        #expect(GroupSummary.unavailableReason(connectedCount: 2, missing: [], locale: enLocale) == nil)
    }

    @Test("new group names do not collide")
    func newNames() {
        #expect(GroupSummary.newGroupName(existing: [], locale: enLocale) == "Group")
        #expect(GroupSummary.newGroupName(existing: ["Group"], locale: enLocale) == "Group 2")
        #expect(GroupSummary.newGroupName(existing: ["group", "Group 2", " GROUP 3 "], locale: enLocale) == "Group 4")
        #expect(GroupSummary.newGroupName(existing: ["Living Room"], locale: enLocale) == "Group")
    }

    @Test("a new group starts with the default device, then the next ones")
    func initialMembers() {
        #expect(GroupSummary.initialMemberUIDs(defaultUID: "b", orderedUIDs: ["a", "b", "c"]) == ["b", "a"])
        #expect(GroupSummary.initialMemberUIDs(defaultUID: nil, orderedUIDs: ["a", "b", "c"]) == ["a", "b"])
        #expect(GroupSummary.initialMemberUIDs(defaultUID: "gone", orderedUIDs: ["a", "b"]) == ["a", "b"])
        #expect(GroupSummary.initialMemberUIDs(defaultUID: "a", orderedUIDs: ["a"]) == ["a"])
        #expect(GroupSummary.initialMemberUIDs(defaultUID: nil, orderedUIDs: []).isEmpty)
    }

    @Test("blank names fall back")
    func cleanedName() {
        #expect(GroupSummary.cleanedName("  Studio  ", fallback: "Old") == "Studio")
        #expect(GroupSummary.cleanedName("   ", fallback: "Old") == "Old")
        #expect(GroupSummary.cleanedName("", fallback: "Old") == "Old")
    }

    @Test("device names are remembered for offline members")
    func rememberedNames() throws {
        let suite = "BetterTuneTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(GroupDeviceNames.name(for: "uid-1", defaults: defaults) == nil)
        GroupDeviceNames.remember([(uid: "uid-1", name: "Desk Speakers"), (uid: "uid-2", name: "")], defaults: defaults)
        #expect(GroupDeviceNames.name(for: "uid-1", defaults: defaults) == "Desk Speakers")
        #expect(GroupDeviceNames.name(for: "uid-2", defaults: defaults) == nil)
        GroupDeviceNames.remember([(uid: "uid-1", name: "Desk Speakers v2")], defaults: defaults)
        #expect(GroupDeviceNames.name(for: "uid-1", defaults: defaults) == "Desk Speakers v2")
    }

    @Test("buffer choices match what settings accepts")
    func bufferChoices() {
        #expect(IOBufferChoice.frames == [0, 64, 128, 256, 512, 1024])
        #expect(IOBufferChoice.label(frames: 0, locale: enLocale) == "Default")
        #expect(IOBufferChoice.label(frames: 128, locale: enLocale) == "128 frames (≈2.7 ms)")
        #expect(IOBufferChoice.label(frames: 1024, locale: enLocale) == "1024 frames (≈21.3 ms)")
        for frames in IOBufferChoice.frames {
            var settings = AppSettings()
            settings.ioBufferFrames = frames
            let decoded = try? JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
            #expect(decoded?.ioBufferFrames == frames)
        }
    }

    @Test("alternating clicks need two members, the others one")
    func minimumMembers() {
        #expect(TestSignalKind.alternatingClicks.minimumMembers == 2)
        #expect(TestSignalKind.clickTrain.minimumMembers == 1)
        #expect(TestSignalKind.pinkNoise.minimumMembers == 1)
    }

    @Test("titles exist for every channel mode and loss policy")
    func titles() {
        for mode in LaneChannelMode.allCases {
            #expect(!mode.title(enLocale).isEmpty)
            #expect(!mode.detail(enLocale).isEmpty)
        }
        for policy in MemberLossPolicy.allCases { #expect(!policy.title(enLocale).isEmpty) }
    }
}

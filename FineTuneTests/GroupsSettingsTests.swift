// FineTuneTests/GroupsSettingsTests.swift
// Groups live in Settings › Output Groups: routing from the popup, the New Group sheet's model,
// and groups following the same hide rules as devices.
import Testing
import AppKit
@testable import FineTune

@Suite("Groups in Settings")
@MainActor
struct GroupsSettingsTests {
    private func makeEngine() -> (AudioEngine, SettingsManager) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let settings = SettingsManager(directory: dir)
        let deviceMonitor = MockAudioDeviceMonitor()
        let engine = AudioEngine(
            permission: AudioRecordingPermission(),
            settingsManager: settings,
            autoEQProfileManager: AutoEQProfileManager(),
            deviceProvider: deviceMonitor,
            deviceVolumeMonitor: MockDeviceVolumeProviding(deviceMonitor: deviceMonitor),
            startMonitorsAutomatically: false
        )
        return (engine, settings)
    }

    // MARK: - Routing

    @Test("Add Group asks for the Output Groups tab with the New Group sheet")
    func addGroupRoute() {
        let nav = SettingsNavigator()
        nav.showOutputGroups(newGroup: true)
        #expect(nav.requestedSection == .outputGroups)
        #expect(nav.takeRequestedNewGroup())
        #expect(!nav.takeRequestedNewGroup())
        #expect(nav.takeRequestedGroupID() == nil)
    }

    @Test("the gear asks for the tab only; Edit group also names the group")
    func gearAndEditRoute() {
        let nav = SettingsNavigator()
        nav.showOutputGroups()
        #expect(nav.requestedSection == .outputGroups)
        #expect(!nav.takeRequestedNewGroup())
        let id = UUID()
        nav.clearSectionRequest()
        nav.showOutputGroups(groupID: id)
        #expect(nav.requestedSection == .outputGroups)
        #expect(nav.takeRequestedGroupID() == id)
        #expect(!nav.takeRequestedNewGroup())
    }

    // MARK: - New Group sheet

    @Test("Create saves a group with the chosen members and returns its id to select")
    func createGroup() {
        let (engine, _) = makeEngine()
        var draft = GroupDraft(existingNames: [], defaultUID: "a", orderedUIDs: ["a", "b", "c"], locale: enLocale)
        draft.setMember("b", included: false)
        draft.setMember("c", included: true)
        draft.name = "  Desk  "
        let id = GroupCreation.create(draft, in: engine)
        #expect(id != nil)
        let saved = engine.outputGroups.first { $0.id == id }
        #expect(saved?.name == "Desk")
        #expect(saved?.memberUIDs == ["a", "c"])
    }

    @Test("Create does nothing with fewer than two devices or a blank name")
    func createRequiresTwo() {
        let (engine, _) = makeEngine()
        var draft = GroupDraft(existingNames: [], defaultUID: "a", orderedUIDs: ["a", "b"], locale: enLocale)
        draft.setMember("b", included: false)
        #expect(GroupCreation.create(draft, in: engine) == nil)
        draft.setMember("b", included: true)
        draft.name = "   "
        #expect(GroupCreation.create(draft, in: engine) == nil)
        #expect(engine.outputGroups.isEmpty)
    }

    // MARK: - Hide parity

    @Test("a hidden group uses the device hidden flag and keeps its priority entry")
    func groupHideFlag() {
        let (engine, settings) = makeEngine()
        let group = OutputGroup(name: "G", members: [GroupMember(deviceUID: "a"), GroupMember(deviceUID: "b")])
        engine.saveOutputGroup(group)
        let order = settings.devicePriorityOrder
        #expect(!settings.isOutputGroupHidden(group.id))
        settings.toggleOutputGroupHidden(group.id)
        #expect(settings.isOutputGroupHidden(group.id))
        #expect(settings.isOutputDeviceHidden(group.priorityEntry))
        #expect(settings.devicePriorityOrder == order)
        settings.toggleOutputGroupHidden(group.id)
        #expect(!settings.isOutputGroupHidden(group.id))
    }

    @Test("normal popup: a hidden group stays while it is on, like a device")
    func hiddenGroupInUse() {
        let g1 = OutputGroup(name: "A", members: [])
        let g2 = OutputGroup(name: "B", members: [])
        let hidden: Set<UUID> = [g1.id, g2.id]
        let on = HiddenList.normalModeGroups([g1, g2], activeID: g1.id) { hidden.contains($0) }
        #expect(on.map(\.id) == [g1.id])
        #expect(HiddenList.normalModeGroups([g1, g2], activeID: nil) { hidden.contains($0) }.isEmpty)
    }

    @Test("hidden entries are sorted by name and a drag never moves them")
    func hiddenAtBottom() {
        let items = [
            HiddenItem(kind: .group, key: "group:x", name: "Studio"),
            HiddenItem(kind: .device, key: "d", name: "AirPods"),
        ]
        #expect(HiddenList.sorted(items).map(\.name) == ["AirPods", "Studio"])
        let full = ["a", "group:x", "b", "c"]
        let moved = HiddenList.moved(full: full, visible: ["a", "b", "c"], id: "c", visibleTarget: 0)
        #expect(moved.filter { $0 != "group:x" } == ["c", "a", "b"])
    }

    // MARK: - Unavailable groups

    @Test("an unavailable group is in none of the popup's lists")
    func unavailableAbsent() {
        let (engine, _) = makeEngine()
        let group = OutputGroup(name: "Desk", members: [GroupMember(deviceUID: "x"), GroupMember(deviceUID: "y")])
        engine.saveOutputGroup(group)
        #expect(!engine.isOutputGroupAvailable(group))
        #expect(engine.listedOutputGroups.isEmpty)
        #expect(!engine.prioritySortedOutputEntries.contains { $0.uid == group.priorityEntry })
    }
}

// FineTuneTests/AudioEngineOutputGroupTests.swift
// BetterTune: engine-level behaviour of output groups — fan-out of follow-default apps,
// turning the group off when the output moves, member loss/rejoin, auto-activation,
// master volume and lane settings.

import Testing
import Foundation
import AppKit
import AudioToolbox
@testable import FineTune

@MainActor
private final class GroupFixture {
    let engine: AudioEngine
    let settings: SettingsManager
    let monitor: MockAudioDeviceMonitor
    let volume: MockDeviceVolumeProviding
    let app: AudioApp
    var connected: Set<String>
    private(set) var taps: [pid_t: RecordingProcessTapController] = [:]

    static let speakers = AudioDevice(id: 10, uid: "spk", name: "Speakers", icon: nil, supportsAutoEQ: false)
    static let headphones = AudioDevice(id: 11, uid: "hp", name: "Headphone Jack", icon: nil, supportsAutoEQ: true)
    static let usb = AudioDevice(id: 12, uid: "usb", name: "USB DAC", icon: nil, supportsAutoEQ: true)

    init(connected: [AudioDevice] = [speakers, headphones]) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BetterTuneGroup-\(UUID().uuidString)")
        settings = SettingsManager(directory: dir)
        monitor = MockAudioDeviceMonitor()
        for device in connected { monitor.addOutputDevice(device) }
        self.connected = Set(connected.map(\.uid))
        volume = MockDeviceVolumeProviding(deviceMonitor: monitor)
        volume.tracksDefaultChanges = true
        volume.defaultDeviceUID = "spk"
        volume.defaultDeviceID = 10
        app = AudioApp(id: 4242, processObjectIDs: [], name: "Music", icon: NSImage(), bundleID: "com.apple.Music")
        let processes = StubProcessMonitor()
        processes.activeApps = [app]
        let permission = AudioRecordingPermission()
        permission.status = .authorized

        let box = TapRegistry()
        let connectedBox = ConnectedBox()
        connectedBox.set = self.connected
        engine = AudioEngine(
            permission: permission,
            settingsManager: settings,
            autoEQProfileManager: AutoEQProfileManager(),
            deviceProvider: monitor,
            processMonitor: processes,
            deviceVolumeMonitor: volume,
            tapFactory: { app, uids, _ in
                let tap = RecordingProcessTapController(app: app, deviceUIDs: uids)
                box.taps[app.id] = tap
                return tap
            },
            isAlive: { id in
                guard let uid = [10: "spk", 11: "hp", 12: "usb"][id] else { return false }
                return connectedBox.set.contains(uid)
            },
            startMonitorsAutomatically: false
        )
        self.registry = box
        self.connectedBox = connectedBox
    }

    private let registry: TapRegistry
    private let connectedBox: ConnectedBox

    var tap: RecordingProcessTapController? { registry.taps[app.id] }

    func unplug(_ device: AudioDevice) {
        connected.remove(device.uid)
        connectedBox.set = connected
        monitor.removeOutputDevice(uid: device.uid)
        monitor.onDeviceDisconnected?(device.uid, device.name)
    }

    func plug(_ device: AudioDevice) {
        connected.insert(device.uid)
        connectedBox.set = connected
        monitor.addOutputDevice(device)
        monitor.onDeviceConnected?(device.uid, device.name)
    }

    @discardableResult
    func makeGroup(_ members: [GroupMember], policy: MemberLossPolicy = .continueWithRemaining, autoActivate: Bool = true) -> OutputGroup {
        let group = OutputGroup(name: "Desk", members: members, onMemberLoss: policy, autoActivate: autoActivate)
        engine.saveOutputGroup(group)
        return group
    }

    /// Waits for async tap switches (routing runs in Tasks). Returns as soon as the condition
    /// holds; the generous cap only matters when the parallel suite starves the main actor.
    func settle(until condition: () -> Bool) async -> Bool {
        for _ in 0..<2000 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }
}

@MainActor private final class TapRegistry { var taps: [pid_t: RecordingProcessTapController] = [:] }
@MainActor private final class ConnectedBox { var set: Set<String> = [] }

@Suite("AudioEngine — output groups")
@MainActor
struct AudioEngineOutputGroupTests {

    @Test("activating a group fans follow-default apps out to every member, clock first")
    func activationFansOut() async {
        let fix = GroupFixture()
        fix.engine.applyPersistedSettings()
        #expect(fix.tap?.currentDeviceUIDs == ["spk"])

        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp", delayMs: 23)])
        #expect(fix.engine.activateOutputGroup(group.id))
        #expect(await fix.settle { fix.tap?.currentDeviceUIDs == ["spk", "hp"] })
        #expect(fix.engine.isOutputGroupEngaged)
    }

    @Test("selecting an engaged group keeps it on; selecting an off group turns it on")
    func selectingGroupOnlyActivates() async {
        let fix = GroupFixture()
        fix.engine.applyPersistedSettings()
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")], autoActivate: false)
        #expect(fix.engine.activeOutputGroup == nil)
        #expect(fix.engine.selectOutputGroup(group.id))
        #expect(fix.engine.activeOutputGroup?.id == group.id)
        #expect(fix.engine.selectOutputGroup(group.id))
        #expect(fix.engine.activeOutputGroup?.id == group.id)
        fix.engine.toggleOutputGroup(group.id)
        #expect(fix.engine.activeOutputGroup == nil)
    }

    @Test("new apps that appear while a group is engaged start on every member")
    func newAppsStartOnGroup() async {
        let fix = GroupFixture()
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")])
        #expect(fix.engine.activateOutputGroup(group.id))
        fix.engine.applyPersistedSettings()
        #expect(fix.tap?.currentDeviceUIDs == ["spk", "hp"])
    }

    @Test("choosing a single device turns the group off, even the clock device")
    func choosingDeviceTurnsGroupOff() async {
        let fix = GroupFixture()
        fix.engine.applyPersistedSettings()
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")])
        fix.engine.activateOutputGroup(group.id)
        #expect(await fix.settle { fix.tap?.currentDeviceUIDs == ["spk", "hp"] })

        fix.engine.setDefaultOutputDevice(GroupFixture.speakers.id)
        #expect(fix.engine.activeOutputGroup == nil)
        #expect(await fix.settle { fix.tap?.currentDeviceUIDs == ["spk"] })
    }

    @Test("an external default change away from the clock turns the group off")
    func externalDefaultChange() async {
        let fix = GroupFixture()
        fix.engine.applyPersistedSettings()
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")])
        fix.engine.activateOutputGroup(group.id)
        #expect(await fix.settle { fix.tap?.currentDeviceUIDs == ["spk", "hp"] })

        fix.volume.defaultDeviceUID = "hp"
        fix.volume.onDefaultDeviceChanged?("hp")
        #expect(fix.engine.activeOutputGroup == nil)
        #expect(await fix.settle { fix.tap?.currentDeviceUIDs == ["hp"] })
    }

    @Test("losing a member keeps the group on the remaining devices, rejoining restores it")
    func memberLossAndRejoin() async {
        let fix = GroupFixture(connected: [GroupFixture.speakers, GroupFixture.headphones, GroupFixture.usb])
        fix.engine.applyPersistedSettings()
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp", isRequired: false), GroupMember(deviceUID: "usb")])
        fix.engine.activateOutputGroup(group.id)
        #expect(await fix.settle { fix.tap?.currentDeviceUIDs == ["spk", "hp", "usb"] })

        fix.unplug(GroupFixture.headphones)
        #expect(fix.engine.activeOutputGroup?.id == group.id)
        #expect(await fix.settle { fix.tap?.currentDeviceUIDs == ["spk", "usb"] })

        fix.plug(GroupFixture.headphones)
        #expect(await fix.settle { fix.tap?.currentDeviceUIDs == ["spk", "hp", "usb"] })
    }

    @Test("losing a required member turns the group off even with the keep-playing policy")
    func requiredMemberLossAlwaysDeactivates() async {
        let fix = GroupFixture()
        fix.engine.applyPersistedSettings()
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")], policy: .continueWithRemaining)
        fix.engine.activateOutputGroup(group.id)
        #expect(await fix.settle { fix.tap?.currentDeviceUIDs == ["spk", "hp"] })

        fix.unplug(GroupFixture.headphones)
        #expect(fix.engine.activeOutputGroup == nil)
        #expect(await fix.settle { fix.tap?.currentDeviceUIDs == ["spk"] })

        // Plugging it back in turns the group on again (auto-activate).
        fix.plug(GroupFixture.headphones)
        #expect(fix.engine.activeOutputGroup?.id == group.id)
    }

    @Test("an optional member leaving with the turn-off policy turns the group off")
    func optionalMemberLossWithDeactivatePolicy() {
        let fix = GroupFixture(connected: [GroupFixture.speakers, GroupFixture.headphones, GroupFixture.usb])
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp"), GroupMember(deviceUID: "usb", isRequired: false)], policy: .deactivate)
        fix.engine.activateOutputGroup(group.id)
        fix.unplug(GroupFixture.usb)
        #expect(fix.engine.activeOutputGroup == nil)
    }

    @Test("losing a required member with the deactivate policy turns the group off")
    func memberLossDeactivates() async {
        let fix = GroupFixture()
        fix.engine.applyPersistedSettings()
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")], policy: .deactivate)
        fix.engine.activateOutputGroup(group.id)
        #expect(await fix.settle { fix.tap?.currentDeviceUIDs == ["spk", "hp"] })

        fix.unplug(GroupFixture.headphones)
        #expect(fix.engine.activeOutputGroup == nil)
        #expect(await fix.settle { fix.tap?.currentDeviceUIDs == ["spk"] })
    }

    @Test("losing the clock device moves the default to a remaining member")
    func clockLoss() async {
        let fix = GroupFixture(connected: [GroupFixture.speakers, GroupFixture.headphones, GroupFixture.usb])
        fix.engine.applyPersistedSettings()
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp"), GroupMember(deviceUID: "usb")])
        fix.engine.activateOutputGroup(group.id)
        #expect(await fix.settle { fix.tap?.currentDeviceUIDs == ["spk", "hp", "usb"] })

        var relaxed = group
        relaxed.members[0].isRequired = false
        fix.engine.saveOutputGroup(relaxed)
        fix.unplug(GroupFixture.speakers)
        #expect(fix.engine.activeOutputGroup?.id == group.id)
        #expect(fix.volume.defaultDeviceUID == "hp")
        #expect(await fix.settle { fix.tap?.currentDeviceUIDs == ["hp", "usb"] })
    }

    @Test("plugging in the last missing member auto-activates a complete group")
    func autoActivate() async {
        let fix = GroupFixture(connected: [GroupFixture.speakers])
        fix.engine.applyPersistedSettings()
        fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")])
        #expect(fix.engine.activeOutputGroup == nil)

        fix.plug(GroupFixture.headphones)
        #expect(fix.engine.activeOutputGroup != nil)
        #expect(await fix.settle { fix.tap?.currentDeviceUIDs == ["spk", "hp"] })
    }

    @Test("groups without auto-activate stay off when their devices appear")
    func noAutoActivate() {
        let fix = GroupFixture(connected: [GroupFixture.speakers])
        fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")], autoActivate: false)
        fix.plug(GroupFixture.headphones)
        #expect(fix.engine.activeOutputGroup == nil)
    }

    @Test("master volume scales follow-default taps only while the group is engaged")
    func masterVolume() async {
        let fix = GroupFixture()
        fix.engine.applyPersistedSettings()
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")])
        fix.engine.activateOutputGroup(group.id)
        #expect(await fix.settle { fix.tap?.currentDeviceUIDs == ["spk", "hp"] })

        fix.engine.setMasterVolume(0.5)
        #expect(abs((fix.tap?.volume ?? 0) - 0.5) < 1e-6)
        fix.engine.setMasterMuted(true)
        #expect(fix.tap?.volume == 0)
        fix.engine.setMasterMuted(false)

        fix.engine.deactivateOutputGroup()
        #expect(await fix.settle { abs((fix.tap?.volume ?? 0) - 1) < 1e-6 })
    }

    @Test("lane settings carry member delay, trim, mute and solo")
    func laneSettings() {
        let fix = GroupFixture()
        fix.engine.applyPersistedSettings()
        let group = fix.makeGroup([
            GroupMember(deviceUID: "spk", trimDB: -6.0206),
            GroupMember(deviceUID: "hp", delayMs: 23.06, channelMode: .mono, invertPolarity: true),
        ])
        fix.engine.activateOutputGroup(group.id)

        var map = fix.engine.laneSettingsMap(for: fix.app.id, deviceUIDs: ["spk", "hp"])
        #expect(abs((map["spk"]?.gain ?? 0) - 0.5) < 1e-3)
        #expect(map["hp"]?.delayMs == 23.06)
        #expect(map["hp"]?.channelMode == .mono)
        #expect(map["hp"]?.invertPolarity == true)

        fix.engine.setSoloedDevice("hp")
        map = fix.engine.laneSettingsMap(for: fix.app.id, deviceUIDs: ["spk", "hp"])
        #expect(map["spk"]?.gain == 0)
        #expect((map["hp"]?.gain ?? 0) > 0.99)

        fix.engine.setSoloedDevice(nil)
        var muted = group.members[1]
        muted.isMuted = true
        fix.engine.updateGroupMember(groupID: group.id, member: muted)
        map = fix.engine.laneSettingsMap(for: fix.app.id, deviceUIDs: ["spk", "hp"])
        #expect(map["hp"]?.gain == 0)
    }

    @Test("lane EQ is the member's group EQ while the group is active, the device EQ otherwise")
    func laneUsesMemberEQ() throws {
        let fix = GroupFixture()
        fix.engine.applyPersistedSettings()
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")])
        let deviceEQ = EQSettings(bandGains: [3, 0, 0, 0, 0, 0, 0, 0, 0, 0])
        let memberEQ = EQSettings(bandGains: [0, 0, 0, 0, 0, 0, 0, 0, 0, -4])
        fix.engine.setDeviceEQ(deviceEQ, for: "hp")
        fix.engine.setGroupMemberEQ(memberEQ, groupID: group.id, deviceUID: "hp")
        #expect(fix.engine.groupMemberEQ(groupID: group.id, deviceUID: "hp") == memberEQ)
        #expect(fix.engine.deviceEQ(for: "hp") == deviceEQ)

        // Group not active: the device's own EQ.
        var map = fix.engine.laneSettingsMap(for: fix.app.id, deviceUIDs: ["spk", "hp"])
        #expect(map["hp"]?.deviceEQ == deviceEQ)

        fix.engine.activateOutputGroup(group.id)
        map = fix.engine.laneSettingsMap(for: fix.app.id, deviceUIDs: ["spk", "hp"])
        #expect(map["hp"]?.deviceEQ == memberEQ)
        #expect(map["spk"]?.deviceEQ.isEnabled == false)
    }

    @Test("groups saved without member EQ decode with it disabled")
    func oldGroupDecodesWithoutEQ() throws {
        let json = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"Old","members":[{"deviceUID":"a","delayMs":5}]}"#
        let group = try JSONDecoder().decode(OutputGroup.self, from: Data(json.utf8))
        #expect(group.members[0].eq.isEnabled == false)
        #expect(group.members[0].delayMs == 5)
        let again = try JSONDecoder().decode(OutputGroup.self, from: JSONEncoder().encode(group))
        #expect(again == group)
    }

    @Test("balance points: the lane trim follows the group volume, edits auto-key")
    func balancePointsFollowGroupVolume() {
        let fix = GroupFixture()
        fix.volume.volumes[GroupFixture.speakers.id] = 0.2
        fix.engine.applyPersistedSettings()
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")])
        fix.engine.activateOutputGroup(group.id)
        let level = fix.engine.groupBalanceLevel
        #expect(level != nil)

        // Auto-key two checkpoints on the speakers: -6 dB at 20 %, 0 dB at 60 %.
        fix.engine.setMemberTrim(groupID: group.id, deviceUID: "spk", db: -6)
        fix.volume.volumes[GroupFixture.speakers.id] = 0.6
        fix.volume.onVolumeChanged?(GroupFixture.speakers.id, 0.6)
        fix.engine.setMemberTrim(groupID: group.id, deviceUID: "spk", db: 0)
        #expect(fix.settings.outputGroup(id: group.id)?.member(for: "spk")?.trimPoints.count == 2)

        // Halfway between the points the lane sits at -3 dB.
        fix.volume.volumes[GroupFixture.speakers.id] = 0.4
        fix.volume.onVolumeChanged?(GroupFixture.speakers.id, 0.4)
        let map = fix.engine.laneSettingsMap(for: fix.app.id, deviceUIDs: ["spk", "hp"])
        #expect(abs((map["spk"]?.gain ?? 0) - powf(10, -3 / 20)) < 1e-3)
        #expect(abs(fix.engine.effectiveMemberTrim(groupID: group.id, deviceUID: "spk") - -3) < 1e-3)
        #expect((map["hp"]?.gain ?? 0) > 0.99)

        // Reset keeps today's trim as the flat value.
        fix.engine.resetGroupBalance(groupID: group.id)
        #expect(fix.engine.balancePointCount(groupID: group.id) == 0)
        #expect(abs((fix.settings.outputGroup(id: group.id)?.member(for: "spk")?.trimDB ?? 0) - -3) < 1e-3)
    }

    @Test("a group volume write that reads back silently still refreshes the lanes")
    func groupVolumeRefreshesLanesOnHardwareWrites() async {
        let fix = GroupFixture()
        fix.volume.volumes[GroupFixture.speakers.id] = 0.2
        fix.engine.applyPersistedSettings()
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")])
        fix.engine.activateOutputGroup(group.id)
        #expect(await fix.settle { fix.tap?.currentDeviceUIDs == ["spk", "hp"] })
        fix.engine.setMemberTrim(groupID: group.id, deviceUID: "spk", db: -6)
        fix.volume.volumes[GroupFixture.speakers.id] = 0.6
        fix.volume.onVolumeChanged?(GroupFixture.speakers.id, 0.6)
        fix.engine.setMemberTrim(groupID: group.id, deviceUID: "spk", db: 0)

        fix.volume.silentWrites = true
        fix.engine.setGroupVolume(0.4)
        let gain = fix.tap?.laneSettingsUpdates.last?["spk"]?.gain ?? 0
        #expect(abs(gain - powf(10, -3 / 20)) < 1e-3)
        #expect(fix.tap?.currentDeviceVolume == 0.4)

    }

    @Test("an explicit group wins over device-set matching when groups share members")
    func explicitGroupBeatsSetMatching() {
        let fix = GroupFixture()
        fix.engine.applyPersistedSettings()
        let first = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")], autoActivate: false)
        let second = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp", delayMs: 20)], autoActivate: false)
        #expect(first.id != second.id)

        // Set matching picks the first group; the test tone names its own.
        #expect(fix.engine.laneSettingsMap(for: -1, deviceUIDs: ["spk", "hp"])["hp"]?.delayMs == 0)
        #expect(fix.engine.laneSettingsMap(for: -1, deviceUIDs: ["spk", "hp"], group: second)["hp"]?.delayMs == 20)
        // A device dropped from the layout (no stereo stream) does not make the group neutral.
        #expect(fix.engine.laneSettingsMap(for: -1, deviceUIDs: ["hp"], group: second)["hp"]?.delayMs == 20)
    }

    @Test("an ad-hoc multi-device app reuses a saved group's member settings")
    func adHocUsesSavedGroup() {
        let fix = GroupFixture()
        fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp", delayMs: 12)], autoActivate: false)
        let map = fix.engine.laneSettingsMap(for: 777, deviceUIDs: ["spk", "hp"])
        #expect(map["hp"]?.delayMs == 12)
    }

    @Test("a new group starts aligned by reported latency; Auto align redoes it")
    func newGroupAutoAligns() {
        let fix = GroupFixture()
        let reported: [AudioDeviceID: Double] = [GroupFixture.speakers.id: 23.1, GroupFixture.headphones.id: 3.8]
        fix.engine.reportedOutputLatencyMs = { reported[$0] }
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")])
        var saved = fix.settings.outputGroups.first { $0.id == group.id }
        #expect(saved?.member(for: "spk")?.delayMs == 0)
        #expect(abs((saved?.member(for: "hp")?.delayMs ?? 0) - 19.3) < 1e-9)

        // Edits keep the user's delays; Auto align sets them again.
        var edited = saved!
        edited.members[1].delayMs = 25
        fix.engine.saveOutputGroup(edited)
        #expect(fix.settings.outputGroups.first { $0.id == group.id }?.member(for: "hp")?.delayMs == 25)
        #expect(fix.engine.autoAlignOutputGroup(group.id))
        saved = fix.settings.outputGroups.first { $0.id == group.id }
        #expect(abs((saved?.member(for: "hp")?.delayMs ?? 0) - 19.3) < 1e-9)
    }

    @Test("alignment delays wait for the slowest member")
    func alignmentDelayMath() {
        let delays = OutputGroup.alignmentDelays(reportedLatencyMs: ["a": 23.14, "b": 3.8, "c": .nan, "d": 10])
        #expect(delays["a"] == 0)
        #expect(delays["b"] == 19.3)
        #expect(delays["d"] == 13.1)
        #expect(delays["c"] == nil)
    }

    @Test("turning a group on taps the clock even while macOS still reports the old default")
    func groupTapsClockBeforeDefaultListenerCatchesUp() async {
        let fix = GroupFixture()
        fix.volume.tracksDefaultChanges = false   // default listener lags: still "spk"
        fix.engine.applyPersistedSettings()
        let group = OutputGroup(name: "Desk", members: [GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")], clockDeviceUID: "hp")
        fix.engine.saveOutputGroup(group)
        fix.engine.activateOutputGroup(group.id)
        #expect(await fix.settle { fix.tap?.currentDeviceUIDs == ["hp", "spk"] })
        #expect(fix.tap?.tapSourceDeviceUID == "hp")
    }

    @Test("members share one volume: turning on aligns them, any member moves all")
    func groupMembersShareOneVolume() async {
        let fix = GroupFixture()
        fix.volume.volumes[GroupFixture.speakers.id] = 0.5
        fix.volume.volumes[GroupFixture.headphones.id] = 0.3
        fix.engine.applyPersistedSettings()
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")])
        fix.engine.activateOutputGroup(group.id)
        #expect(await fix.settle { fix.tap?.currentDeviceUIDs == ["spk", "hp"] })
        // Turning on aligns the members to the clock (speakers).
        #expect(fix.volume.volumes[GroupFixture.headphones.id] == 0.5)

        // The volume keys move the clock: every member follows to the same value.
        fix.volume.volumes[GroupFixture.speakers.id] = 0.6
        fix.volume.onVolumeChanged?(GroupFixture.speakers.id, 0.6)
        #expect(fix.volume.volumes[GroupFixture.headphones.id] == 0.6)

        // Moving another member moves the clock too.
        fix.volume.volumes[GroupFixture.headphones.id] = 0.2
        fix.volume.onVolumeChanged?(GroupFixture.headphones.id, 0.2)
        #expect(fix.volume.volumes[GroupFixture.speakers.id] == 0.2)

        // Mute from any member mutes every member.
        fix.volume.onMuteChanged?(GroupFixture.headphones.id, true)
        #expect(fix.volume.setMuteCalls.last?.deviceID == GroupFixture.speakers.id)
        #expect(fix.volume.setMuteCalls.last?.muted == true)
    }

    @Test("editing the active group's clock re-anchors the shared volume")
    func clockChangeReanchorsVolume() async {
        let fix = GroupFixture()
        fix.volume.volumes[GroupFixture.speakers.id] = 0.5
        fix.volume.volumes[GroupFixture.headphones.id] = 0.3
        fix.engine.applyPersistedSettings()
        var group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")])
        fix.engine.activateOutputGroup(group.id)
        #expect(await fix.settle { fix.tap?.currentDeviceUIDs == ["spk", "hp"] })

        fix.volume.volumes[GroupFixture.headphones.id] = 0.3
        group.clockDeviceUID = "hp"
        fix.engine.saveOutputGroup(group)
        // The new clock's volume wins immediately.
        #expect(fix.volume.volumes[GroupFixture.speakers.id] == 0.3)

        // Media keys move the new clock: the other member follows.
        fix.volume.volumes[GroupFixture.headphones.id] = 0.7
        fix.volume.onVolumeChanged?(GroupFixture.headphones.id, 0.7)
        #expect(fix.volume.volumes[GroupFixture.speakers.id] == 0.7)
    }

    @Test("adding a member to the active group aligns it to the clock's volume")
    func addedMemberAlignsToClock() async {
        let fix = GroupFixture(connected: [GroupFixture.speakers, GroupFixture.headphones, GroupFixture.usb])
        fix.volume.volumes[GroupFixture.speakers.id] = 0.5
        fix.volume.volumes[GroupFixture.usb.id] = 0.1
        fix.engine.applyPersistedSettings()
        var group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")])
        fix.engine.activateOutputGroup(group.id)
        #expect(await fix.settle { fix.tap?.currentDeviceUIDs == ["spk", "hp"] })

        group.members.append(GroupMember(deviceUID: "usb"))
        fix.engine.saveOutputGroup(group)
        #expect(fix.volume.volumes[GroupFixture.usb.id] == 0.5)
    }

    @Test("deleting the active group returns apps to the default device")
    func deleteActiveGroup() async {
        let fix = GroupFixture()
        fix.engine.applyPersistedSettings()
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")])
        fix.engine.activateOutputGroup(group.id)
        #expect(await fix.settle { fix.tap?.currentDeviceUIDs == ["spk", "hp"] })
        fix.engine.deleteOutputGroup(group.id)
        #expect(fix.engine.outputGroups.isEmpty)
        #expect(await fix.settle { fix.tap?.currentDeviceUIDs == ["spk"] })
    }

    // MARK: Groups in the priority order

    @Test("a new group enters the priority order at the top, deleting it removes the entry")
    func priorityEntryLifecycle() {
        let fix = GroupFixture()
        fix.engine.registerNewDevicesInPriority()
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")])
        #expect(fix.settings.devicePriorityOrder.first == group.priorityEntry)
        fix.engine.deleteOutputGroup(group.id)
        #expect(!fix.settings.devicePriorityOrder.contains(group.priorityEntry))
    }

    @Test("a virtual device never outranks real hardware in the seeded priority order")
    func virtualDevicesSeedLast() {
        let blackHole = AudioDevice(id: 13, uid: "bh", name: "BlackHole 2ch", icon: nil, supportsAutoEQ: false)
        // The monitor lists devices alphabetically, so the virtual driver comes first.
        let fix = GroupFixture(connected: [blackHole, GroupFixture.speakers, GroupFixture.usb])
        fix.engine.deviceTransportRank = { device in
            switch device.uid {
            case "spk": return AudioEngine.priorityRank(for: .builtIn)
            case "usb": return AudioEngine.priorityRank(for: .usb)
            case "hp": return AudioEngine.priorityRank(for: .builtIn)
            default: return AudioEngine.priorityRank(for: .virtual)
            }
        }
        fix.engine.registerNewDevicesInPriority()
        #expect(fix.settings.devicePriorityOrder == ["spk", "usb", "bh"])

        // A device that connects later also lands above the virtual one.
        fix.plug(GroupFixture.headphones)
        #expect(fix.settings.devicePriorityOrder.firstIndex(of: "hp")! < fix.settings.devicePriorityOrder.firstIndex(of: "bh")!)
    }

    @Test("seed order puts the default first, then transports, virtual last")
    func seedOrderHelper() {
        func dev(_ uid: String) -> AudioDevice { AudioDevice(id: 1, uid: uid, name: uid, icon: nil, supportsAutoEQ: false) }
        let ranks = ["bh": 9, "usb": 1, "hdmi": 3, "spk": 0, "bt": 2]
        let order = AudioEngine.seedPriorityOrder(
            devices: ["bh", "bt", "hdmi", "spk", "usb"].map(dev), defaultUID: "bt", rank: { ranks[$0.uid]! }
        )
        #expect(order.map(\.uid) == ["bt", "spk", "usb", "hdmi", "bh"])
        let virtualDefault = AudioEngine.seedPriorityOrder(
            devices: ["bh", "spk"].map(dev), defaultUID: "bh", rank: { ranks[$0.uid]! }
        )
        #expect(virtualDefault.map(\.uid) == ["spk", "bh"])
    }

    @Test("a group above a device auto-activates when its members connect")
    func groupAboveDeviceActivates() {
        let fix = GroupFixture(connected: [GroupFixture.speakers])
        fix.engine.applyPersistedSettings()
        fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")])
        #expect(fix.engine.activeOutputGroup == nil)
        fix.plug(GroupFixture.headphones)
        #expect(fix.engine.activeOutputGroup != nil)
    }

    @Test("a device above the group wins when the members connect")
    func deviceAboveGroupWins() {
        let fix = GroupFixture(connected: [GroupFixture.speakers])
        fix.engine.applyPersistedSettings()
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")])
        fix.settings.setDevicePriorityOrder(["spk", group.priorityEntry, "hp"])
        fix.plug(GroupFixture.headphones)
        #expect(fix.engine.activeOutputGroup == nil)
        #expect(fix.volume.defaultDeviceUID == "spk")
    }

    @Test("a group with auto-activate off is skipped; manual selection still works")
    func autoActivateOffSkipped() {
        let fix = GroupFixture(connected: [GroupFixture.speakers])
        fix.engine.applyPersistedSettings()
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")], autoActivate: false)
        fix.plug(GroupFixture.headphones)
        #expect(fix.engine.activeOutputGroup == nil)
        #expect(fix.engine.selectOutputGroup(group.id))
    }

    @Test("an unavailable group keeps its entry but is skipped by resolution and listing")
    func unavailableGroupSkipped() {
        let fix = GroupFixture(connected: [GroupFixture.speakers])
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp", deviceName: "Headphone Jack")])
        #expect(fix.settings.devicePriorityOrder.contains(group.priorityEntry))
        if case .device(let d)? = fix.engine.resolveOutputTarget() { #expect(d.uid == "spk") } else { Issue.record("expected a device") }
        #expect(fix.engine.listedOutputGroups.isEmpty)
        #expect(fix.engine.unavailableOutputGroups.map(\.id) == [group.id])
        #expect(fix.engine.groupUnavailableReason(group, locale: enLocale) == "Headphone Jack not connected")
        #expect(!fix.engine.prioritySortedOutputEntries.contains { $0.uid == group.priorityEntry })
        fix.plug(GroupFixture.headphones)
        #expect(fix.engine.prioritySortedOutputEntries.first?.uid == group.priorityEntry)
    }

    @Test("reordering groups and devices together persists")
    func reorderPersists() {
        let fix = GroupFixture()
        fix.engine.registerNewDevicesInPriority()
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")])
        let entries = fix.engine.prioritySortedOutputEntries.map(\.uid)
        #expect(entries.first == group.priorityEntry)
        let reordered = [entries[1], group.priorityEntry] + entries.dropFirst(2)
        fix.settings.mergeDevicePriorityOrder(oldPriority: fix.settings.devicePriorityOrder, connectedOrder: reordered)
        #expect(fix.engine.prioritySortedOutputEntries.map(\.uid) == reordered)
    }

    @Test("settings migration inserts groups without an entry at the top")
    func migrationInsertsGroups() {
        let a = OutputGroup(name: "A", members: [])
        let b = OutputGroup(name: "B", members: [])
        let stale = OutputGroup.priorityEntry(for: UUID())
        let merged = SettingsManager.reconcileGroupEntries(["spk", stale, "hp"], groups: [a, b])
        #expect(merged == [a.priorityEntry, b.priorityEntry, "spk", "hp"])
        #expect(SettingsManager.reconcileGroupEntries([b.priorityEntry, "spk", a.priorityEntry], groups: [a, b]) == [b.priorityEntry, "spk", a.priorityEntry])
    }

    @Test("normal list interleaves groups with devices by priority")
    func listRowsInterleave() {
        let group = OutputGroup(name: "Desk", members: [])
        let rows = OutputListRow.merge(
            devices: [GroupFixture.speakers, GroupFixture.headphones],
            groups: [group],
            priorityOrder: ["spk", group.priorityEntry, "hp"]
        )
        #expect(rows.map(\.id) == ["spk", group.priorityEntry, "hp"])
    }

    @Test("keyboard volume moves the group's hardware volume and leaves the software master alone")
    func keysMoveGroupNotMaster() async {
        let fix = GroupFixture()
        fix.engine.applyPersistedSettings()
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")])
        fix.engine.activateOutputGroup(group.id)
        #expect(await fix.settle { fix.tap?.currentDeviceUIDs == ["spk", "hp"] })
        fix.volume.volumes[10] = 0.5

        let before = fix.engine.groupVolume
        fix.engine.stepGroupVolume(direction: -1, delta: -0.0625)
        #expect(fix.engine.groupVolume < before)
        #expect(fix.engine.masterVolume == 1)
        #expect(!fix.engine.isMasterMuted)

        fix.engine.toggleGroupMute()
        #expect(fix.engine.isGroupMuted)
        #expect(!fix.engine.isMasterMuted)
    }

    @Test("an inactive group shows its members' real hardware volume, live")
    func inactiveGroupVolumeIsHardwareVolume() {
        let fix = GroupFixture()
        fix.engine.applyPersistedSettings()
        fix.volume.volumes[GroupFixture.speakers.id] = 0.25
        fix.volume.volumes[GroupFixture.headphones.id] = 0.25
        // Never turned on: the engine reads no stored value, only the devices.
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")], autoActivate: false)
        #expect(fix.engine.activeOutputGroup == nil)
        #expect(fix.engine.groupVolume(for: group) == 0.25)

        // A member moving while the group is idle shows up at once (clock = built-in speakers).
        fix.volume.volumes[GroupFixture.speakers.id] = 0.6
        #expect(fix.engine.groupVolume(for: group) == 0.6)

        // No clock reading: another connected member stands in; nothing at all falls back to 1.
        fix.volume.volumes[GroupFixture.speakers.id] = nil
        #expect(fix.engine.groupVolume(for: group) == 0.25)
        fix.volume.volumes[GroupFixture.headphones.id] = nil
        #expect(fix.engine.groupVolume(for: group) == 1)

        fix.volume.muteStates[GroupFixture.speakers.id] = true
        #expect(fix.engine.isGroupMuted(for: group))
    }

    @Test("choosing a base device writes clockDeviceUID, Auto clears it, and Auto reads as the resolved device")
    func baseDeviceChoiceWritesClock() {
        let fix = GroupFixture()
        fix.engine.applyPersistedSettings()
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")], autoActivate: false)
        let locale = Locale(identifier: "en")
        func stored() -> String? { fix.engine.outputGroups.first { $0.id == group.id }?.clockDeviceUID }

        #expect(stored() == nil)
        fix.engine.setGroupClock("hp", groupID: group.id)
        #expect(stored() == "hp")
        let chosen = fix.engine.outputGroups.first { $0.id == group.id }!
        #expect(GroupBaseDeviceChoice.selectedID(for: chosen) == "hp")
        #expect(fix.engine.resolvedClockUID(for: chosen) == "hp")

        fix.engine.setGroupClock(nil, groupID: group.id)
        #expect(stored() == nil)
        let auto = fix.engine.outputGroups.first { $0.id == group.id }!
        #expect(GroupBaseDeviceChoice.selectedID(for: auto) == GroupBaseDeviceChoice.autoID)
        let options = fix.engine.groupBaseDeviceOptions(for: auto, locale: locale)
        let resolved = fix.engine.resolvedClockUID(for: auto)
        #expect(options.map(\.id) == [GroupBaseDeviceChoice.autoID, "spk", "hp"])
        #expect(options[0].title == "Auto (\(fix.engine.memberName(for: resolved!, locale: locale)))")
    }

    @Test("the Auto label names the device the ordering rule picks")
    func autoLabelFollowsOrdering() {
        let builtIns: Set<String> = ["spk"], bluetooth: Set<String> = ["bt"]
        func resolve(_ group: OutputGroup, connected: Set<String>) -> String? {
            group.resolvedClockUID(isConnected: connected.contains, isBuiltIn: builtIns.contains, isBluetooth: bluetooth.contains)
        }
        let g = OutputGroup(name: "G", members: [GroupMember(deviceUID: "bt"), GroupMember(deviceUID: "usb"), GroupMember(deviceUID: "spk")])
        let names = ["bt": "AirPods", "usb": "USB DAC", "spk": "Speakers"]
        func title(_ connected: Set<String>) -> String {
            GroupBaseDeviceChoice.autoTitle(resolvedName: resolve(g, connected: connected).map { names[$0]! }, locale: Locale(identifier: "en"))
        }
        #expect(title(["bt", "usb", "spk"]) == "Auto (Speakers)")
        #expect(title(["bt", "usb"]) == "Auto (USB DAC)")
        #expect(title(["bt"]) == "Auto (AirPods)")
        #expect(title([]) == "Auto")
        var explicit = g
        explicit.clockDeviceUID = "bt"
        #expect(resolve(explicit, connected: ["bt", "spk"]) == "bt")
    }

    @Test("changing the base device of the running group re-clocks it live")
    func baseDeviceChangeReclocksRunningGroup() async {
        let fix = GroupFixture()
        fix.engine.applyPersistedSettings()
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")])
        #expect(fix.engine.activateOutputGroup(group.id))
        #expect(await fix.settle { fix.tap?.currentDeviceUIDs == ["spk", "hp"] })

        fix.engine.setGroupClock("hp", groupID: group.id)
        #expect(fix.engine.activeOutputGroup?.id == group.id)
        #expect(await fix.settle { fix.tap?.currentDeviceUIDs == ["hp", "spk"] })
        #expect(fix.volume.defaultDeviceUID == "hp")
    }
}

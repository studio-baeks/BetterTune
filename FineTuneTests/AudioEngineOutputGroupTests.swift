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

    @Test("macOS volume keys on the clock device move every member by the same amount")
    func volumeKeysMoveWholeGroup() async {
        let fix = GroupFixture()
        fix.volume.volumes[GroupFixture.speakers.id] = 0.5
        fix.volume.volumes[GroupFixture.headphones.id] = 0.3
        fix.engine.applyPersistedSettings()
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")])
        fix.engine.activateOutputGroup(group.id)
        #expect(await fix.settle { fix.tap?.currentDeviceUIDs == ["spk", "hp"] })

        fix.volume.volumes[GroupFixture.speakers.id] = 0.6
        fix.volume.onVolumeChanged?(GroupFixture.speakers.id, 0.6)
        let call = fix.volume.setVolumeCalls.last
        #expect(call?.deviceID == GroupFixture.headphones.id)
        #expect(abs((call?.volume ?? 0) - 0.4) < 1e-5)

        // A member's own change is not mirrored back.
        let before = fix.volume.setVolumeCalls.count
        fix.volume.onVolumeChanged?(GroupFixture.headphones.id, 0.2)
        #expect(fix.volume.setVolumeCalls.count == before)

        fix.volume.onMuteChanged?(GroupFixture.speakers.id, true)
        #expect(fix.volume.setMuteCalls.last?.deviceID == GroupFixture.headphones.id)
        #expect(fix.volume.setMuteCalls.last?.muted == true)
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
}

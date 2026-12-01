// FineTuneTests/URLHandlerTests.swift
// URL parsing and dispatch for every bettertune:// action.

import Testing
import Foundation
import AppKit
@testable import FineTune

// MARK: - Boost-tier mapping

@Suite("URLVolumeMapping")
struct URLVolumeMappingTests {

    @Test("0...100 is plain gain with no boost")
    func plainGain() throws {
        for percent in [0, 1, 50, 99, 100] {
            let r = try #require(URLVolumeMapping.resolve(percent: percent))
            #expect(r.boost == .x1)
            #expect(abs(r.gain - Float(percent) / 100) < 1e-6)
        }
    }

    @Test("101...200 picks 2x")
    func tier2() throws {
        for percent in [101, 150, 200] {
            let r = try #require(URLVolumeMapping.resolve(percent: percent))
            #expect(r.boost == .x2)
            #expect(abs(r.gain * 2 - Float(percent) / 100) < 1e-5)
        }
    }

    @Test("201...300 picks 3x and 301...400 picks 4x")
    func tier3and4() throws {
        let r250 = try #require(URLVolumeMapping.resolve(percent: 250))
        #expect(r250.boost == .x3)
        #expect(abs(r250.gain * 3 - 2.5) < 1e-5)
        let r300 = try #require(URLVolumeMapping.resolve(percent: 300))
        #expect(r300.boost == .x3)
        #expect(abs(r300.gain - 1) < 1e-6)
        let r301 = try #require(URLVolumeMapping.resolve(percent: 301))
        #expect(r301.boost == .x4)
        let r400 = try #require(URLVolumeMapping.resolve(percent: 400))
        #expect(r400.boost == .x4)
        #expect(abs(r400.gain - 1) < 1e-6)
    }

    @Test("Out-of-range values are rejected")
    func outOfRange() {
        #expect(URLVolumeMapping.resolve(percent: -1) == nil)
        #expect(URLVolumeMapping.resolve(percent: 401) == nil)
        #expect(URLVolumeMapping.resolve(percent: Int.max) == nil)
    }

    @Test("Effective gain times boost always equals the requested percentage")
    func exactEverywhere() throws {
        for percent in 0...400 {
            let r = try #require(URLVolumeMapping.resolve(percent: percent))
            #expect(r.gain >= 0 && r.gain <= 1)
            #expect(abs(r.gain * r.boost.rawValue - Float(percent) / 100) < 1e-4)
        }
    }
}

// MARK: - Dispatch

@MainActor
final class MockURLEngine: URLHandlerEngine {
    var apps: [AudioApp] = []
    var settingsManager: SettingsManager
    var volumes: [String: Float] = [:]
    var boosts: [String: BoostLevel] = [:]
    var mutes: [String: Bool] = [:]
    var devices: [String: String?] = [:]
    var inactiveVolumes: [String: Float] = [:]
    var inactiveBoosts: [String: BoostLevel] = [:]
    var inactiveMutes: [String: Bool] = [:]

    var outputGroups: [OutputGroup] = []
    var activeOutputGroup: OutputGroup?
    var unavailableGroups: Set<UUID> = []
    var activations: [UUID] = []
    var deactivations = 0
    var toggles: [UUID] = []
    var memberUpdates: [(UUID, GroupMember)] = []
    var masterVolume: Float?
    var systemDevices: Set<String> = ["dev-a", "dev-b"]
    var systemOutputCalls: [String] = []
    var priorityDefaultCalls = 0

    init() {
        settingsManager = SettingsManager(
            directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        )
    }

    func setVolume(for app: AudioApp, to volume: Float) { volumes[app.persistenceIdentifier] = volume }
    func getVolume(for app: AudioApp) -> Float { volumes[app.persistenceIdentifier] ?? 1 }
    func setMute(for app: AudioApp, to muted: Bool) { mutes[app.persistenceIdentifier] = muted }
    func getMute(for app: AudioApp) -> Bool { mutes[app.persistenceIdentifier] ?? false }
    func setDevice(for app: AudioApp, deviceUID: String?) { devices[app.persistenceIdentifier] = deviceUID }
    func setVolumeForInactive(identifier: String, to volume: Float) { inactiveVolumes[identifier] = volume }
    func setMuteForInactive(identifier: String, to muted: Bool) { inactiveMutes[identifier] = muted }
    func getMuteForInactive(identifier: String) -> Bool { inactiveMutes[identifier] ?? false }
    func setBoost(for app: AudioApp, to boost: BoostLevel) { boosts[app.persistenceIdentifier] = boost }
    func setBoostForInactive(identifier: String, to boost: BoostLevel) { inactiveBoosts[identifier] = boost }

    func isOutputGroupAvailable(_ group: OutputGroup) -> Bool { !unavailableGroups.contains(group.id) }
    func activateOutputGroup(_ id: UUID) -> Bool {
        activations.append(id)
        activeOutputGroup = outputGroups.first { $0.id == id }
        return true
    }
    func deactivateOutputGroup() { deactivations += 1; activeOutputGroup = nil }
    func toggleOutputGroup(_ id: UUID) { toggles.append(id) }
    func updateGroupMember(groupID: UUID, member: GroupMember) { memberUpdates.append((groupID, member)) }
    func setMasterVolume(_ volume: Float) { masterVolume = volume }
    func setSystemOutput(deviceUID: String) -> Bool {
        systemOutputCalls.append(deviceUID)
        return systemDevices.contains(deviceUID)
    }
    func setSystemOutputToPriorityDefault() -> Bool { priorityDefaultCalls += 1; return true }
    func isOutputDeviceConnected(uid: String) -> Bool { systemDevices.contains(uid) }
}

@Suite("URLHandler")
@MainActor
struct URLHandlerTests {

    private func app(_ bundleID: String, id: pid_t = 1) -> AudioApp {
        AudioApp(id: id, processObjectIDs: [], name: bundleID, icon: NSImage(), bundleID: bundleID)
    }

    private func make(apps: [AudioApp] = [], groups: [OutputGroup] = []) -> (URLHandler, MockURLEngine) {
        let engine = MockURLEngine()
        engine.apps = apps
        engine.outputGroups = groups
        return (URLHandler(audioEngine: engine), engine)
    }

    private func group(_ name: String, members: [String] = ["dev-a", "dev-b"]) -> OutputGroup {
        OutputGroup(name: name, members: members.map { GroupMember(deviceUID: $0) })
    }

    private func open(_ handler: URLHandler, _ string: String) {
        handler.handleURL(URL(string: string)!)
    }

    // MARK: Scheme

    @Test("Only the bettertune scheme is handled (case-insensitive)")
    func scheme() {
        let (h, e) = make()
        open(h, "finetune://set-master-volume?volume=50")
        #expect(e.masterVolume == nil)
        open(h, "https://set-master-volume?volume=50")
        #expect(e.masterVolume == nil)
        open(h, "BetterTune://set-master-volume?volume=50")
        #expect(e.masterVolume == 0.5)
    }

    @Test("Unknown action does nothing")
    func unknownAction() {
        let (h, e) = make()
        open(h, "bettertune://explode?volume=50")
        #expect(e.masterVolume == nil && e.volumes.isEmpty)
    }

    // MARK: set-volumes

    @Test("set-volumes 0...100 sets gain and clears boost")
    func setVolumesPlain() {
        let (h, e) = make(apps: [app("com.a")])
        open(h, "bettertune://set-volumes?app=com.a&volume=50")
        #expect(e.volumes["com.a"] == 0.5)
        #expect(e.boosts["com.a"] == .x1)
    }

    @Test("set-volumes above 100 picks the smallest boost tier")
    func setVolumesBoost() {
        let (h, e) = make(apps: [app("com.a")])
        open(h, "bettertune://set-volumes?app=com.a&volume=150")
        #expect(e.boosts["com.a"] == .x2)
        #expect(abs((e.volumes["com.a"] ?? 0) - 0.75) < 1e-6)
        open(h, "bettertune://set-volumes?app=com.a&volume=400")
        #expect(e.boosts["com.a"] == .x4)
        #expect(e.volumes["com.a"] == 1)
    }

    @Test("set-volumes rejects values above 400, negatives and junk")
    func setVolumesInvalid() {
        let (h, e) = make(apps: [app("com.a")])
        open(h, "bettertune://set-volumes?app=com.a&volume=401")
        open(h, "bettertune://set-volumes?app=com.a&volume=-5")
        open(h, "bettertune://set-volumes?app=com.a&volume=loud")
        open(h, "bettertune://set-volumes?app=com.a&volume=12.5")
        #expect(e.volumes.isEmpty && e.boosts.isEmpty)
    }

    @Test("set-volumes handles several pairs and skips only the invalid one")
    func setVolumesPairs() {
        let (h, e) = make(apps: [app("com.a")])
        open(h, "bettertune://set-volumes?app=com.a&volume=80&app=com.b&volume=999&app=com.c&volume=250")
        #expect(e.volumes["com.a"] == 0.8)
        #expect(e.inactiveVolumes["com.b"] == nil)
        #expect(e.inactiveBoosts["com.c"] == .x3)
        #expect(abs((e.inactiveVolumes["com.c"] ?? 0) - 250.0 / 300.0) < 1e-5)
    }

    @Test("set-volumes for an inactive app stores boost and volume")
    func setVolumesInactive() {
        let (h, e) = make()
        open(h, "bettertune://set-volumes?app=com.z&volume=100")
        #expect(e.inactiveVolumes["com.z"] == 1)
        #expect(e.inactiveBoosts["com.z"] == .x1)
    }

    @Test("set-volumes without app or with no pairs does nothing")
    func setVolumesMalformed() {
        let (h, e) = make(apps: [app("com.a")])
        open(h, "bettertune://set-volumes?volume=50")
        open(h, "bettertune://set-volumes?app=com.a")
        open(h, "bettertune://set-volumes")
        #expect(e.volumes.isEmpty && e.inactiveVolumes.isEmpty)
    }

    // MARK: Existing actions (unchanged behavior)

    @Test("step-volume, set-mute, toggle-mute, set-device and reset still work")
    func existingActions() {
        let (h, e) = make(apps: [app("com.a")])
        e.volumes["com.a"] = 0.25
        open(h, "bettertune://step-volume?app=com.a&direction=up")
        // gain 0.25 sits at slider 0.5; one step is +0.05 → 0.55² = 0.3025
        #expect(abs((e.volumes["com.a"] ?? 0) - 0.3025) < 1e-4)

        open(h, "bettertune://set-mute?app=com.a&muted=yes")
        #expect(e.mutes["com.a"] == true)
        open(h, "bettertune://toggle-mute?app=com.a")
        #expect(e.mutes["com.a"] == false)
        open(h, "bettertune://set-device?app=com.a&device=dev-a")
        #expect(e.devices["com.a"] == "dev-a")
        open(h, "bettertune://reset")
        #expect(e.volumes["com.a"] == 1)
        #expect(e.mutes["com.a"] == false)
    }

    @Test("set-device ignores an empty or unknown device UID")
    func setDeviceRejectsUnknown() {
        let (h, e) = make(apps: [app("com.a")])
        open(h, "bettertune://set-device?app=com.a&device=ghost")
        open(h, "bettertune://set-device?app=com.a&device=")
        #expect(e.devices["com.a"] == nil)
    }

    @Test("reset drops boost for active, inactive and all-apps resets")
    func resetClearsBoost() {
        let (h, e) = make(apps: [app("com.a")])
        open(h, "bettertune://set-volumes?app=com.a&volume=400")
        #expect(e.boosts["com.a"] == .x4)
        open(h, "bettertune://reset?app=com.a")
        #expect(e.boosts["com.a"] == .x1)

        open(h, "bettertune://set-volumes?app=com.a&volume=400")
        open(h, "bettertune://reset")
        #expect(e.boosts["com.a"] == .x1)

        open(h, "bettertune://set-volumes?app=com.z&volume=400")
        #expect(e.inactiveBoosts["com.z"] == .x4)
        open(h, "bettertune://reset?app=com.z")
        #expect(e.inactiveBoosts["com.z"] == .x1)
    }

    // MARK: set-output

    @Test("set-output by group name activates the group")
    func setOutputGroupByName() {
        let g = group("Desk")
        let (h, e) = make(groups: [g])
        open(h, "bettertune://set-output?group=desk")
        #expect(e.activations == [g.id])
    }

    @Test("set-output by group id and by percent-encoded name")
    func setOutputGroupByIDAndEncodedName() {
        let g = group("Desk + Speakers")
        let (h, e) = make(groups: [g])
        open(h, "bettertune://set-output?group=\(g.id.uuidString)")
        #expect(e.activations == [g.id])

        e.activeOutputGroup = nil
        e.activations = []
        open(h, "bettertune://set-output?group=Desk%20%2B%20Speakers")
        #expect(e.activations == [g.id])
    }

    @Test("set-output reads + as a space when no group has that literal name")
    func setOutputPlusAsSpace() {
        let g = group("Living Room")
        let (h, e) = make(groups: [g])
        open(h, "bettertune://set-output?group=Living+Room")
        #expect(e.activations == [g.id])
    }

    @Test("set-output with an ambiguous name does nothing")
    func setOutputAmbiguous() {
        let (h, e) = make(groups: [group("Desk"), group("desk")])
        open(h, "bettertune://set-output?group=Desk")
        #expect(e.activations.isEmpty)
    }

    @Test("set-output with an unknown or unavailable group does nothing")
    func setOutputUnknownOrUnavailable() {
        let g = group("Desk")
        let (h, e) = make(groups: [g])
        open(h, "bettertune://set-output?group=Nope")
        e.unavailableGroups = [g.id]
        open(h, "bettertune://set-output?group=Desk")
        #expect(e.activations.isEmpty)
    }

    @Test("set-output for the group that is already on is a no-op")
    func setOutputAlreadyActive() {
        let g = group("Desk")
        let (h, e) = make(groups: [g])
        e.activeOutputGroup = g
        open(h, "bettertune://set-output?group=Desk")
        #expect(e.activations.isEmpty)
    }

    @Test("set-output device switches to a single device")
    func setOutputDevice() {
        let (h, e) = make()
        open(h, "bettertune://set-output?device=dev-a")
        open(h, "bettertune://set-output?device=missing")
        #expect(e.systemOutputCalls == ["dev-a", "missing"])
    }

    @Test("set-output default (bare or true) uses the priority device; false does not")
    func setOutputDefault() {
        let (h, e) = make()
        open(h, "bettertune://set-output?default")
        open(h, "bettertune://set-output?default=true")
        #expect(e.priorityDefaultCalls == 2)
        open(h, "bettertune://set-output?default=false")
        #expect(e.priorityDefaultCalls == 2)
    }

    @Test("set-output needs exactly one target")
    func setOutputExactlyOne() {
        let g = group("Desk")
        let (h, e) = make(groups: [g])
        open(h, "bettertune://set-output")
        open(h, "bettertune://set-output?group=Desk&device=dev-a")
        open(h, "bettertune://set-output?device=dev-a&default")
        #expect(e.activations.isEmpty && e.systemOutputCalls.isEmpty && e.priorityDefaultCalls == 0)
    }

    // MARK: set-delay

    @Test("set-delay updates the member of the named group")
    func setDelay() {
        let g = group("Desk")
        let (h, e) = make(groups: [g])
        open(h, "bettertune://set-delay?group=Desk&device=dev-b&ms=12.5")
        #expect(e.memberUpdates.count == 1)
        #expect(e.memberUpdates[0].0 == g.id)
        #expect(e.memberUpdates[0].1.deviceUID == "dev-b")
        #expect(e.memberUpdates[0].1.delayMs == 12.5)
    }

    @Test("set-delay without group uses the active group, and fails with none")
    func setDelayActiveGroup() {
        let g = group("Desk")
        let (h, e) = make(groups: [g])
        open(h, "bettertune://set-delay?device=dev-a&ms=5")
        #expect(e.memberUpdates.isEmpty)
        e.activeOutputGroup = g
        open(h, "bettertune://set-delay?device=dev-a&ms=5")
        #expect(e.memberUpdates.count == 1)
    }

    @Test("set-delay accepts the 0 and 1000 boundaries")
    func setDelayBounds() {
        let g = group("Desk")
        let (h, e) = make(groups: [g])
        open(h, "bettertune://set-delay?group=Desk&device=dev-a&ms=0")
        open(h, "bettertune://set-delay?group=Desk&device=dev-a&ms=1000")
        #expect(e.memberUpdates.map(\.1.delayMs) == [0, 1000])
    }

    @Test("set-delay rejects out-of-range, non-finite and junk ms")
    func setDelayInvalid() {
        let g = group("Desk")
        let (h, e) = make(groups: [g])
        for ms in ["-1", "1000.5", "1001", "nan", "inf", "-inf", "abc", ""] {
            open(h, "bettertune://set-delay?group=Desk&device=dev-a&ms=\(ms)")
        }
        open(h, "bettertune://set-delay?group=Desk&device=dev-a")
        #expect(e.memberUpdates.isEmpty)
    }

    @Test("set-delay rejects a device that is not a member and a missing device")
    func setDelayNonMember() {
        let g = group("Desk")
        let (h, e) = make(groups: [g])
        open(h, "bettertune://set-delay?group=Desk&device=other&ms=5")
        open(h, "bettertune://set-delay?group=Desk&ms=5")
        #expect(e.memberUpdates.isEmpty)
    }

    @Test("set-delay keeps the member's other settings")
    func setDelayKeepsOtherSettings() {
        var g = group("Desk")
        g.members[0].trimDB = -3
        g.members[0].invertPolarity = true
        let (h, e) = make(groups: [g])
        open(h, "bettertune://set-delay?group=Desk&device=dev-a&ms=40")
        #expect(e.memberUpdates[0].1.trimDB == -3)
        #expect(e.memberUpdates[0].1.invertPolarity)
    }

    // MARK: set-master-volume

    @Test("set-master-volume maps 0...100 to gain 0...1")
    func setMasterVolume() {
        let (h, e) = make()
        open(h, "bettertune://set-master-volume?volume=0")
        #expect(e.masterVolume == 0)
        open(h, "bettertune://set-master-volume?volume=100")
        #expect(e.masterVolume == 1)
        open(h, "bettertune://set-master-volume?volume=25")
        #expect(e.masterVolume == 0.25)
    }

    @Test("set-master-volume rejects out-of-range and junk")
    func setMasterVolumeInvalid() {
        let (h, e) = make()
        for v in ["101", "-1", "abc", "50.5", ""] {
            open(h, "bettertune://set-master-volume?volume=\(v)")
        }
        open(h, "bettertune://set-master-volume")
        #expect(e.masterVolume == nil)
    }

    // MARK: toggle-group

    @Test("toggle-group toggles an available group by name or id")
    func toggleGroup() {
        let g = group("Desk")
        let (h, e) = make(groups: [g])
        open(h, "bettertune://toggle-group?group=Desk")
        open(h, "bettertune://toggle-group?group=\(g.id.uuidString)")
        #expect(e.toggles == [g.id, g.id])
    }

    @Test("toggle-group refuses to turn on an unavailable group but can turn an active one off")
    func toggleGroupUnavailable() {
        let g = group("Desk")
        let (h, e) = make(groups: [g])
        e.unavailableGroups = [g.id]
        open(h, "bettertune://toggle-group?group=Desk")
        #expect(e.toggles.isEmpty)
        e.activeOutputGroup = g
        open(h, "bettertune://toggle-group?group=Desk")
        #expect(e.toggles == [g.id])
    }

    @Test("toggle-group with a missing or unknown group does nothing")
    func toggleGroupInvalid() {
        let (h, e) = make(groups: [group("Desk")])
        open(h, "bettertune://toggle-group")
        open(h, "bettertune://toggle-group?group=Nope")
        #expect(e.toggles.isEmpty)
    }
}

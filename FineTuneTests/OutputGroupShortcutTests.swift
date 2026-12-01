// FineTuneTests/OutputGroupShortcutTests.swift
// BetterTune: "Toggle Output Group" and "Next Output Group" shortcuts.

import Testing
import Foundation
@testable import FineTune

@Suite("OutputGroupShortcutPlanner")
struct OutputGroupShortcutPlannerTests {
    let a = UUID(), b = UUID(), c = UUID()

    @Test("Toggle turns the active group off")
    func toggleOff() {
        #expect(OutputGroupShortcutPlanner.toggle(available: [a, b], active: a, lastUsed: b) == .deactivate)
    }

    @Test("Toggle turns on the last used group when it is available")
    func toggleOnLastUsed() {
        #expect(OutputGroupShortcutPlanner.toggle(available: [a, b], active: nil, lastUsed: b) == .activate(b))
    }

    @Test("Toggle falls back to the first available group")
    func toggleFallsBack() {
        #expect(OutputGroupShortcutPlanner.toggle(available: [a, b], active: nil, lastUsed: c) == .activate(a))
        #expect(OutputGroupShortcutPlanner.toggle(available: [a, b], active: nil, lastUsed: nil) == .activate(a))
    }

    @Test("Toggle does nothing when no group is available")
    func toggleNone() {
        #expect(OutputGroupShortcutPlanner.toggle(available: [], active: nil, lastUsed: a) == .none)
    }

    @Test("Next cycles groups then a single device then the first group")
    func nextCycle() {
        #expect(OutputGroupShortcutPlanner.next(available: [a, b], active: nil) == .activate(a))
        #expect(OutputGroupShortcutPlanner.next(available: [a, b], active: a) == .activate(b))
        #expect(OutputGroupShortcutPlanner.next(available: [a, b], active: b) == .deactivate)
    }

    @Test("Next with one group alternates between it and the device")
    func nextSingleGroup() {
        #expect(OutputGroupShortcutPlanner.next(available: [a], active: nil) == .activate(a))
        #expect(OutputGroupShortcutPlanner.next(available: [a], active: a) == .deactivate)
    }

    @Test("Next restarts when the active group is no longer available")
    func nextActiveUnavailable() {
        #expect(OutputGroupShortcutPlanner.next(available: [a, b], active: c) == .activate(a))
    }

    @Test("Next with no available groups only turns an active group off")
    func nextNoneAvailable() {
        #expect(OutputGroupShortcutPlanner.next(available: [], active: nil) == .none)
        #expect(OutputGroupShortcutPlanner.next(available: [], active: c) == .deactivate)
    }
}

@Suite("ShortcutsRegistry — output group dispatch")
@MainActor
struct OutputGroupShortcutDispatchTests {

    @MainActor
    final class FakeGroups: OutputGroupControlling, AudioEngineDispatching {
        var outputGroups: [OutputGroup]
        var activeOutputGroup: OutputGroup?
        var unavailable: Set<UUID> = []
        var activated: [UUID] = []
        var deactivations = 0
        var lastActiveOutputGroupID: UUID?

        init(groups: [OutputGroup]) { outputGroups = groups }

        func isOutputGroupAvailable(_ group: OutputGroup) -> Bool { !unavailable.contains(group.id) }
        func activateOutputGroup(_ id: UUID) -> Bool {
            guard let group = outputGroups.first(where: { $0.id == id }), !unavailable.contains(id) else { return false }
            activeOutputGroup = group
            activated.append(id)
            return true
        }
        func deactivateOutputGroup() { activeOutputGroup = nil; deactivations += 1 }

        // AudioEngineDispatching (unused)
        var apps: [AudioApp] { [] }
        func setVolume(for app: AudioApp, to volume: Float) {}
        func setMute(for app: AudioApp, to muted: Bool) {}
        func toggleMute(for app: AudioApp) {}
        func currentVolume(for app: AudioApp) -> Float { 1 }
        func isMuted(for app: AudioApp) -> Bool { false }
        func isAudibleNow(bundleID: String) -> Bool { false }
    }

    private func makeGroup(_ name: String) -> OutputGroup {
        OutputGroup(name: name, members: [GroupMember(deviceUID: "\(name)-1"), GroupMember(deviceUID: "\(name)-2")])
    }

    private func makeRegistry(_ fake: FakeGroups) -> ShortcutsRegistry {
        let suite = "OutputGroupShortcutTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        return ShortcutsRegistry(
            settings: SettingsManager(directory: dir),
            popupController: RecordingPopupController(),
            resolver: StubTargetResolver(target: nil),
            audioEngine: fake,
            hud: RecordingHUDController(),
            defaults: defaults
        )
    }

    @Test("Toggle turns on the first available group, then off, then back on the same group")
    func toggleRemembersGroup() {
        let g1 = makeGroup("One"), g2 = makeGroup("Two")
        let fake = FakeGroups(groups: [g1, g2])
        let registry = makeRegistry(fake)

        registry.dispatch(.toggleOutputGroup)
        #expect(fake.activeOutputGroup?.id == g1.id)

        // User switches to the second group elsewhere, then toggles the shortcut off and on.
        fake.activeOutputGroup = g2
        registry.dispatch(.toggleOutputGroup)
        #expect(fake.activeOutputGroup == nil)
        registry.dispatch(.toggleOutputGroup)
        #expect(fake.activeOutputGroup?.id == g2.id)
    }

    @Test("Toggle re-enables the group last used from the UI, even if it was never seen active")
    func toggleFollowsEngineLastActive() {
        let g1 = makeGroup("One"), g2 = makeGroup("Two")
        let fake = FakeGroups(groups: [g1, g2])
        let registry = makeRegistry(fake)

        registry.dispatch(.toggleOutputGroup)
        #expect(fake.activeOutputGroup?.id == g1.id)
        fake.activeOutputGroup = nil
        // Popup turns the second group on and off between shortcut presses.
        fake.lastActiveOutputGroupID = g2.id
        registry.dispatch(.toggleOutputGroup)
        #expect(fake.activeOutputGroup?.id == g2.id)
    }

    @Test("Toggle skips unavailable groups")
    func toggleSkipsUnavailable() {
        let g1 = makeGroup("One"), g2 = makeGroup("Two")
        let fake = FakeGroups(groups: [g1, g2])
        fake.unavailable = [g1.id]
        let registry = makeRegistry(fake)

        registry.dispatch(.toggleOutputGroup)
        #expect(fake.activeOutputGroup?.id == g2.id)
    }

    @Test("Toggle with no groups does nothing")
    func toggleNoGroups() {
        let fake = FakeGroups(groups: [])
        makeRegistry(fake).dispatch(.toggleOutputGroup)
        #expect(fake.activated.isEmpty)
        #expect(fake.deactivations == 0)
    }

    @Test("Next walks through groups and ends on a single device")
    func nextWalks() {
        let g1 = makeGroup("One"), g2 = makeGroup("Two")
        let fake = FakeGroups(groups: [g1, g2])
        let registry = makeRegistry(fake)

        registry.dispatch(.nextOutputGroup)
        #expect(fake.activeOutputGroup?.id == g1.id)
        registry.dispatch(.nextOutputGroup)
        #expect(fake.activeOutputGroup?.id == g2.id)
        registry.dispatch(.nextOutputGroup)
        #expect(fake.activeOutputGroup == nil)
        registry.dispatch(.nextOutputGroup)
        #expect(fake.activeOutputGroup?.id == g1.id)
    }
}

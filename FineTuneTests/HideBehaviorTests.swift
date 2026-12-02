// FineTuneTests/HideBehaviorTests.swift
// HIDE only changes what the popup lists; audio settings and taps are untouched.
import Testing
import AppKit
@testable import FineTune

@Suite("Hide keeps audio settings")
@MainActor
struct HideBehaviorTests {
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

    private func pin(_ settings: SettingsManager, _ id: String, _ name: String) {
        settings.pinApp(id, info: PinnedAppInfo(persistenceIdentifier: id, displayName: name, bundleID: id))
    }

    @Test("a hidden app leaves the normal list, stays in the edit list, and keeps volume, EQ and boost")
    func hiddenAppKeepsSettings() {
        let (engine, settings) = makeEngine()
        let id = "com.test.player"
        pin(settings, id, "Player")
        pin(settings, "com.test.other", "Other")
        var eq = EQSettings()
        eq.bandGains[3] = 4
        settings.setVolume(for: id, to: 0.35)
        settings.setBoost(for: id, to: .x2)
        settings.setEQSettings(eq, for: id)
        settings.setMute(for: id, to: true)
        let tapsBefore = engine.tapApps.map(\.persistenceIdentifier)

        engine.setAppHidden(identifier: id, hidden: true)

        #expect(!engine.visibleDisplayableApps.contains { $0.id == id })
        #expect(engine.visibleDisplayableApps.contains { $0.id == "com.test.other" })
        #expect(engine.displayableApps.contains { $0.id == id })
        #expect(settings.getVolume(for: id) == 0.35)
        #expect(settings.getBoost(for: id) == .x2)
        #expect(settings.getEQSettings(for: id) == eq)
        #expect(settings.getMute(for: id) == true)
        #expect(engine.tapApps.map(\.persistenceIdentifier) == tapsBefore)

        engine.setAppHidden(identifier: id, hidden: false)
        #expect(engine.visibleDisplayableApps.contains { $0.id == id })
        #expect(settings.getVolume(for: id) == 0.35)
        #expect(settings.getBoost(for: id) == .x2)
    }

    @Test("pinned and hidden: hidden wins for the normal list, and the keyboard order skips it")
    func hiddenSkippedByNav() {
        let (engine, settings) = makeEngine()
        pin(settings, "a.app", "A")
        pin(settings, "b.app", "B")
        engine.setAppHidden(identifier: "a.app", hidden: true)
        #expect(settings.isPinned("a.app"))
        let nav = PopupKeyboardNavModel()
        nav.syncOrder(activeDevices: [], appPersistenceIDs: engine.visibleDisplayableApps.map(\.id), isEditingPriority: false)
        #expect(nav.orderedRowIDs == [.app(persistenceID: "b.app")])
    }

    @Test("hidden apps persist, decode leniently, and default to none")
    func hiddenPersistence() throws {
        var s = SettingsManager.Settings()
        #expect(s.hiddenApps.isEmpty)
        s.hiddenApps = ["x.app"]
        let back = try JSONDecoder().decode(SettingsManager.Settings.self, from: JSONEncoder().encode(s))
        #expect(back.hiddenApps == ["x.app"])
        let old = try JSONDecoder().decode(SettingsManager.Settings.self, from: Data("{}".utf8))
        #expect(old.hiddenApps.isEmpty)
        let bad = try JSONDecoder().decode(SettingsManager.Settings.self, from: Data(#"{"hiddenApps": 5}"#.utf8))
        #expect(bad.hiddenApps.isEmpty)
    }

    @Test("hiding the alert row changes nothing about its boost or EQ")
    func alertRowHideKeepsValues() {
        let (engine, settings) = makeEngine()
        var eq = EQSettings()
        eq.bandGains[0] = -3
        engine.setAlertBoost(.x3)
        engine.setAlertEQSettings(eq)
        settings.setAlertRowVisible(false)
        #expect(engine.alertBoost == .x3)
        #expect(engine.alertEQSettings == eq)
        settings.setAlertRowVisible(true)
        #expect(engine.alertBoost == .x3)
        #expect(engine.alertEQSettings == eq)
    }

    /// The 100% bug: the controller starts at the placeholder 1 and only the visible row read the
    /// real value, so with the row hidden an unmute (or restore) wrote 100% over e.g. 30%.
    @Test("a controller that was never refreshed does not write 100% over the real alert volume")
    func unrefreshedControllerKeepsRealVolume() {
        var stored = 30
        var writes: [Int] = []
        let alert = AlertVolumeController(read: { stored }, write: { stored = $0; writes.append($0) })
        #expect(!alert.isLoaded)
        alert.setMuted(false)
        #expect(writes.isEmpty)
        #expect(stored == 30)
        #expect(alert.level == 0.3)

        let other = AlertVolumeController(read: { stored }, write: { stored = $0; writes.append($0) })
        other.setMuted(true)
        other.setMuted(false)
        #expect(stored == 30)
        #expect(!writes.contains(100))
    }

    // MARK: - Sounds order, drag pins, Direct

    @Test("pinned apps keep the user's order at the top, unpinned follow, the alert row is last by default")
    func arrangeOrder() {
        let out = SoundsOrdering.arrange(pinned: ["a", "b", "c"], unpinned: ["x", "y"], includeAlert: true, order: ["c", "a"])
        #expect(out == ["c", "a", "b", "x", "y", SoundsOrdering.alertID])
        let placed = SoundsOrdering.arrange(pinned: ["a", "b"], unpinned: ["x"], includeAlert: true, order: ["b", SoundsOrdering.alertID, "a"])
        #expect(placed == ["b", SoundsOrdering.alertID, "a", "x"])
        // Unknown ids in the stored order are ignored.
        #expect(SoundsOrdering.arrange(pinned: ["a"], unpinned: [], includeAlert: false, order: ["gone", "a"]) == ["a"])
    }

    @Test("dragging an unpinned app pins it and stores the order; the rest keeps its order")
    func dragPins() {
        let (engine, settings) = makeEngine()
        pin(settings, "a.app", "A")
        pin(settings, "b.app", "B")
        pin(settings, "c.app", "C")
        engine.moveSoundsRow(id: "c.app", to: 0)
        #expect(engine.soundsRows.map(\.id) == ["c.app", "a.app", "b.app", SoundsOrdering.alertID])
        engine.moveSoundsRow(id: "a.app", to: 2)
        #expect(engine.soundsRows.map(\.id) == ["c.app", "b.app", "a.app", SoundsOrdering.alertID])
        #expect(settings.soundsOrder == ["c.app", "b.app", "a.app"])
        #expect(engine.displayableApps.map(\.id) == ["c.app", "b.app", "a.app"])
    }

    @Test("the alert row can be dragged within Sounds without being pinned")
    func dragAlert() {
        let (engine, settings) = makeEngine()
        pin(settings, "a.app", "A")
        pin(settings, "b.app", "B")
        engine.moveSoundsRow(id: SoundsOrdering.alertID, to: 1)
        #expect(engine.soundsRows.map(\.id) == ["a.app", SoundsOrdering.alertID, "b.app"])
        #expect(!settings.isPinned(SoundsOrdering.alertID))
        // Hiding keeps the position and removes only the row from the normal list.
        settings.setAlertRowVisible(false)
        #expect(engine.soundsRows.map(\.id) == ["a.app", SoundsOrdering.alertID, "b.app"])
        #expect(engine.visibleSoundsRows.map(\.id) == ["a.app", "b.app"])
    }

    @Test("move to Direct removes the app from Sounds and back; hide state and settings survive")
    func directRoundTrip() {
        let (engine, settings) = makeEngine()
        pin(settings, "a.app", "A")
        settings.setVolume(for: "a.app", to: 0.4)
        engine.moveAppToDirect(id: "a.app")
        #expect(settings.isIgnored("a.app"))
        #expect(!engine.soundsRows.contains { $0.id == "a.app" })
        engine.unignoreApp("a.app")
        #expect(!settings.isIgnored("a.app"))
        #expect(settings.getVolume(for: "a.app") == 0.4)
    }
}

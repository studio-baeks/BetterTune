// FineTuneTests/HiddenSectionTests.swift
// The edit-mode "Hidden" section: what it lists, its order, and that hiding never moves anything.
import Testing
import AppKit
@testable import FineTune

@Suite("Hidden section")
@MainActor
struct HiddenSectionTests {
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

    private func item(_ kind: HiddenKind, _ name: String, key: String? = nil) -> HiddenItem {
        HiddenItem(kind: kind, key: key ?? name, name: name)
    }

    // MARK: - Order

    @Test("Korean names sort 가나다 and English names alphabetically")
    func sortsByName() {
        let korean = HiddenList.sorted([item(.app, "다람쥐"), item(.device, "나비"), item(.group, "가방")])
        #expect(korean.map(\.name) == ["가방", "나비", "다람쥐"])
        let english = HiddenList.sorted([item(.app, "zoom"), item(.device, "Airpods"), item(.group, "desk"), item(.alert, "Beta")])
        #expect(english.map(\.name) == ["Airpods", "Beta", "desk", "zoom"])
    }

    @Test("equal names stay in kind order, then input order")
    func tiesAreStable() {
        let tied = HiddenList.sorted([
            item(.alert, "Same"), item(.app, "Same", key: "app2"), item(.group, "Same"),
            item(.device, "Same", key: "dev1"), item(.app, "Same", key: "app1"), item(.device, "Same", key: "dev0"),
        ])
        #expect(tied.map(\.kind) == [.device, .device, .group, .app, .app, .alert])
        #expect(tied.map(\.key) == ["dev1", "dev0", "Same", "app2", "app1", "Same"])
    }

    @Test("numbers inside names compare as numbers")
    func numeric() {
        #expect(HiddenList.sorted([item(.device, "Mic 10"), item(.device, "Mic 2")]).map(\.name) == ["Mic 2", "Mic 10"])
    }

    // MARK: - What is listed

    @Test("hidden apps and a hidden alert row are listed; visible ones are not")
    func listsHiddenSounds() {
        let (engine, settings) = makeEngine()
        pin(settings, "a.app", "Alpha")
        pin(settings, "b.app", "베타")
        pin(settings, "c.app", "Charlie")
        #expect(engine.hiddenSoundsItems(alertName: "Alert Volume").isEmpty)

        engine.setAppHidden(identifier: "b.app", hidden: true)
        engine.setAppHidden(identifier: "a.app", hidden: true)
        settings.setAlertRowVisible(false)
        let listed = HiddenList.sorted(engine.hiddenSoundsItems(alertName: "Alert Volume"))
        #expect(Set(listed.map(\.name)) == ["Alert Volume", "Alpha", "베타"])
        #expect(listed.filter { $0.kind == .app }.count == 2 && listed.filter { $0.kind == .alert }.count == 1)
        // The Sounds list itself no longer has them.
        #expect(engine.visibleSoundsRows.map(\.id) == ["c.app"])
    }

    // MARK: - Not draggable

    @Test("dragging a visible row never moves or reorders hidden rows")
    func dragIgnoresHidden() {
        let (engine, settings) = makeEngine()
        for (id, name) in [("a.app", "A"), ("b.app", "B"), ("c.app", "C"), ("d.app", "D")] { pin(settings, id, name) }
        engine.setAppHidden(identifier: "b.app", hidden: true)
        // Visible: a, c, d, alert. Drag d to the front.
        #expect(engine.visibleSoundsRows.map(\.id) == ["a.app", "c.app", "d.app", SoundsOrdering.alertID])
        engine.moveVisibleSoundsRow(id: "d.app", visibleTarget: 0)
        #expect(engine.visibleSoundsRows.map(\.id) == ["d.app", "a.app", "c.app", SoundsOrdering.alertID])
        // Full order: the hidden b stays between a and c.
        #expect(engine.soundsRows.map(\.id) == ["d.app", "a.app", "b.app", "c.app", SoundsOrdering.alertID])
    }

    @Test("drag mapping: slots around hidden entries")
    func movedMapping() {
        let full = ["a", "h1", "b", "h2", "c"]
        let visible = ["a", "b", "c"]
        #expect(HiddenList.moved(full: full, visible: visible, id: "c", visibleTarget: 0) == ["c", "a", "h1", "b", "h2"])
        #expect(HiddenList.moved(full: full, visible: visible, id: "a", visibleTarget: 2) == ["h1", "b", "h2", "c", "a"])
        #expect(HiddenList.moved(full: full, visible: visible, id: "a", visibleTarget: 1) == ["h1", "b", "h2", "a", "c"])
        #expect(HiddenList.moved(full: full, visible: visible, id: "b", visibleTarget: 1).filter { $0 != "h1" && $0 != "h2" } == visible)
        #expect(HiddenList.moved(full: full, visible: visible, id: "zz", visibleTarget: 0) == full)
    }

    // MARK: - Unhide restores the place

    @Test("hiding and unhiding a device leaves the stored priority order alone")
    func devicePriorityUnchanged() {
        let (_, settings) = makeEngine()
        settings.setDevicePriorityOrder(["a", "b", "c", "d"])
        let before = settings.devicePriorityOrder
        settings.toggleOutputDeviceHidden(uid: "b")
        #expect(settings.isOutputDeviceHidden("b"))
        #expect(settings.devicePriorityOrder == before)
        // The edit list keeps b's slot; only the visible rows skip it.
        let visible = ["a", "c", "d"]
        let moved = HiddenList.moved(full: before, visible: visible, id: "d", visibleTarget: 1)
        #expect(moved == ["a", "b", "d", "c"])
        settings.toggleOutputDeviceHidden(uid: "b")
        #expect(!settings.isOutputDeviceHidden("b"))
        #expect(settings.devicePriorityOrder == before)
    }

    @Test("hiding and unhiding a pinned app keeps its place in the pinned order")
    func pinnedOrderRestored() {
        let (engine, settings) = makeEngine()
        for (id, name) in [("a.app", "A"), ("b.app", "B"), ("c.app", "C")] { pin(settings, id, name) }
        engine.moveSoundsRow(id: "c.app", to: 0)
        let order = engine.soundsRows.map(\.id)
        let stored = settings.soundsOrder
        #expect(order == ["c.app", "a.app", "b.app", SoundsOrdering.alertID])

        engine.setAppHidden(identifier: "a.app", hidden: true)
        #expect(settings.soundsOrder == stored)
        #expect(engine.visibleSoundsRows.map(\.id) == ["c.app", "b.app", SoundsOrdering.alertID])

        engine.setAppHidden(identifier: "a.app", hidden: false)
        #expect(engine.soundsRows.map(\.id) == order)
        #expect(engine.visibleSoundsRows.map(\.id) == order)
        #expect(settings.isPinned("a.app"))
    }

    // MARK: - Normal mode

    @Test("normal mode: a hidden output stays listed while it is in use, and drops afterwards")
    func inUseStaysInNormalMode() {
        let a = AudioDevice(id: 1, uid: "a", name: "A", icon: nil, supportsAutoEQ: false)
        let b = AudioDevice(id: 2, uid: "b", name: "B", icon: nil, supportsAutoEQ: false)
        let c = AudioDevice(id: 3, uid: "c", name: "C", icon: nil, supportsAutoEQ: false)
        let hidden: Set<String> = ["b", "c"]
        let inUse = HiddenList.normalModeDevices(all: [a, b, c], defaultUID: "b") { hidden.contains($0) }
        #expect(inUse.map(\.uid) == ["a", "b"])
        let after = HiddenList.normalModeDevices(all: [a, b, c], defaultUID: "a") { hidden.contains($0) }
        #expect(after.map(\.uid) == ["a"])
        // Everything hidden and nothing in use: show the whole list rather than an empty one.
        let allHidden = HiddenList.normalModeDevices(all: [b, c], defaultUID: nil) { hidden.contains($0) }
        #expect(allHidden.map(\.uid) == ["b", "c"])
    }
}

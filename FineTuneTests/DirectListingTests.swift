// FineTuneTests/DirectListingTests.swift
// Direct rows follow the Sounds rules: normal mode lists running + pinned (never hidden), edit
// mode lists everything, dragging pins and stores a Direct order, flags survive a move to Sounds.
import AppKit
import Foundation
import Testing
@testable import FineTune

@Suite("Direct listing (pure)")
struct DirectListingPureTests {
    private func e(_ id: String, running: Bool = false, pinned: Bool = false, hidden: Bool = false) -> DirectEntry {
        DirectEntry(id: id, name: id, isRunning: running, isPinned: pinned, isHidden: hidden)
    }

    @Test("normal mode: running and pinned apps, hidden ones left out, stopped unpinned ones left out")
    func normal() {
        let entries = [e("a", running: true), e("b"), e("c", pinned: true), e("d", running: true, hidden: true), e("f", pinned: true, hidden: true)]
        let arranged = DirectListing.arrange(entries, order: [])
        #expect(DirectListing.normalMode(entries, arranged: arranged) == ["c", "a"])
    }

    @Test("edit mode: every app that is not hidden, hidden ones by name at the bottom")
    func edit() {
        let entries = [e("a", running: true), e("b"), e("z", hidden: true), e("m", pinned: true, hidden: true)]
        let arranged = DirectListing.arrange(entries, order: [])
        #expect(DirectListing.editMode(entries, arranged: arranged) == ["a", "b"])
        #expect(DirectListing.hidden(entries) == ["m", "z"])
    }

    @Test("pinned apps keep the stored order at the top; running follow, then stopped")
    func order() {
        let entries = [e("a", pinned: true), e("b", pinned: true), e("c", pinned: true), e("x"), e("y", running: true)]
        #expect(DirectListing.arrange(entries, order: ["c", "a"]) == ["c", "a", "b", "y", "x"])
        #expect(DirectListing.arrange(entries, order: ["gone", "b"]) == ["b", "a", "c", "y", "x"])
    }
}

@Suite("Direct pin, hide and drag")
@MainActor
struct DirectEngineListingTests {
    private func makeEngine() -> (AudioEngine, SettingsManager) {
        let settings = SettingsManager(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let monitor = MockAudioDeviceMonitor()
        let engine = AudioEngine(
            permission: AudioRecordingPermission(), settingsManager: settings, autoEQProfileManager: AutoEQProfileManager(),
            deviceProvider: monitor, deviceVolumeMonitor: MockDeviceVolumeProviding(deviceMonitor: monitor),
            startMonitorsAutomatically: false)
        return (engine, settings)
    }

    private func direct(_ settings: SettingsManager, _ id: String, _ name: String) {
        settings.ignoreApp(id, info: IgnoredAppInfo(persistenceIdentifier: id, displayName: name, bundleID: id))
    }

    @Test("not running and not pinned: leaves the normal popup, stays in edit mode; pinning lists it")
    func pinListsIt() {
        let (engine, settings) = makeEngine()
        direct(settings, "a.app", "A")
        direct(settings, "b.app", "B")
        #expect(engine.normalDirectRows.isEmpty)
        #expect(engine.editDirectRows.map(\.id) == ["a.app", "b.app"])
        engine.setDirectPinned(id: "b.app", pinned: true)
        #expect(engine.normalDirectRows.map(\.id) == ["b.app"])
        #expect(engine.directRows.first { $0.id == "b.app" }?.isPinned == true)
        engine.setDirectPinned(id: "b.app", pinned: false)
        #expect(engine.normalDirectRows.isEmpty)
    }

    @Test("hide: gone from the normal popup, last in edit mode's hidden list, unhide returns it")
    func hide() {
        let (engine, settings) = makeEngine()
        direct(settings, "a.app", "A")
        direct(settings, "b.app", "B")
        engine.setDirectPinned(id: "a.app", pinned: true)
        engine.setDirectPinned(id: "b.app", pinned: true)
        engine.setAppHidden(identifier: "a.app", hidden: true)
        #expect(engine.normalDirectRows.map(\.id) == ["b.app"])
        #expect(engine.editDirectRows.map(\.id) == ["b.app"])
        #expect(engine.hiddenDirectRows.map(\.id) == ["a.app"])
        #expect(engine.directRows.count == 2)
        engine.setAppHidden(identifier: "a.app", hidden: false)
        #expect(engine.normalDirectRows.map(\.id) == ["a.app", "b.app"])
        #expect(engine.hiddenDirectRows.isEmpty)
    }

    @Test("dragging pins the app and stores a Direct order; Sounds order is untouched")
    func drag() {
        let (engine, settings) = makeEngine()
        for (id, name) in [("a.app", "A"), ("b.app", "B"), ("c.app", "C")] { direct(settings, id, name) }
        engine.moveVisibleDirectRow(id: "c.app", visibleTarget: 0)
        #expect(engine.directRows.map(\.id).first == "c.app")
        #expect(settings.isPinned("c.app"))
        #expect(settings.directOrder == ["c.app"])
        engine.moveVisibleDirectRow(id: "a.app", visibleTarget: 1)
        #expect(engine.directRows.map(\.id) == ["c.app", "a.app", "b.app"])
        #expect(settings.directOrder == ["c.app", "a.app"])
        #expect(settings.soundsOrder.isEmpty)
    }

    @Test("a hidden pinned app keeps its place when a visible row is dragged")
    func dragKeepsHidden() {
        let (engine, settings) = makeEngine()
        for (id, name) in [("a.app", "A"), ("b.app", "B"), ("c.app", "C")] { direct(settings, id, name) }
        for id in ["a.app", "b.app", "c.app"] { engine.setDirectPinned(id: id, pinned: true) }
        engine.setAppHidden(identifier: "b.app", hidden: true)
        engine.moveVisibleDirectRow(id: "c.app", visibleTarget: 0)
        #expect(engine.directRows.map(\.id) == ["c.app", "a.app", "b.app"])
        engine.setAppHidden(identifier: "b.app", hidden: false)
        #expect(engine.normalDirectRows.map(\.id) == ["c.app", "a.app", "b.app"])
    }

    @Test("pin and hide flags stay when the app moves to Sounds and back")
    func flagsSurviveMove() {
        let (engine, settings) = makeEngine()
        direct(settings, "a.app", "A")
        engine.setDirectPinned(id: "a.app", pinned: true)
        engine.setAppHidden(identifier: "a.app", hidden: true)
        settings.unignoreApp("a.app")
        #expect(settings.isPinned("a.app"))
        #expect(settings.isAppHidden("a.app"))
    }

    @Test("the Direct order is stored, decoded leniently, and cleared on reset")
    func orderPersistence() throws {
        let (_, settings) = makeEngine()
        settings.setDirectOrder(["x", "y"])
        #expect(settings.directOrder == ["x", "y"])
        let data = Data(#"{"soundsOrder": ["s"], "directOrder": 5}"#.utf8)
        let decoded = try JSONDecoder().decode(SettingsManager.Settings.self, from: data)
        #expect(decoded.directOrder.isEmpty)
        #expect(decoded.soundsOrder == ["s"])
        settings.resetAllSettings()
        #expect(settings.directOrder.isEmpty)
    }
}

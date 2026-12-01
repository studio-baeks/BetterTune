// FineTuneTests/AutoIgnoreKeepsPinTests.swift
import Testing
import AppKit
@testable import FineTune

@Suite("Auto-ignore and pins")
@MainActor
struct AutoIgnoreKeepsPinTests {
    private func make() -> (AppListCoordinator, SettingsManager, AudioApp) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let settings = SettingsManager(directory: dir)
        let app = AudioApp(id: 100, processObjectIDs: [], name: "AmpliTube 5", icon: NSImage(), bundleID: "com.ikmultimedia.AmpliTube5")
        settings.pinApp(app.persistenceIdentifier, info: PinnedAppInfo(
            persistenceIdentifier: app.persistenceIdentifier, displayName: app.name, bundleID: app.bundleID))
        return (AppListCoordinator(settingsManager: settings), settings, app)
    }

    @Test("Auto-ignoring a pinned direct app keeps its pin, restored view after un-ignore")
    func autoIgnoreKeepsPin() {
        let (coordinator, settings, app) = make()
        #expect(coordinator.autoIgnoreIfDirect(app))
        #expect(settings.isPinned(app.persistenceIdentifier))
        coordinator.clearIgnore(app.persistenceIdentifier)
        #expect(settings.isPinned(app.persistenceIdentifier))
    }

    @Test("A manual ignore still unpins")
    func manualIgnoreUnpins() {
        let (coordinator, settings, app) = make()
        coordinator.recordIgnore(app)
        #expect(!settings.isPinned(app.persistenceIdentifier))
    }

    @Test("An ignored but pinned app gets no pinned-inactive row, and returns after un-ignore")
    func ignoredPinHasNoRow() {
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
        let app = AudioApp(id: 100, processObjectIDs: [], name: "AmpliTube 5", icon: NSImage(), bundleID: "com.ikmultimedia.AmpliTube5")
        settings.pinApp(app.persistenceIdentifier, info: PinnedAppInfo(
            persistenceIdentifier: app.persistenceIdentifier, displayName: app.name, bundleID: app.bundleID))
        #expect(engine.appListCoordinator.autoIgnoreIfDirect(app))
        #expect(!engine.displayableApps.contains { $0.id == app.persistenceIdentifier })
        engine.appListCoordinator.clearIgnore(app.persistenceIdentifier)
        #expect(engine.displayableApps.contains { $0.id == app.persistenceIdentifier })
    }
}

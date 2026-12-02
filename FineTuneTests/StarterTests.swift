// The first-run Starter: when it appears, how it is kept from upgraders, and its steps.
import Testing
import Foundation
import AppKit
@testable import FineTune

@MainActor
private final class CountingPopup: MenuBarPopupControlling {
    private(set) var toggles = 0
    func toggle() { toggles += 1 }
}

@MainActor
@Suite("Starter")
struct StarterTests {
    private func tempDir() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("StarterTests-\(UUID().uuidString)")
    }

    private func makeController(
        settings: SettingsManager,
        popup: CountingPopup = CountingPopup(),
        importAvailable: Bool = false
    ) -> StarterWindowController {
        StarterWindowController(
            settings: settings,
            permission: AudioRecordingPermission(),
            accessibility: AccessibilityPermissionService(),
            popup: popup,
            importAvailable: { importAvailable },
            openPopupDelay: .milliseconds(10)
        )
    }

    // MARK: Saved flag

    @Test("A settings file from an earlier version has no Starter flag and decodes as not pending")
    func oldSettingsNotPending() throws {
        let old = #"{"launchAtLogin": true, "menuBarIconStyle": "default"}"#
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(old.utf8))
        #expect(decoded.starterPending == false)
        #expect(AppSettings().starterPending == false)
    }

    @Test("A corrupt flag falls back to not pending")
    func corruptFlag() throws {
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"starterPending": "yes"}"#.utf8))
        #expect(decoded.starterPending == false)
    }

    @Test("The pending flag survives a save and load")
    func flagPersists() throws {
        let dir = tempDir()
        let first = SettingsManager(directory: dir)
        first.appSettings.starterPending = true
        first.flushSync()
        let second = SettingsManager(directory: dir)
        #expect(second.appSettings.starterPending == true)
    }

    // MARK: When it appears

    @Test("A fresh install shows the Starter")
    func freshInstallShows() {
        let settings = SettingsManager(directory: tempDir())
        StarterPolicy.prepare(isFirstLaunch: true, settings: settings)
        #expect(StarterPolicy.shouldShow(settings: settings))
        let controller = makeController(settings: settings)
        #expect(controller.showIfNeeded())
        #expect(controller.isShowing)
        controller.window?.close()
    }

    @Test("Existing settings never open the Starter by themselves")
    func upgradeDoesNotShow() {
        let settings = SettingsManager(directory: tempDir())
        StarterPolicy.prepare(isFirstLaunch: false, settings: settings)
        #expect(!StarterPolicy.shouldShow(settings: settings))
        let controller = makeController(settings: settings)
        #expect(!controller.showIfNeeded())
        #expect(controller.window == nil)
    }

    @Test("Closing the window marks the Starter as seen")
    func closingMarksSeen() {
        let settings = SettingsManager(directory: tempDir())
        StarterPolicy.prepare(isFirstLaunch: true, settings: settings)
        let controller = makeController(settings: settings)
        controller.showIfNeeded()
        controller.window?.close()
        #expect(!settings.appSettings.starterPending)
        #expect(controller.window == nil)
        #expect(!controller.showIfNeeded())
    }

    @Test("Show Starter opens it again after it was seen")
    func settingsButtonReopens() {
        let settings = SettingsManager(directory: tempDir())
        let controller = makeController(settings: settings)
        #expect(!controller.showIfNeeded())
        controller.show()
        #expect(controller.isShowing)
        #expect(!settings.appSettings.starterPending)
        let window = controller.window
        controller.show()  // already open: the same window comes forward
        #expect(controller.window === window)
        controller.window?.close()
    }

    @Test("Done closes the window and opens the popup")
    func doneOpensPopup() async throws {
        let settings = SettingsManager(directory: tempDir())
        StarterPolicy.prepare(isFirstLaunch: true, settings: settings)
        let popup = CountingPopup()
        let controller = makeController(settings: settings, popup: popup)
        controller.showIfNeeded()
        controller.finish()  // what the Done button calls
        try await Task.sleep(for: .milliseconds(200))
        #expect(controller.window == nil)
        #expect(!settings.appSettings.starterPending)
        #expect(popup.toggles == 1)
    }

    @Test("The window is centred, closable and not resizable")
    func windowShape() {
        let settings = SettingsManager(directory: tempDir())
        let controller = makeController(settings: settings)
        controller.show()
        let window = try! #require(controller.window)
        #expect(window.styleMask.contains(.closable))
        #expect(!window.styleMask.contains(.resizable))
        #expect(window.contentView?.frame.size == NSSize(width: StarterMetrics.width, height: StarterMetrics.height))
        window.close()
    }

    // MARK: Steps

    @Test("Without FineTune settings the import step is skipped")
    func importStepSkipped() {
        let flow = StarterFlow(importAvailable: false)
        #expect(flow.steps == [.welcome, .permission, .options, .done])
    }

    @Test("With FineTune settings the steps run in order")
    func stepOrder() {
        let flow = StarterFlow(importAvailable: true)
        #expect(flow.steps == [.welcome, .permission, .importSettings, .options, .done])
        #expect(flow.isFirst && !flow.isLast)
        flow.back()
        #expect(flow.step == .welcome)
        for _ in 0..<10 { flow.next() }
        #expect(flow.step == .done && flow.isLast)
    }

    @Test("A finished import shows its summary lines; a failure shows the reason")
    func importStates() {
        var summary = FineTuneImportSummary()
        summary.appCount = 3
        let ok = StarterFlow(importAvailable: true, importer: { summary })
        #expect(ok.importState == .ready)
        ok.runImport(enLocale)
        #expect(ok.importState == .done(lines: summary.lines(enLocale)))

        let bad = StarterFlow(importAvailable: true, importer: { throw FineTuneImportError.corrupt })
        bad.runImport(enLocale)
        #expect(bad.importState == .failed(message: FineTuneImportError.corrupt.message(enLocale)))

        #expect(StarterFlow(importAvailable: true, alreadyImported: true).importState == .alreadyDone)
    }
}

// FineTune/Views/Starter/StarterWindowController.swift
import SwiftUI
import AppKit

/// Owns the Starter window. BetterTune is a menu-bar app, so the Starter is its own centred,
/// closable, fixed-size NSWindow. It never changes the activation policy or the Dock tile.
/// Closing it by any route (Done or the close button) counts as seen and is not shown again on
/// its own; Settings › General can open it again.
@MainActor
final class StarterWindowController: NSObject, NSWindowDelegate {
    private let settings: SettingsManager
    private let permission: AudioRecordingPermission
    private let accessibility: AccessibilityPermissionService
    private let popup: MenuBarPopupControlling
    private let importAvailable: () -> Bool
    private let openPopupDelay: Duration

    private(set) var window: NSWindow?

    init(
        settings: SettingsManager,
        permission: AudioRecordingPermission,
        accessibility: AccessibilityPermissionService,
        popup: MenuBarPopupControlling,
        importAvailable: @escaping () -> Bool = { FineTuneImporter.isAvailable() },
        openPopupDelay: Duration = .milliseconds(250)
    ) {
        self.settings = settings
        self.permission = permission
        self.accessibility = accessibility
        self.popup = popup
        self.importAvailable = importAvailable
        self.openPopupDelay = openPopupDelay
    }

    var isShowing: Bool { window?.isVisible == true }

    /// Opens the Starter on a fresh install and does nothing otherwise. Returns whether it opened.
    @discardableResult
    func showIfNeeded() -> Bool {
        guard StarterPolicy.shouldShow(settings: settings) else { return false }
        show()
        return true
    }

    /// Opens the Starter regardless of the saved flag (Settings › General › Show Starter…).
    func show() {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        let flow = StarterFlow(
            importAvailable: importAvailable(),
            alreadyImported: settings.fineTuneImportCompleted,
            importer: { [settings] in try FineTuneImporter.performImport(settings: settings) }
        )
        let root = StarterRoot(
            flow: flow, settings: settings, permission: permission,
            accessibility: accessibility, onFinish: { [weak self] in self?.finish() }
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: StarterMetrics.width, height: StarterMetrics.height),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        window.title = l10n("Welcome to BetterTune", settings.appSettings.settingsLanguage.locale)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: root)
        window.delegate = self
        window.center()
        self.window = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    /// Done: close the window and open the popup it just pointed at.
    func finish() {
        window?.close()
        let popup = popup
        let delay = openPopupDelay
        Task { @MainActor in
            try? await Task.sleep(for: delay)
            popup.toggle()
        }
    }

    func windowWillClose(_ notification: Notification) {
        if settings.appSettings.starterPending { settings.appSettings.starterPending = false }
        window?.delegate = nil
        window = nil
    }
}

/// The Starter with the user's theme applied to its window, as the Settings window does.
private struct StarterRoot: View {
    let flow: StarterFlow
    @Bindable var settings: SettingsManager
    let permission: AudioRecordingPermission
    @Bindable var accessibility: AccessibilityPermissionService
    let onFinish: () -> Void

    var body: some View {
        StarterView(flow: flow, settings: settings, permission: permission,
                    accessibility: accessibility, onFinish: onFinish)
            .preferredColorScheme(settings.appSettings.appearance.swiftUIColorScheme)
            .background(WindowAppearanceBridge(appearance: settings.appSettings.appearance.nsAppearance))
            .background(WindowTitleBridge(title: l10n("Welcome to BetterTune", settings.appSettings.settingsLanguage.locale)))
            .uiLanguage(.settings, settings)
    }
}

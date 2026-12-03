// FineTune/FineTuneApp.swift
import SwiftUI
import UserNotifications
import AppKit
import os

private let logger = Logger(subsystem: "com.studiobaeks.BetterTune", category: "App")

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    var audioEngine: AudioEngine?

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let audioEngine = audioEngine else {
            return
        }
        let urlHandler = URLHandler(audioEngine: audioEngine)

        for url in urls {
            urlHandler.handleURL(url)
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner])
    }

    /// LSUIElement agent — closing the Settings window must not terminate the app.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}

@main
struct FineTuneApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var audioEngine: AudioEngine
    @State private var accessibility: AccessibilityPermissionService
    @State private var mediaKeyStatus: MediaKeyStatus
    @State private var popupVisibility: PopupVisibilityService
    @State private var hudController: HUDWindowController
    @State private var mediaKeyMonitor: MediaKeyMonitor
    @State private var feedbackPlayer: VolumeFeedbackPlayer
    @State private var iconCoordinator: MenuBarIconCoordinator
    @State private var menuBarPopupController: MenuBarPopupController
    @State private var shortcutsRegistry: ShortcutsRegistry
    @State private var resolver: TargetAppResolver
    @State private var starter: StarterWindowController
    @StateObject private var updateManager = UpdateManager()
    @State private var showMenuBarExtra = true

    /// Snapshot icon computed at launch from the user's chosen style and the current
    /// default-device volume/mute. The coordinator keeps it in sync afterwards.
    private let launchIconImage: NSImage

    var body: some Scene {
        // Declared before FluidMenuBarExtra so this Settings scene wins over
        // FluidMenuBarExtra's `Settings {}` placeholder. Both ⌘, and the
        // gear button route here via openSettings().
        Settings {
            SettingsRootView(
                settings: audioEngine.settingsManager,
                audioEngine: audioEngine,
                deviceVolumeMonitor: audioEngine.deviceVolumeMonitor as! DeviceVolumeMonitor,
                accessibility: accessibility,
                mediaKeyStatus: mediaKeyStatus,
                mediaKeyMonitor: mediaKeyMonitor,
                shortcutsRegistry: shortcutsRegistry,
                updateManager: updateManager,
                onShowStarter: { starter.show() }
            )
            .uiLanguage(.settings, audioEngine.settingsManager)
        }
        FluidMenuBarExtra("BetterTune", image: launchIconImage, isInserted: $showMenuBarExtra) {
            menuBarContent
        }
    }

    @ViewBuilder
    private var menuBarContent: some View {
        // `deviceVolumeMonitor` is declared as `any DeviceVolumeProviding` on
        // AudioEngine so tests can inject mocks; in production it's always the
        // concrete `DeviceVolumeMonitor` that this view consumes directly.
        MenuBarPopupView(
            audioEngine: audioEngine,
            deviceVolumeMonitor: audioEngine.deviceVolumeMonitor as! DeviceVolumeMonitor,
            updateManager: updateManager,
            permission: audioEngine.permission,
            accessibility: accessibility,
            mediaKeyStatus: mediaKeyStatus,
            popupVisibility: popupVisibility,
            hudController: hudController,
            mediaKeyMonitor: mediaKeyMonitor
        )
        .uiLanguage(.popup, audioEngine.settingsManager)
        .task {
            // Idempotent: subsequent task runs (popup re-open) are no-ops inside start().
            shortcutsRegistry.start()
        }
    }

    init() {
        // BetterTune: when the binary only hosts unit tests, run inert — no permission prompts,
        // no taps, no real settings file, no cleanup of a running copy's aggregates.
        let hostingTests = RuntimeEnvironment.isHostingTests

        if !hostingTests {
            // Install crash handler to clean up aggregate devices on abnormal exit
            CrashGuard.install()
            // Destroy any orphaned aggregate devices from previous crashes
            OrphanedTapCleanup.destroyOrphanedDevices()
        }

        // First run: no BetterTune settings file yet. Checked before SettingsManager loads.
        let isFirstLaunch = !hostingTests && FineTuneImporter.isFirstLaunch()
        let settings = hostingTests
            ? SettingsManager(directory: FileManager.default.temporaryDirectory.appendingPathComponent("BetterTuneTestHost-\(UUID().uuidString)"))
            : SettingsManager()
        var importedFineTune = false
        if isFirstLaunch && FineTuneImporter.isAvailable() {
            // Must run before AutoEQProfileManager so copied profile files are picked up.
            if (try? FineTuneImporter.performImport(settings: settings)) != nil {
                importedFineTune = true
            }
        }
        StarterPolicy.prepare(isFirstLaunch: isFirstLaunch, settings: settings)
        if isFirstLaunch {
            settings.flushSync()  // creates the file so the first-run path is one-time
            DispatchQueue.main.async { FineTuneImporter.presentRunningAlertIfNeeded() }
        }
        let profileManager = AutoEQProfileManager()
        let permission = AudioRecordingPermission()
        let engine = AudioEngine(
            permission: permission,
            settingsManager: settings,
            autoEQProfileManager: profileManager,
            startMonitorsAutomatically: !hostingTests
        )
        if !hostingTests { engine.enableDirectMeters(hal: CoreAudioHAL()) }
        _audioEngine = State(initialValue: engine)
        _showMenuBarExtra = State(initialValue: !hostingTests)

        // Media keys / HUD services — instantiated at app scope so the tap
        // and HUD panel outlive popup open/close cycles.
        let accessibilityService = AccessibilityPermissionService()
        let statusService = MediaKeyStatus()
        let popupService = PopupVisibilityService()
        let hud = HUDWindowController(settingsManager: settings, mediaKeyStatus: statusService, popupVisibility: popupService)
        let feedbackPlayer = VolumeFeedbackPlayer()
        feedbackPlayer.output = engine
        if !hostingTests { feedbackPlayer.preload() }

        let monitor = MediaKeyMonitor(
            decoder: IOKitMediaKeyDecoder(),
            audioEngine: engine,
            settingsManager: settings,
            accessibility: accessibilityService,
            hudController: hud,
            popupVisibility: popupService,
            mediaKeyStatus: statusService
        )
        monitor.feedbackPlayer = feedbackPlayer
        // The interactive Tahoe slider drives the same target as the keys (group master or device).
        hud.volumeWriter = { [weak monitor] sliderFraction in
            monitor?.applyHUDSlider(sliderFraction)
        }
        // The HUD wears the icon the popup shows for the output the keys control.
        hud.deviceIconProvider = { [weak engine, weak settings] in
            guard let engine, let settings else { return nil }
            if engine.isOutputGroupEngaged, let group = engine.activeOutputGroup {
                return NSImage(systemSymbolName: group.iconSymbol ?? OutputGroup.defaultIconSymbol,
                               accessibilityDescription: group.name)
            }
            let id = engine.deviceVolumeMonitor.defaultDeviceID
            guard let device = engine.deviceMonitor.outputDevices.first(where: { $0.id == id }) else { return nil }
            return DeviceIconResolver.displayIcon(
                overrideSymbol: settings.getDeviceIconOverride(for: device.uid),
                automatic: device.icon, deviceName: device.name)
        }
        _accessibility = State(initialValue: accessibilityService)
        _mediaKeyStatus = State(initialValue: statusService)
        _popupVisibility = State(initialValue: popupService)
        _hudController = State(initialValue: hud)
        _mediaKeyMonitor = State(initialValue: monitor)
        _feedbackPlayer = State(initialValue: feedbackPlayer)

        let coordinator = MenuBarIconCoordinator(
            deviceVolumeMonitor: engine.deviceVolumeMonitor as! DeviceVolumeMonitor,
            deviceProvider: engine.deviceMonitor,
            settings: settings
        )
        monitor.iconCoordinator = coordinator
        // Defer start() so NSApplication.shared is fully bootstrapped before we walk NSApp.windows.
        if !hostingTests {
            DispatchQueue.main.async { [coordinator] in coordinator.start() }
            DispatchQueue.main.async { [hud] in hud.prewarm() }
            // BetterTune: only the Dock tile keeps FineTune's icon. The bundle icon, which
            // Finder, About, update prompts and System Settings show, is BetterTune's own.
            // Draw only the Dock tile: changing applicationIconImage also put FineTune's
            // icon on notifications and other places that ask the running app for its icon.
            DispatchQueue.main.async {
                let tile = NSApp.dockTile
                tile.contentView = NSImageView(image: NSImage(named: "DockIcon") ?? NSImage())
                tile.display()
            }
        }
        _iconCoordinator = State(initialValue: coordinator)

        // Render the scene's first frame with the user's chosen style instead of a generic
        // placeholder, so non-speaker styles don't briefly flash a speaker icon at launch.
        let launchVolumeMonitor = engine.deviceVolumeMonitor
        let launchID = launchVolumeMonitor.defaultDeviceID
        let launchState = MenuBarIconState.baseline(
            style: settings.appSettings.menuBarIconStyle,
            volume: launchVolumeMonitor.volumes[launchID] ?? 1.0,
            muted: launchVolumeMonitor.muteStates[launchID] ?? false,
            deviceSymbol: MenuBarDeviceIconResolver.resolveSymbol(
                priorityOrder: settings.devicePriorityOrder,
                outputDevices: engine.deviceMonitor.outputDevices,
                defaultDeviceID: launchID,
                overrideForUID: { settings.getDeviceIconOverride(for: $0) }
            )
        )
        // The fallback must go through the shared canvas too, or the status
        // item launches at natural symbol width and jumps on the first apply().
        launchIconImage = launchState.image.nsImage()
            ?? MenuBarIconImage.systemSymbol("speaker.wave.2").nsImage()!

        // Start Accessibility polling immediately so `isTrustedCached` is live
        // before the user first opens Settings. The trust-flip callback wires
        // the monitor to reconcile its tap state whenever trust changes — this
        // is the single source of truth for retroactive start/stop (a `.onChange`
        // inside MenuBarPopupView would miss flips when the popup is closed).
        accessibilityService.onTrustChanged = { [weak monitor] _ in
            monitor?.reconcile()
        }
        if !hostingTests {
            accessibilityService.start()
            monitor.reconcile()
        }

        // Global hotkeys (KeyboardShortcuts SPM, Carbon-backed; no Accessibility
        // permission required for the hotkey itself). Registry start() is deferred
        // to a SwiftUI `.task` on the popup content so the FluidMenuBarExtra
        // status item has been materialized before any hotkey can fire.
        let popupController = MenuBarPopupController()
        let resolver = TargetAppResolver(
            ownBundleID: Bundle.main.bundleIdentifier ?? "com.studiobaeks.BetterTune"
        )
        if !hostingTests {
            resolver.start()
        }
        let registry = ShortcutsRegistry(
            settings: settings,
            popupController: popupController,
            resolver: resolver,
            audioEngine: engine,
            hud: hud
        )
        _menuBarPopupController = State(initialValue: popupController)
        _shortcutsRegistry = State(initialValue: registry)
        engine.onSettingsReset = { [weak monitor, weak registry] in
            registry?.resetAll()
            monitor?.reconcile()
        }
        _resolver = State(initialValue: resolver)

        let starterController = StarterWindowController(
            settings: settings, permission: permission,
            accessibility: accessibilityService, popup: popupController
        )
        _starter = State(initialValue: starterController)

        // Pass engine to AppDelegate
        _appDelegate.wrappedValue.audioEngine = engine

        if hostingTests {
            return
        }

        // A fresh install asks from the Starter's permission step instead, so the system
        // dialog does not appear before BetterTune has said why it needs it.
        if permission.status == .unknown && !StarterPolicy.shouldShow(settings: settings) {
            permission.request()
        }
        DispatchQueue.main.async { [starterController] in starterController.showIfNeeded() }

        // DeviceVolumeMonitor is now created and started inside AudioEngine
        // This ensures proper initialization order: deviceMonitor.start() -> deviceVolumeMonitor.start()

        // Set delegate before requesting authorization so willPresent is called
        UNUserNotificationCenter.current().delegate = _appDelegate.wrappedValue

        // Request notification authorization (for device disconnect alerts)
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { [importedFineTune] granted, error in
            if let error {
                logger.error("Notification authorization error: \(error.localizedDescription)")
            }
            if granted && importedFineTune {
                FineTuneImporter.postImportedNotification()
            }
            // If not granted, notifications will silently not appear - acceptable behavior
        }

        // Flush debounced settings + tear down the CGEventTap before dealloc.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [settings, monitor, accessibilityService, hud, coordinator, engine] _ in
            MainActor.assumeIsolated {
                // Plugin windows still open save before the instances are torn down.
                EffectsUIModel.shared(for: settings).controller.saveAllOpenEditorsNow()
                engine.shutdown()
                coordinator.stop()
                monitor.stop()
                accessibilityService.stop()
                hud.shutdown()
                settings.flushSync()
            }
        }
    }
}

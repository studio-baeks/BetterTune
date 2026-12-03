// FineTune/Views/HUD/HUDWindowController.swift
import AppKit
import SwiftUI
import os

/// Owns the on-screen volume HUD panel and its auto-hide timing.
@MainActor
final class HUDWindowController: MediaKeyHUDPresenting {
    private let settingsManager: SettingsManager
    private let mediaKeyStatus: MediaKeyStatus
    private let popupVisibility: PopupVisibilityService
    private let logger = Logger(subsystem: "com.studiobaeks.BetterTune", category: "HUDWindowController")

    private var panel: NSPanel?
    private var hostingView: NSHostingView<AnyView>?
    /// Liquid Glass around the Tahoe HUD's hosting view (AppKit's glass renders in this
    /// borderless, non-activating panel; SwiftUI's `.glassEffect` did not).
    private var glassView: NSGlassEffectView?
    private var hideTask: Task<Void, Never>?
    private var styleAtLastShow: HUDStyle = .tahoe
    private var fadeState = HUDFadeState()
    /// The animated level and the output's icon both HUD styles draw from.
    let levelModel = HUDLevelModel()
    /// The icon the popup shows for the output the keys control (device image or override
    /// symbol; the group's symbol while a group is engaged). Wired by the app.
    var deviceIconProvider: (() -> NSImage?)?
    /// Frame the panel was last sent to by `show`; nil once a fade-out or a per-app
    /// presentation may have changed it.
    private var presentedFrame: NSRect?

    /// A new presentation while the panel is still fading out: drop the pending order-out
    /// and bring the alpha back (a zero-length group overrides the in-flight animator).
    private func cancelPendingFade(_ panel: NSPanel) {
        fadeState.present()
        guard panel.alphaValue < 1 else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0
            panel.animator().alphaValue = 1.0
        }
    }

    /// Slider fraction in [0, 1]. The wiring site converts to gain using the current device's tier.
    var volumeWriter: ((Double) -> Void)?

    // MARK: - Suppression-degraded tracking

    private var lastSwallowedKeyTime: DispatchTime?
    /// Whether the native handler fired for the latest swallow; a clean swallow clears the latch.
    private var notifiedSinceSwallow = false
    private var suppressionRecoveryTask: Task<Void, Never>?
    /// How long after a swallow to wait for the native notification before declaring it clean.
    var suppressionRecoveryDelay: Duration = .milliseconds(600)
    private var settingsChangedObserver: NSObjectProtocol?

    var hideDelayOverride: Duration?
    var frameProvider: () -> NSRect? = { NSScreen.main?.visibleFrame ?? NSScreen.screens.first?.visibleFrame }
    /// Tests replace it: the real check reads whatever app is in front on this Mac.
    var isFullscreenProvider: (() -> Bool)?
    private(set) var showCallCount: Int = 0
    private(set) var showDidUpdatePanel: Bool = false
    /// Re-frames of an already visible panel (a repeat on the same frame adds none).
    private(set) var reframeCount: Int = 0
    /// The HUD window's frame right now (tests).
    var panelFrame: NSRect? { panel?.frame }

    init(
        settingsManager: SettingsManager,
        mediaKeyStatus: MediaKeyStatus,
        popupVisibility: PopupVisibilityService
    ) {
        self.settingsManager = settingsManager
        self.mediaKeyStatus = mediaKeyStatus
        self.popupVisibility = popupVisibility
        subscribeToSettingsChangedNotification()
    }

    isolated deinit {
        if let observer = settingsChangedObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
        }
        // Prefer shutdown() for synchronous teardown during willTerminate; this
        // deinit safety-net only fires for objects released without that call.
        if let panel {
            panel.orderOut(nil)
        }
    }

    /// Synchronous teardown for `willTerminate` — hides without animation.
    func shutdown() {
        hideTask?.cancel()
        hideTask = nil
        if let panel, panel.isVisible {
            panel.orderOut(nil)
        }
    }

    // MARK: - Style-indexed hide delay

    func hideDelay(for style: HUDStyle) -> Duration {
        if let override = hideDelayOverride { return override }
        // BetterDisplay's HUD starts closing 0.67-0.82 s after the last key tick.
        return .milliseconds(750)
    }

    // MARK: - Public API

    /// Builds the panel, the glass and hosting views ahead of the first key press, so that press
    /// does not pay for creating them. Nothing becomes visible.
    func prewarm() {
        guard panel == nil, settingsManager.appSettings.hudStyle != .off else { return }
        let panel = ensurePanel()
        let size = NSSize(width: TahoeStyleHUD.frameWidth, height: TahoeStyleHUD.frameHeight)
        let hv = NSHostingView(rootView: AnyView(
            TahoeStyleHUD(sliderFraction: 0, mute: false, deviceName: "", onSliderChange: { _ in }, onHoverChange: { _ in })
        ))
        hv.frame = NSRect(origin: .zero, size: size)
        let glass = NSGlassEffectView()
        glass.cornerRadius = TahoeStyleHUD.cornerRadius
        glass.style = .clear
        glass.frame = NSRect(origin: .zero, size: size)
        glass.autoresizingMask = [.width, .height]
        hv.autoresizingMask = [.width, .height]
        glass.contentView = hv
        panel.contentView = glass
        hostingView = hv
        glassView = glass
        // Realize the window server window and the layer tree while invisible.
        panel.alphaValue = 0
        panel.setContentSize(size)
        panel.orderFrontRegardless()
        panel.displayIfNeeded()
        panel.orderOut(nil)
        panel.alphaValue = 1
    }

    /// Displays the HUD. Skipped when the foreground app is fullscreen or the popup is visible.
    func show(sliderFraction: Double, mute: Bool, deviceName: String) {
        showCallCount += 1
        showDidUpdatePanel = false

        // A repeat lands on a panel this controller already showed: the fullscreen verdict of the
        // first press stands (the window-list scan costs 1 ms, spikes of 10-20 ms).
        let alreadyShowing = panel?.isVisible == true
        guard !(alreadyShowing ? false : (isFullscreenProvider?() ?? isForegroundAppFullscreen())) else {
            logger.debug("Skipping HUD show: foreground app is fullscreen")
            return
        }
        guard !popupVisibility.isVisible else {
            logger.debug("Skipping HUD show: popup is visible")
            return
        }

        let style = settingsManager.appSettings.hudStyle
        guard style != .off else {
            logger.debug("Skipping HUD show: HUD style is off")
            return
        }
        let appearance = settingsManager.appSettings.appearance
        styleAtLastShow = style
        let panel = ensurePanel()
        // Refresh on every show so a preference change between invocations
        // takes effect immediately.
        panel.appearance = appearance.nsAppearance

        // Classic is click-through; Tahoe takes mouse events for drag + hover.
        panel.ignoresMouseEvents = (style == .classic)

        let scheme = appearance.swiftUIColorScheme
        let displayFraction = Float(max(0, min(1, sliderFraction)))
        // Synchronous and cheap: the bar starts moving in the frame this key lands in.
        levelModel.icon = deviceIconProvider?()
        levelModel.setTarget(mute ? 0 : Double(displayFraction))
        let root: AnyView
        let size: NSSize
        switch style {
        case .tahoe:
            root = AnyView(
                TahoeStyleHUD(
                    sliderFraction: displayFraction,
                    mute: mute,
                    deviceName: deviceName,
                    onSliderChange: { [weak self] newFraction in
                        self?.volumeWriter?(Double(newFraction))
                    },
                    onHoverChange: { [weak self] hovering in
                        self?.handleHoverChange(hovering)
                    },
                    level: levelModel
                )
                .preferredColorScheme(scheme)
                    .environment(\.locale, L10n.popup)
            )
            size = NSSize(width: TahoeStyleHUD.frameWidth, height: TahoeStyleHUD.frameHeight)
        case .classic, .off:
            root = AnyView(
                ClassicStyleHUD(sliderFraction: displayFraction, mute: mute, level: levelModel)
                    .preferredColorScheme(scheme)
                    .environment(\.locale, L10n.popup)
            )
            size = NSSize(width: 200, height: 200)
        }

        let hv: NSHostingView<AnyView>
        if let existing = hostingView {
            existing.rootView = root
            hv = existing
        } else {
            hv = NSHostingView(rootView: root)
            hostingView = hv
        }
        hv.frame = NSRect(origin: .zero, size: size)
        if style == .tahoe {
            let glass = glassView ?? {
                let view = NSGlassEffectView()
                view.cornerRadius = TahoeStyleHUD.cornerRadius
                view.style = .clear   // the see-through glass of the macOS 26 OSD
                glassView = view
                return view
            }()
            glass.frame = NSRect(origin: .zero, size: size)
            glass.autoresizingMask = [.width, .height]
            hv.autoresizingMask = [.width, .height]
            if glass.contentView !== hv { glass.contentView = hv }
            if panel.contentView !== glass { panel.contentView = glass }
        } else if panel.contentView !== hv {
            glassView?.contentView = nil
            panel.contentView = hv
        }
        showDidUpdatePanel = true

        let finalFrame = NSRect(origin: position(for: style, size: size), size: size)

        if panel.isVisible {
            cancelPendingFade(panel)
            // Repeats land on a visible panel: only a moved or shrunk-by-fade panel is
            // re-framed, so the grow-in in flight is not cut and the window is not re-ordered.
            if presentedFrame != finalFrame {
                reframeCount += 1
                // Through the animator with no duration: that also stops the fade-out's close-in
                // still in flight. A plain setFrame lost to it, and the panel settled at the
                // shrunk 277 × 61 under a full-width HUD (cut off at the right).
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0
                    panel.animator().setFrame(finalFrame, display: true)
                }
                presentedFrame = finalFrame
            }
        } else if style == .tahoe && !reduceMotionEnabled() {
            presentedFrame = finalFrame
            // macOS 27.2: the capsule opens 29 pt narrower and 6 pt shorter and grows down
            // from a top edge that stays put, fading in (Crisp's osd-notes timing).
            let start = NSRect(
                x: finalFrame.midX - (size.width - 29) / 2,
                y: finalFrame.maxY - (size.height - 6),
                width: size.width - 29,
                height: size.height - 6
            )
            panel.setFrame(start, display: false)
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.45
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0, 0.55, 0.25, 1)
                panel.animator().setFrame(finalFrame, display: true)
                panel.animator().alphaValue = 1.0
            }
        } else {
            presentedFrame = finalFrame
            panel.setFrame(finalFrame, display: false)
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            let duration = reduceMotionEnabled() ? 0.08 : 0.12
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = duration
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1.0
            }
        }

        scheduleHide(for: style)
        // Commit the pixels now: the key handler still has the device write and the pop to do,
        // and the runloop would only render the HUD after all of that.
        panel.displayIfNeeded()
        CATransaction.flush()
        postAccessibilityAnnouncement(panel: panel, sliderFraction: sliderFraction, mute: mute, deviceName: deviceName)
    }

    func showPerAppVolumeHUD(app: AudioApp, sliderFraction: Double) {
        presentPerApp(
            icon: app.icon,
            title: app.name,
            content: .volume(sliderFraction: max(0, min(1, sliderFraction)))
        )
    }

    func showPerAppMuteHUD(app: AudioApp, isMuted: Bool) {
        presentPerApp(
            icon: app.icon,
            title: app.name,
            content: .mute(isMuted: isMuted)
        )
    }

    func showPerAppNotControlledHUD(displayName: String?, bundleID: String?, icon: NSImage?) {
        let title = displayName?.nilIfEmpty
            ?? bundleID?.nilIfEmpty
            ?? l10n("BetterTune isn't controlling this app yet", L10n.popup)
        presentPerApp(
            icon: icon,
            title: title,
            content: .notControlled
        )
    }

    /// Hotkey-triggered per-app HUDs bypass the fullscreen guard because the user explicitly invoked them.
    private func presentPerApp(icon: NSImage?, title: String, content: PerAppHUDContent) {
        showCallCount += 1
        showDidUpdatePanel = false

        guard settingsManager.appSettings.hudStyle != .off else {
            logger.debug("Skipping per-app HUD: HUD style is off")
            return
        }
        guard !popupVisibility.isVisible else {
            logger.debug("Skipping per-app HUD: popup is visible")
            return
        }

        let appearance = settingsManager.appSettings.appearance
        styleAtLastShow = .tahoe
        let panel = ensurePanel()
        panel.appearance = appearance.nsAppearance
        panel.ignoresMouseEvents = true

        let scheme = appearance.swiftUIColorScheme
        let root = AnyView(
            PerAppHUD(icon: icon, title: title, content: content)
                .preferredColorScheme(scheme)
                    .environment(\.locale, L10n.popup)
        )
        let size = NSSize(width: TahoeStyleHUD.frameWidth, height: TahoeStyleHUD.frameHeight)

        if let existing = hostingView {
            existing.rootView = root
        } else {
            let hv = NSHostingView(rootView: root)
            hv.frame = NSRect(origin: .zero, size: size)
            panel.contentView = hv
            hostingView = hv
        }
        showDidUpdatePanel = true

        presentedFrame = nil
        panel.setContentSize(size)
        panel.setFrameOrigin(position(for: .tahoe, size: size))

        if panel.isVisible {
            cancelPendingFade(panel)
            panel.orderFrontRegardless()
        } else {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            let duration = reduceMotionEnabled() ? 0.08 : 0.12
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = duration
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1.0
            }
        }

        scheduleHide(for: .tahoe)
        postPerAppAccessibilityAnnouncement(panel: panel, title: title, content: content)
    }

    /// Called when the monitor swallows a keypress; used to detect if the native HUD still fired.
    func swallowObserved() {
        lastSwallowedKeyTime = DispatchTime.now()
        notifiedSinceSwallow = false
        suppressionRecoveryTask?.cancel()
        suppressionRecoveryTask = Task { @MainActor [weak self] in
            guard let delay = self?.suppressionRecoveryDelay else { return }
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, !self.notifiedSinceSwallow else { return }
            if self.mediaKeyStatus.suppressionDegraded {
                self.mediaKeyStatus.suppressionDegraded = false
                self.logger.info("Suppression recovered: no native handler within the window")
            }
        }
    }

    func hide() {
        hideTask?.cancel()
        hideTask = nil
        guard let panel, panel.isVisible else { return }
        let fadeToken = fadeState.beginHide()
        presentedFrame = nil
        let isGlassCapsule = glassView != nil && panel.contentView === glassView
        // Measured on BetterDisplay's HUD: opacity .93 → .12 in 5 frames, ~0.25 s, fastest first.
        let duration = reduceMotionEnabled() ? 0.08 : (isGlassCapsule ? 0.25 : 0.11)
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            if isGlassCapsule && !reduceMotionEnabled() {
                // macOS 27.2 closes in to 277 × 61 as it fades, top edge fixed.
                let frame = panel.frame
                let shrunk = NSRect(
                    x: frame.midX - frame.width * (277.0 / 308.0) / 2,
                    y: frame.maxY - frame.height * (61.0 / 66.0),
                    width: frame.width * (277.0 / 308.0),
                    height: frame.height * (61.0 / 66.0)
                )
                panel.animator().setFrame(shrunk, display: true)
            }
            panel.animator().alphaValue = 0.0
        }, completionHandler: {
            MainActor.assumeIsolated {
                if self.fadeState.shouldOrderOut(token: fadeToken) { panel.orderOut(nil) }
            }
        })
    }

    // MARK: - Position Math

    /// Tahoe: top-right. Classic: bottom-center. Under suppression-degraded,
    /// Tahoe shifts left so it doesn't overlap the native top-right HUD.
    static func computePosition(
        style: HUDStyle,
        size: NSSize,
        visibleFrame: NSRect,
        suppressionDegraded: Bool
    ) -> NSPoint {
        switch style {
        case .tahoe:
            if suppressionDegraded {
                let x = visibleFrame.minX + visibleFrame.width * 0.25 - size.width / 2
                let y = visibleFrame.maxY - size.height - 8
                return NSPoint(x: x, y: y)
            } else {
                // Where BetterDisplay's macOS 27 OSD sits, so the two overlap exactly:
                // 20 pt from the right edge, 11 pt below the menu bar.
                let x = visibleFrame.maxX - 20 - size.width
                let y = visibleFrame.maxY - size.height - 11
                return NSPoint(x: x, y: y)
            }
        case .classic, .off:
            let x = visibleFrame.midX - size.width / 2
            let y = visibleFrame.minY + 140
            return NSPoint(x: x, y: y)
        }
    }

    private func position(for style: HUDStyle, size: NSSize) -> NSPoint {
        let frame = frameProvider() ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        return Self.computePosition(
            style: style,
            size: size,
            visibleFrame: frame,
            suppressionDegraded: mediaKeyStatus.suppressionDegraded
        )
    }

    // MARK: - Panel construction

    private func ensurePanel() -> NSPanel {
        if let existing = panel { return existing }

        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 72),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .transient]
        p.hasShadow = false
        p.isOpaque = false
        p.backgroundColor = .clear
        p.ignoresMouseEvents = true
        // Needed for Tahoe hover/drag on a non-activating panel.
        p.acceptsMouseMovedEvents = true
        p.hidesOnDeactivate = false
        p.isMovable = false
        p.isReleasedWhenClosed = false
        // Initial appearance; refreshed on every show() so preference flips
        // between invocations propagate.
        p.appearance = settingsManager.appSettings.appearance.nsAppearance

        panel = p
        return p
    }

    private func scheduleHide(for style: HUDStyle) {
        hideTask?.cancel()
        let delay = hideDelay(for: style)
        hideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.hide()
        }
    }

    private func handleHoverChange(_ hovering: Bool) {
        if hovering {
            hideTask?.cancel()
            hideTask = nil
        } else {
            scheduleHide(for: styleAtLastShow)
        }
    }

    // MARK: - Accessibility

    private func postAccessibilityAnnouncement(panel: NSPanel, sliderFraction: Double, mute: Bool, deviceName: String) {
        let description = accessibilityDescription(sliderFraction: sliderFraction, mute: mute, deviceName: deviceName)
        NSAccessibility.post(
            element: panel,
            notification: .announcementRequested,
            userInfo: [
                .announcement: description,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue
            ]
        )
    }

    private func accessibilityDescription(sliderFraction: Double, mute: Bool, deviceName: String) -> String {
        let device = deviceName.isEmpty ? l10n("Unknown device", L10n.popup) : deviceName
        if mute { return l10n("\(device), muted", L10n.popup) }
        let clamped = max(0, min(1, sliderFraction))
        return l10n("\(device), volume \(Int((clamped * 100).rounded())) percent", L10n.popup)
    }

    private func postPerAppAccessibilityAnnouncement(panel: NSPanel, title: String, content: PerAppHUDContent) {
        let description: String
        switch content {
        case .volume(let sliderFraction):
            description = l10n("\(title), volume \(Int((sliderFraction * 100).rounded())) percent", L10n.popup)
        case .mute(let isMuted):
            description = isMuted ? l10n("\(title), muted", L10n.popup) : l10n("\(title), unmuted", L10n.popup)
        case .notControlled:
            description = l10n("\(title), not controlled by BetterTune", L10n.popup)
        }
        NSAccessibility.post(
            element: panel,
            notification: .announcementRequested,
            userInfo: [
                .announcement: description,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue
            ]
        )
    }

    private func reduceMotionEnabled() -> Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    // MARK: - Fullscreen guard

    private func isForegroundAppFullscreen() -> Bool {
        guard let frontmostApp = NSWorkspace.shared.frontmostApplication else { return false }
        let pid = frontmostApp.processIdentifier
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windowList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        guard let mainScreen = NSScreen.main else { return false }
        let screenFrame = mainScreen.frame
        for windowInfo in windowList {
            guard let ownerPID = windowInfo[kCGWindowOwnerPID as String] as? pid_t, ownerPID == pid,
                  let boundsDict = windowInfo[kCGWindowBounds as String] as? [String: Any],
                  let boundsRect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else {
                continue
            }
            if boundsRect.width >= screenFrame.width && boundsRect.height >= screenFrame.height {
                return true
            }
        }
        return false
    }

    // MARK: - Suppression-degraded detection

    private func subscribeToSettingsChangedNotification() {
        settingsChangedObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.sound.settingsChangedNotification"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleSettingsChangedNotification()
            }
        }
    }

    func handleSettingsChangedNotification() {
        guard let lastSwallow = lastSwallowedKeyTime else { return }
        let elapsed = DispatchTime.now().uptimeNanoseconds &- lastSwallow.uptimeNanoseconds
        let elapsedMs = elapsed / 1_000_000
        if elapsedMs <= 500 { notifiedSinceSwallow = true }
        if elapsedMs <= 500 && !mediaKeyStatus.suppressionDegraded {
            mediaKeyStatus.suppressionDegraded = true
            logger.warning("Suppression degraded: native sound handler fired within \(elapsedMs)ms of our swallow")
        }
    }
}

// MARK: - Per-app HUD content

private enum PerAppHUDContent {
    case volume(sliderFraction: Double)
    case mute(isMuted: Bool)
    case notControlled
}

private struct PerAppHUD: View {
    let icon: NSImage?
    let title: String
    let content: PerAppHUDContent

    private static let frameWidth: CGFloat = 300
    private static let frameHeight: CGFloat = 72
    private static let cornerRadius: CGFloat = 22
    private static let percentageWidth: CGFloat = 36
    private static let iconSize: CGFloat = 28
    private static let barHeight: CGFloat = 4

    private var subtitleText: String? {
        if case .notControlled = content { return l10n("Not controlled by BetterTune", L10n.popup) }
        return nil
    }

    private var displayLevel: Double {
        switch content {
        case .volume(let sliderFraction): return max(0, min(1, sliderFraction))
        case .mute(let isMuted): return isMuted ? 0 : 1
        case .notControlled: return 0
        }
    }

    private var displayedPercent: Int {
        Int((displayLevel * 100).rounded())
    }

    private var isMutedDisplay: Bool {
        switch content {
        case .mute(let isMuted): return isMuted
        case .volume: return displayedPercent == 0
        case .notControlled: return false
        }
    }

    private var waveIconName: String {
        switch displayedPercent {
        case 0:        return "speaker.fill"
        case 1...33:   return "speaker.wave.1.fill"
        case 34...66:  return "speaker.wave.2.fill"
        default:       return "speaker.wave.3.fill"
        }
    }

    private var percentageText: String {
        "\(displayedPercent)%"
    }

    private var accessibilityDescription: String {
        switch content {
        case .volume:
            return l10n("\(title), volume \(Int((displayLevel * 100).rounded())) percent", L10n.popup)
        case .mute(let isMuted):
            return isMuted ? l10n("\(title), muted", L10n.popup) : l10n("\(title), unmuted", L10n.popup)
        case .notControlled:
            return l10n("\(title), not controlled by BetterTune", L10n.popup)
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            iconView
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(TahoeStyleHUD.nameFont)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                trailingRow
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .padding(.bottom, 12)
        .frame(width: Self.frameWidth, height: Self.frameHeight)
        .background {
            RoundedRectangle(cornerRadius: Self.cornerRadius)
                .fill(.regularMaterial)
        }
        .overlay {
            RoundedRectangle(cornerRadius: Self.cornerRadius)
                .strokeBorder(DesignTokens.Colors.hudBorder, lineWidth: 1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityDescription)
    }

    @ViewBuilder
    private var iconView: some View {
        if let icon {
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .frame(width: Self.iconSize, height: Self.iconSize)
        } else {
            Image(systemName: "app.dashed")
                .font(.system(size: 20, weight: .regular))
                .foregroundStyle(DesignTokens.Colors.textSecondary)
                .frame(width: Self.iconSize, height: Self.iconSize)
        }
    }

    @ViewBuilder
    private var trailingRow: some View {
        switch content {
        case .volume:
            HStack(spacing: 8) {
                Image(systemName: isMutedDisplay ? "speaker.slash.fill" : waveIconName)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isMutedDisplay
                                     ? DesignTokens.Colors.mutedIndicator
                                     : DesignTokens.Colors.hudTileActive)
                    .frame(width: 18, height: 18, alignment: .center)

                progressBar
                    .opacity(isMutedDisplay ? 0.5 : 1.0)

                Text(percentageText)
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                    .frame(width: Self.percentageWidth, alignment: .trailing)
            }
        case .mute(let isMuted):
            HStack(spacing: 8) {
                Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isMuted
                                     ? DesignTokens.Colors.mutedIndicator
                                     : DesignTokens.Colors.hudTileActive)
                    .frame(width: 18, height: 18, alignment: .center)
                Text(isMuted ? "Muted" : "Unmuted")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                Spacer(minLength: 0)
            }
        case .notControlled:
            if let subtitleText {
                Text(subtitleText)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var progressBar: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(DesignTokens.Colors.textSecondary.opacity(0.25))
                    .frame(height: Self.barHeight)
                Capsule()
                    .fill(DesignTokens.Colors.hudTileActive)
                    .frame(width: geo.size.width * CGFloat(displayLevel), height: Self.barHeight)
            }
            .frame(maxHeight: .infinity)
        }
        .frame(height: Self.barHeight + 8)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

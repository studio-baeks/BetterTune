// FineTune/Audio/Keys/MediaKeyMonitor.swift
import AppKit
import AudioToolbox
import CoreGraphics
import os

/// View-layer collaborators MediaKeyMonitor drives. Abstracting them keeps the audio
/// layer free of concrete view types (HUDWindowController, MenuBarIconCoordinator);
/// the view layer supplies the conformances.
@MainActor
protocol MediaKeyHUDPresenting: AnyObject {
    func show(sliderFraction: Double, mute: Bool, deviceName: String)
    func swallowObserved()
}

@MainActor
protocol MediaKeyIconFlashing: AnyObject {
    func flashDevice()
}

/// Intercepts F10/F11/F12 via a `CGEventTap`, swallows them so the native HUD
/// does not double-fire, and drives the default output device.
@MainActor
final class MediaKeyMonitor {
    // MARK: - Collaborators

    private let decoder: any MediaKeyEventDecoding
    private let audioEngine: AudioEngine
    private let settingsManager: SettingsManager
    private let accessibility: any AccessibilityTrustProviding
    private let hudController: MediaKeyHUDPresenting
    private let popupVisibility: PopupVisibilityService
    private let mediaKeyStatus: MediaKeyStatus
    private let logger = Logger(subsystem: "com.studiobaeks.BetterTune", category: "MediaKeyMonitor")

    // MARK: - Tap state

    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    /// Second `.tapDisabledBy*` inside the watchdog window marks the feature offline.
    private var disableWatchdogTask: Task<Void, Never>?
    private(set) var watchdogOpen: Bool = false

    /// 80 ms floor between DDC-tier repeats — DDC write queues saturate at key-repeat rate.
    var lastDDCRepeatTime: DispatchTime?

    private var ghostTapProbeTask: Task<Void, Never>?

    /// CGEventTaps are per-session; wake leaves them enabled-but-inert.
    private var workspaceObservers: [NSObjectProtocol] = []

    var onRunLoopSourceRemoved: (() -> Void)?

    /// Optional coordinator notified on every volume/mute key event so the menu bar icon
    /// can flash the current device's transport symbol. Wired by FineTuneApp after init.
    var iconCoordinator: MediaKeyIconFlashing?

    /// Plays the system volume-feedback pop on volume key steps. Wired by FineTuneApp after init.
    var feedbackPlayer: VolumeFeedbackPlayer?

    init(
        decoder: any MediaKeyEventDecoding,
        audioEngine: AudioEngine,
        settingsManager: SettingsManager,
        accessibility: any AccessibilityTrustProviding,
        hudController: MediaKeyHUDPresenting,
        popupVisibility: PopupVisibilityService,
        mediaKeyStatus: MediaKeyStatus
    ) {
        self.decoder = decoder
        self.audioEngine = audioEngine
        self.settingsManager = settingsManager
        self.accessibility = accessibility
        self.hudController = hudController
        self.popupVisibility = popupVisibility
        self.mediaKeyStatus = mediaKeyStatus
        subscribeToWorkspaceLifecycle()
    }

    isolated deinit {
        // C callback holds an unretained pointer to self; runloop source must not outlive us.
        if let tap = tap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        let nc = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers { nc.removeObserver(observer) }
    }

    // MARK: - Lifecycle

    /// Idempotent. No-op unless media keys are enabled and Accessibility is trusted.
    func start() {
        guard tap == nil else { return }
        guard settingsManager.appSettings.mediaKeyControlEnabled else {
            logger.debug("Media key control disabled in settings; tap not installed")
            return
        }
        guard accessibility.isTrusted else {
            logger.info("Accessibility not trusted; tap not installed")
            return
        }

        // NX_SYSDEFINED = 14 (from <IOLLEvent.h>); CGEventType has no Swift case.
        let mask = CGEventMask(1 << 14)
        let userInfo = Unmanaged.passUnretained(self).toOpaque()

        guard let newTap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: mediaKeyTapCallback,
            userInfo: userInfo
        ) else {
            logger.error("CGEvent.tapCreate returned nil — media keys will not be intercepted")
            mediaKeyStatus.isOffline = true
            return
        }

        let source = CFMachPortCreateRunLoopSource(nil, newTap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: newTap, enable: true)

        self.tap = newTap
        self.runLoopSource = source
        self.mediaKeyStatus.isOffline = false
        logger.info("Media key tap installed")
    }

    /// Reconciles tap state against settings + Accessibility trust. Idempotent.
    func reconcile() {
        if settingsManager.appSettings.mediaKeyControlEnabled && accessibility.isTrusted {
            // Post-regrant taps can come up inert; arm a probe to surface that to the user.
            let wasOffline = (tap == nil)
            start()
            if wasOffline && tap != nil {
                armGhostTapProbe()
            }
        } else {
            cancelGhostTapProbe()
            stop()
        }
    }

    /// Retry button: a tap marked offline is still installed, so `reconcile()` would no-op.
    /// Tear it down and install a fresh one.
    func retry() {
        stop()
        start()
        if tap != nil { armGhostTapProbe() }
    }

    // MARK: - Workspace lifecycle (sleep/wake, session)

    /// Re-enable on wake/session-activate; disable on sleep/deactivate.
    private func subscribeToWorkspaceLifecycle() {
        let nc = NSWorkspace.shared.notificationCenter
        func add(_ name: Notification.Name, _ handler: @escaping @MainActor () -> Void) {
            let token = nc.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { handler() }
            }
            workspaceObservers.append(token)
        }
        add(NSWorkspace.didWakeNotification) { [weak self] in self?.handleWake() }
        add(NSWorkspace.sessionDidBecomeActiveNotification) { [weak self] in self?.handleWake() }
        add(NSWorkspace.willSleepNotification) { [weak self] in self?.handleSuspend() }
        add(NSWorkspace.sessionDidResignActiveNotification) { [weak self] in self?.handleSuspend() }
    }

    private func handleWake() {
        guard let tap else {
            reconcile()
            return
        }
        CGEvent.tapEnable(tap: tap, enable: true)
        logger.info("Media key tap re-enabled after wake / session activation")
        armGhostTapProbe()
    }

    private func handleSuspend() {
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        logger.info("Media key tap disabled for sleep / session resign")
    }

    // MARK: - Ghost-tap probe

    /// Checks `tapIsEnabled` ~1.5s after install; marks offline if the kernel dropped it.
    private func armGhostTapProbe() {
        cancelGhostTapProbe()
        ghostTapProbeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled, let self, let tap = self.tap else { return }
            if !CGEvent.tapIsEnabled(tap: tap) {
                self.logger.error("Ghost-tap probe: tap reports disabled after regrant/wake — marking offline")
                self.mediaKeyStatus.isOffline = true
            } else if self.mediaKeyStatus.isOffline {
                // Wake re-enabled the tap and the kernel confirms it: clear the stale card.
                self.mediaKeyStatus.isOffline = false
            }
            self.ghostTapProbeTask = nil
        }
    }

    private func cancelGhostTapProbe() {
        ghostTapProbeTask?.cancel()
        ghostTapProbeTask = nil
    }

    /// Tears down the tap + runloop source. Must be called before dealloc.
    func stop() {
        disableWatchdogTask?.cancel()
        disableWatchdogTask = nil
        watchdogOpen = false
        cancelGhostTapProbe()

        if let tap = tap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            onRunLoopSourceRemoved?()
        }
        tap = nil
        runLoopSource = nil
        logger.info("Media key tap removed")
    }

    // MARK: - Event handling

    /// Applies a decoded `MediaKeyEvent` to the engaged output group's master volume, or to the
    /// default output device when no group is engaged.
    func handle(_ event: MediaKeyEvent, shiftHeld: Bool = false, optionHeld: Bool = false) {
        // Volume keys: warm the pop's path before the HUD and the write, so it is ready by the pop.
        switch event {
        case .volumeUp, .volumeDown: feedbackPlayer?.prewarm(shiftHeld: shiftHeld, optionHeld: optionHeld)
        case .muteToggle: break
        }
        let playFeedback: (Float) -> Void = { gain in
            self.feedbackPlayer?.requestFeedback(
                gain: gain,
                shiftHeld: shiftHeld,
                optionHeld: optionHeld
            )
        }

        if case .group(_, let name) = currentTarget() {
            // BetterTune: a group's volume is its members' shared hardware volume.
            let engine = audioEngine
            handleCore(
                event: event,
                deviceID: AudioDeviceID(kAudioObjectUnknown),
                tier: engine.groupVolumeBackend,
                deviceName: name,
                currentVolume: engine.groupVolume,
                currentMute: engine.isGroupMuted,
                setVolume: { _, vol in engine.setGroupVolume(vol) },
                setMute: { _, mute in engine.setGroupMuted(mute) },
                playFeedback: playFeedback
            )
            return
        }

        let volumeMonitor = audioEngine.deviceVolumeMonitor
        let deviceID = volumeMonitor.defaultDeviceID
        guard deviceID.isValid else {
            logger.debug("Ignoring media key: no valid default output device")
            return
        }
        let tier = volumeMonitor.outputVolumeBackend(for: deviceID)
        let deviceName = audioEngine.deviceMonitor.outputDevices.first { $0.id == deviceID }?.name ?? ""
        handleCore(
            event: event,
            deviceID: deviceID,
            tier: tier,
            deviceName: deviceName,
            currentVolume: volumeMonitor.volumeForKeys(deviceID),
            currentMute: volumeMonitor.muteForKeys(deviceID),
            setVolume: { id, vol in volumeMonitor.setVolume(for: id, to: vol) },
            setMute:   { id, mute in volumeMonitor.setMute(for: id, to: mute) },
            playFeedback: playFeedback,
            readVolume: { id in volumeMonitor.volumeForKeys(id) }
        )
    }

    /// Current routing decision for the volume keys and the HUD slider.
    func currentTarget() -> MediaKeyTarget {
        MediaKeyRouting.target(
            isGroupEngaged: audioEngine.isOutputGroupEngaged,
            activeGroup: audioEngine.activeOutputGroup
        )
    }

    /// Applies a HUD slider drag (slider fraction in [0, 1]) to whatever the keys control, with
    /// the same mute edge rules as the keys.
    func applyHUDSlider(_ sliderFraction: Double) {
        let fraction = max(0, min(1, sliderFraction.isFinite ? sliderFraction : 0))
        switch currentTarget() {
        case .group:
            let engine = audioEngine
            let tier = engine.groupVolumeBackend
            if let mute = MediaKeyRouting.muteChange(currentMute: engine.isGroupMuted, sliderFraction: fraction) {
                engine.setGroupMuted(mute)
            }
            engine.setGroupVolume(VolumeMapping.systemGain(forSliderFraction: fraction, tier: tier))
            feedbackPlayer?.requestFeedback(
                gain: VolumeFeedback.gain(tier: tier, sliderFraction: fraction),
                source: .drag
            )
        case .device:
            let volumeMonitor = audioEngine.deviceVolumeMonitor
            let deviceID = volumeMonitor.defaultDeviceID
            guard deviceID.isValid else { return }
            let tier = volumeMonitor.outputVolumeBackend(for: deviceID)
            let currentMute = volumeMonitor.muteStates[deviceID] ?? false
            if let mute = MediaKeyRouting.muteChange(currentMute: currentMute, sliderFraction: fraction) {
                volumeMonitor.setMute(for: deviceID, to: mute)
            }
            volumeMonitor.setVolume(for: deviceID, to: VolumeMapping.systemGain(forSliderFraction: fraction, tier: tier))
            feedbackPlayer?.requestFeedback(
                gain: VolumeFeedback.gain(tier: tier, sliderFraction: fraction),
                source: .drag
            )
        }
    }

    /// `.ddc` tier coalesces repeats to an 80 ms floor; hardware/software pass them through.
    /// Mute repeats are dropped upstream. Stepping operates on slider-position; HUD receives
    /// the slider fraction so it always matches the popup device row.
    func handleCore(
        event: MediaKeyEvent,
        deviceID: AudioDeviceID,
        tier: VolumeControlTier,
        deviceName: String,
        currentVolume: Float,
        currentMute: Bool,
        setVolume: (AudioDeviceID, Float) -> Void,
        setMute: (AudioDeviceID, Bool) -> Void,
        playFeedback: (Float) -> Void = { _ in },
        readVolume: ((AudioDeviceID) -> Float)? = nil
    ) {
        // Software-tier unmute restores the saved volume, so the pre-unmute reading is stale.
        let restoredVolume: () -> Float = { readVolume?(deviceID) ?? currentVolume }
        let shouldShowHUD = !popupVisibility.isVisible
        let sliderDelta = settingsManager.appSettings.volumeHotkeyStep.sliderDelta
        let currentSlider = VolumeMapping.sliderFraction(forSystemGain: currentVolume, tier: tier)

        switch event {
        case .volumeUp(let isRepeat):
            if isRepeat && tier == .ddc && isDDCRepeatCoalesced() {
                logger.debug("DDC repeat coalesced")
                return
            }
            // Volume-up from muted unmutes (system HUD parity); step from the restored level.
            var baseSlider = currentSlider
            if currentMute {
                setMute(deviceID, false)
                baseSlider = VolumeMapping.sliderFraction(forSystemGain: restoredVolume(), tier: tier)
            }
            let nextSlider = min(1.0, baseSlider + sliderDelta)
            let newVolume = VolumeMapping.systemGain(forSliderFraction: nextSlider, tier: tier)
            // The HUD shows the requested value first; it never waits for the device write.
            if shouldShowHUD {
                hudController.show(sliderFraction: nextSlider, mute: false, deviceName: deviceName)
            }
            setVolume(deviceID, newVolume)
            playFeedback(VolumeFeedback.gain(tier: tier, sliderFraction: nextSlider))
            iconCoordinator?.flashDevice()

        case .volumeDown(let isRepeat):
            if isRepeat && tier == .ddc && isDDCRepeatCoalesced() {
                logger.debug("DDC repeat coalesced")
                return
            }
            let nextSlider = max(0, currentSlider - sliderDelta)
            let newVolume = VolumeMapping.systemGain(forSliderFraction: nextSlider, tier: tier)
            let willBeSilent = nextSlider <= 0.001
            if shouldShowHUD {
                hudController.show(sliderFraction: nextSlider, mute: willBeSilent, deviceName: deviceName)
            }
            // muted+audible → unmute; unmuted+silent → auto-mute (system HUD parity).
            if currentMute && !willBeSilent {
                setMute(deviceID, false)
            } else if !currentMute && willBeSilent {
                setMute(deviceID, true)
            }
            setVolume(deviceID, newVolume)
            playFeedback(VolumeFeedback.gain(tier: tier, sliderFraction: nextSlider))
            iconCoordinator?.flashDevice()

        case .muteToggle:
            let newMute = !currentMute
            setMute(deviceID, newMute)
            let hudSlider = newMute
                ? currentSlider
                : VolumeMapping.sliderFraction(forSystemGain: restoredVolume(), tier: tier)
            if shouldShowHUD {
                hudController.show(sliderFraction: hudSlider, mute: newMute, deviceName: deviceName)
            }
            iconCoordinator?.flashDevice()
        }
    }

    /// `true` if this repeat falls inside the 80 ms floor and should be dropped.
    private func isDDCRepeatCoalesced() -> Bool {
        let now = DispatchTime.now()
        if let last = lastDDCRepeatTime {
            let deltaNs = now.uptimeNanoseconds &- last.uptimeNanoseconds
            if deltaNs < 80 * 1_000_000 { return true }
        }
        lastDDCRepeatTime = now
        return false
    }

    // MARK: - Tap-disabled watchdog

    /// Kernel disabled the tap. One-shot re-enable; second disable inside 5s marks offline.
    func handleTapDisabled() {
        // Runtime Accessibility revocation — tear down and let the permission card surface.
        // `isOffline` stays false here; it's reserved for kernel-stall ("Retry") scenarios.
        if !accessibility.isTrusted {
            logger.warning("Tap disabled and Accessibility no longer trusted — stopping tap")
            disableWatchdogTask?.cancel()
            disableWatchdogTask = nil
            watchdogOpen = false
            stop()
            accessibility.refresh()
            return
        }

        logger.info("Tap disabled by kernel — attempting re-enable")

        if watchdogOpen {
            // Second disable inside the 5s window — feature is offline.
            logger.error("Second tap-disable inside watchdog window; marking media keys offline")
            mediaKeyStatus.isOffline = true
            disableWatchdogTask?.cancel()
            disableWatchdogTask = nil
            watchdogOpen = false
            return
        }

        watchdogOpen = true
        disableWatchdogTask?.cancel()
        disableWatchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.watchdogOpen = false
            self?.disableWatchdogTask = nil
        }

        if let tap = tap {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
    }

    // MARK: - Callback bridge

    /// Returns `true` if the caller should swallow the event.
    fileprivate func processSystemDefined(_ cgEvent: CGEvent) -> Bool {
        // Pass through if disabled mid-race; never silently eat another app's media keys.
        guard settingsManager.appSettings.mediaKeyControlEnabled else { return false }
        guard let nsEvent = NSEvent(cgEvent: cgEvent) else { return false }
        // Subtype 8 is the media-key channel; aux-button / brightness are pass-through.
        guard nsEvent.subtype.rawValue == 8 else { return false }
        let data1 = nsEvent.data1
        guard let mediaEvent = decoder.decode(data1: data1) else { return false }

        hudController.swallowObserved()
        handle(
            mediaEvent,
            shiftHeld: cgEvent.flags.contains(.maskShift),
            optionHeld: cgEvent.flags.contains(.maskAlternate)
        )
        return true
    }
}

// MARK: - CGEventTap C callback

// Tap installs on `CFRunLoopGetMain()` so this runs on main; `assumeIsolated`
// preserves ordering against the next event (a Task-hop would reorder).
private let mediaKeyTapCallback: CGEventTapCallBack = { _, type, event, userInfo in
    guard let userInfo = userInfo else {
        return Unmanaged.passUnretained(event)
    }
    let monitor = Unmanaged<MediaKeyMonitor>.fromOpaque(userInfo).takeUnretainedValue()

    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        MainActor.assumeIsolated {
            monitor.handleTapDisabled()
        }
        return nil
    }

    // NX_SYSDEFINED = 14; no Swift case in CGEventType.
    guard type.rawValue == 14 else {
        return Unmanaged.passUnretained(event)
    }

    // CGEvent is a CF type without Swift's Sendable conformance, so wrap it for
    // the synchronous hop into MainActor — assumeIsolated runs inline on the
    // current (main) thread, no real cross-actor send happens.
    struct EventBox: @unchecked Sendable { let event: CGEvent }
    let box = EventBox(event: event)
    let shouldSwallow = MainActor.assumeIsolated {
        monitor.processSystemDefined(box.event)
    }
    return shouldSwallow ? nil : Unmanaged.passUnretained(event)
}

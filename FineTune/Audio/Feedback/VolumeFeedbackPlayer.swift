// FineTune/Audio/Feedback/VolumeFeedbackPlayer.swift
import AppKit
import os

/// Decision logic for the volume-change feedback pop, separated from playback for testing.
enum VolumeFeedback {
    /// Shift alone inverts the system preference; Option+Shift follows it unchanged.
    static func shouldPlay(prefOn: Bool, shiftHeld: Bool, optionHeld: Bool) -> Bool {
        if shiftHeld && !optionHeld { return !prefOn }
        return prefOn
    }

    /// The pop bypasses FineTune's taps. Software-tier devices attenuate inside the taps,
    /// so the pop self-scales with the same mapping; hardware/DDC attenuate in the device.
    static func gain(tier: VolumeControlTier, sliderFraction: Double) -> Float {
        switch tier {
        case .hardware, .ddc:
            return 1.0
        case .software:
            return VolumeMapping.systemGain(forSliderFraction: sliderFraction, tier: .software)
        }
    }
}

extension VolumeFeedback {
    /// Where the pop plays.
    enum Route: Equatable {
        /// The mix bus: every group member (and the lanes' EQ and delay) gets it.
        case bus
        /// The legacy engine's group aggregate (see `GroupPopPlayer`).
        case group
        /// NSSound on the default output device; the only path left when no group or bus applies.
        case defaultDevice
    }

    /// BetterTune's own process is excluded from every tap, so NSSound reaches the default device
    /// only. With a live bus, or an engaged multi-device group whose members take system sounds,
    /// the pop is mixed into the group instead.
    static func route(busLive: Bool, groupMemberCount: Int, groupIncludesSystemSounds: Bool) -> Route {
        if busLive { return .bus }
        if groupMemberCount > 1, groupIncludesSystemSounds { return .group }
        return .defaultDevice
    }
}

/// How the engine plays the pop on the bus or on the group.
@MainActor
protocol FeedbackPopOutput: AnyObject {
    var feedbackPopRoute: VolumeFeedback.Route { get }
    /// Enqueues `clip` on `route`. False when that path cannot take it (the caller falls back to
    /// the default device). `fallback` runs if the path fails after returning true.
    func playFeedbackPop(_ clip: PopClip, route: VolumeFeedback.Route, fallback: @escaping @MainActor () -> Void) -> Bool
    /// Gets `route` ready for a pop that is about to be requested (wakes the bus, builds the group
    /// aggregate). Plays nothing.
    func prewarmFeedbackPop(route: VolumeFeedback.Route)
}

extension FeedbackPopOutput {
    func prewarmFeedbackPop(route: VolumeFeedback.Route) {}
}

/// Plays the macOS volume-feedback pop, honoring the system "Play feedback when volume is
/// changed" preference: through the engine (bus or group) when one applies, else on the
/// default output device.
@MainActor
final class VolumeFeedbackPlayer {
    /// What asked for the pop. macOS pops on every volume-key repeat (~33 ms apart), so keys
    /// only drop doubled events; a HUD drag changes the volume per frame and keeps a wide gap.
    enum Source: Sendable {
        case key
        case drag

        var cooldown: TimeInterval {
            switch self {
            case .key: 0.02
            case .drag: 0.15
            }
        }
    }

    /// Min interval between pops from a HUD drag, so it can't machine-gun the sound.
    static let cooldown: TimeInterval = Source.drag.cooldown

    private static nonisolated let systemSoundPath =
        "/System/Library/LoginPlugins/BezelServices.loginPlugin/Contents/Resources/volume.aiff"
    // By path, not soundNamed: — cached soundNamed instances stop honoring the
    // playback device after long process uptime (Apple #12506583).
    private static nonisolated let fallbackSoundPath = "/System/Library/Sounds/Tink.aiff"

    private nonisolated let logger = Logger(subsystem: "com.studiobaeks.BetterTune", category: "VolumeFeedbackPlayer")

    private var lastPlay: TimeInterval = -.infinity

    /// Set by the app; nil means the default device only.
    weak var output: (any FeedbackPopOutput)?
    /// The pop decoded once (mono PCM), loaded off the main thread by `preload()`.
    var clip: PopClip?
    var isLoadingClip = false

    private let preferenceEnabled: () -> Bool
    /// Plays the pop on the default device. Runs on `queue`; tests replace it.
    private let defaultDevicePlayback: (@Sendable (Float) -> Void)?

    init(preferenceEnabled: @escaping () -> Bool = VolumeFeedbackPlayer.systemPreferenceEnabled,
         defaultDevicePlayback: (@Sendable (Float) -> Void)? = nil) {
        self.preferenceEnabled = preferenceEnabled
        self.defaultDevicePlayback = defaultDevicePlayback
    }

    /// Decodes the pop on `queue` so key presses never wait for file IO.
    func preload() {
        guard clip == nil, !isLoadingClip else { return }
        isLoadingClip = true
        queue.async {
            let loaded = PopClip.loadSystemPop()
            DispatchQueue.main.async { MainActor.assumeIsolated {
                self.clip = loaded
                self.isLoadingClip = false
            } }
        }
    }

    /// `play()` blocks ~10–40 ms — too long for the main thread at key-repeat and
    /// HUD-drag rates, so playback happens on a dedicated serial queue.
    /// `sound`/`loadAttempted` are confined to `queue` — that is the contract.
    nonisolated let queue = DispatchQueue(label: "com.studiobaeks.BetterTune.volume-feedback", qos: .userInitiated)
    private nonisolated(unsafe) var sound: NSSound?
    private nonisolated(unsafe) var loadAttempted = false

    func requestFeedback(gain: Float, shiftHeld: Bool = false, optionHeld: Bool = false, source: Source = .key) {
        guard VolumeFeedback.shouldPlay(
            prefOn: preferenceEnabled(),
            shiftHeld: shiftHeld,
            optionHeld: optionHeld
        ) else { return }
        guard passesCooldown(at: ProcessInfo.processInfo.systemUptime, source: source) else { return }

        // Bus and group lanes apply the devices' own (software) volume, so they get unity.
        // The route is worked out once: it reads the engine's group and device state.
        if let output, case let route = output.feedbackPopRoute, route != .defaultDevice {
            if let clip {
                if output.playFeedbackPop(clip, route: route, fallback: { [weak self] in self?.playOnDefaultDevice(gain: gain) }) { return }
            } else {
                preload()  // first pop of the session: not ready yet, so this one uses the default device
            }
        }
        playOnDefaultDevice(gain: gain)
    }

    /// A volume key just went down: get the group path ready so the pop that follows does not
    /// wait for it, and keep an already-built one alive while keys keep coming. No sound.
    func prewarm(shiftHeld: Bool = false, optionHeld: Bool = false) {
        guard let output, clip != nil,
              VolumeFeedback.shouldPlay(prefOn: preferenceEnabled(), shiftHeld: shiftHeld, optionHeld: optionHeld)
        else { return }
        let route = output.feedbackPopRoute
        if route != .defaultDevice { output.prewarmFeedbackPop(route: route) }
    }

    private func playOnDefaultDevice(gain: Float) {
        queue.async { [self] in
            if let defaultDevicePlayback { defaultDevicePlayback(gain) } else { playOnQueue(gain: gain) }
        }
    }

    /// Leading-edge gate. Visible for tests.
    func passesCooldown(at t: TimeInterval, source: Source = .drag) -> Bool {
        guard t - lastPlay >= source.cooldown else { return false }
        lastPlay = t
        return true
    }

    /// Live read of the System Settings toggle. Absent key = off.
    nonisolated static func systemPreferenceEnabled() -> Bool {
        CFPreferencesGetAppBooleanValue(
            "com.apple.sound.beep.feedback" as CFString, kCFPreferencesAnyApplication, nil
        )
    }

    private nonisolated func playOnQueue(gain: Float) {
        dispatchPrecondition(condition: .onQueue(queue))
        if !loadAttempted {
            loadAttempted = true
            sound = NSSound(contentsOfFile: Self.systemSoundPath, byReference: true)
                ?? NSSound(contentsOfFile: Self.fallbackSoundPath, byReference: true)
            if sound == nil {
                logger.info("No feedback sound available on this system; volume feedback disabled")
            }
        }
        guard let sound else { return }
        sound.stop()  // rewinds to 0; play() while playing would return false
        sound.volume = gain
        if !sound.play() {
            logger.debug("Feedback play() returned false — dropped")
        }
    }
}

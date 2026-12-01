// FineTune/Models/VolumeMapping.swift
import Foundation

/// Perceptual volume mapping for **per-app software gain** sliders only.
///
/// Per-app gain is a linear PCM amplitude multiplier (0.0–1.0). Without a curve,
/// slider movement at low volumes produces barely perceptible change while movement
/// at high volumes changes loudness drastically. The x² curve redistributes control
/// to the perceptually important low-gain region.
///
/// **Do NOT use for device hardware volume (DeviceRow, InputDeviceRow).**
/// CoreAudio's HAL scalar (kAudioHardwareServiceDeviceProperty_VirtualMainVolume)
/// is already audio-tapered by the driver — IOAudioLevelControl applies a dB curve
/// by default (see `setLinearScale()` in IOAudioLevelControl.h). Applying x² on top
/// creates a "double taper" that kills the bottom 10% of slider range.
///
/// Evidence: empirical measurement of built-in output shows scalar maps linearly to dB:
///   scalar 0.50 → -50 dB, scalar 0.10 → -90 dB (100 dB range, linear-in-dB taper).
///   Square-law on top: slider 10% → scalar 0.01 → -99 dB (effective silence).
///
/// References:
/// - IOAudioLevelControl.h `setLinearScale(bool)`: "FALSE instructs CoreAudio to apply
///   a curve, which is CoreAudio's default behavior."
/// - dr-lex.be/info-stuff/volumecontrols.html: x⁴ recommended for linear-amplitude
///   controls; unnecessary when the backend is already perceptually mapped.
/// - Microsoft "Audio-Tapered Volume Controls": Windows scalar volume is also pre-tapered;
///   applications should NOT apply additional curves on the scalar endpoint API.
/// - Discord perceptual (github.com/discord/perceptual): 50 dB exponential mapping for
///   linear PCM gain — similar purpose to our x² curve for per-app volume.
enum VolumeMapping {
    /// Convert per-app slider position to linear PCM gain using square-law curve.
    /// Slider 50% → gain 0.25 (−12 dB). Provides perceptual linearity for software gain.
    static func sliderToGain(_ slider: Double) -> Float {
        if slider <= 0 { return 0 }
        let t = min(slider, 1.0)
        return Float(t * t)
    }

    /// Convert linear PCM gain to per-app slider position using inverse square-law (sqrt).
    /// Gain 0.25 → slider 50%. Inverse of `sliderToGain`.
    static func gainToSlider(_ gain: Float) -> Double {
        if gain <= 0 { return 0 }
        return Double(sqrt(min(gain, 1.0)))
    }

    /// True when a locally held slider override no longer matches the gain the model reports,
    /// i.e. the gain was changed from somewhere else (keys, hotkeys, URL commands, resets).
    static func isOverrideStale(override: Double, gain: Float) -> Bool {
        abs(sliderToGain(override) - gain) > 1e-4
    }

    /// `.software` is linear PCM; `.hardware` / `.ddc` scalars are already audio-tapered
    /// by the driver/firmware (see the top-level docstring on this enum).
    static func sliderFraction(forSystemGain gain: Float, tier: VolumeControlTier) -> Double {
        switch tier {
        case .software:
            return gainToSlider(gain)
        case .hardware, .ddc:
            return Double(max(0, min(1, gain)))
        }
    }

    /// A typed percentage on an app row: the gain to set and whether it unmutes, like a
    /// slider move does.
    static func typedPercentage(_ percentage: Int, isMuted: Bool) -> (gain: Float, unmute: Bool) {
        (sliderToGain(Double(percentage) / 100.0), isMuted)
    }

    /// One keyboard step on a device volume, taken in slider space so a step moves the
    /// slider by `delta` on every tier (a raw-gain step would jump on `.software`).
    static func stepSystemGain(_ gain: Float, delta: Double, tier: VolumeControlTier) -> Float {
        let slider = sliderFraction(forSystemGain: gain, tier: tier)
        return systemGain(forSliderFraction: max(0, min(1, slider + delta)), tier: tier)
    }

    /// One keyboard step on an app-scale gain with the mute-edge semantics of the app rows:
    /// stepping up unmutes, stepping down to silence mutes, stepping down from mute to an
    /// audible level unmutes. `mute` is nil when mute should stay as it is.
    static func stepAppGain(
        currentGain: Float,
        currentMute: Bool,
        direction: Int,
        delta: Double
    ) -> (gain: Float, mute: Bool?) {
        let nextSlider = max(0.0, min(1.0, gainToSlider(currentGain) + delta))
        let willBeSilent = nextSlider <= 0.001
        var mute: Bool?
        if direction > 0 {
            if currentMute { mute = false }
        } else if currentMute && !willBeSilent {
            mute = false
        } else if !currentMute && willBeSilent {
            mute = true
        }
        return (sliderToGain(nextSlider), mute)
    }

    static func systemGain(forSliderFraction fraction: Double, tier: VolumeControlTier) -> Float {
        switch tier {
        case .software:
            return sliderToGain(fraction)
        case .hardware, .ddc:
            return Float(max(0, min(1, fraction)))
        }
    }
}

// FineTune/Audio/AutoEQ/AutoEQProcessor.swift
import Foundation
import Accelerate

/// RT-safe parametric EQ processor for AutoEQ headphone correction.
///
/// Subclass of `BiquadProcessor` — inherits delay buffer management, atomic setup swaps,
/// stereo biquad processing, and NaN safety. This class adds AutoEQ-specific profile
/// management and a preamp gain stage applied before the biquad cascade.
final class AutoEQProcessor: BiquadProcessor, @unchecked Sendable {

    /// Currently applied profile (needed for sample rate recalculation)
    private var _currentProfile: AutoEQProfile?

    /// Read-only access to current profile
    var currentProfile: AutoEQProfile? { _currentProfile }

    /// Whether to apply the profile's preamp (false = bypass preamp, rely on limiter)
    private var _preampEnabled: Bool = true

    /// The preamp choice currently applied (read by a successor processor built for a crossfade).
    var preampEnabled: Bool { _preampEnabled }

    /// Linear preamp gain currently applied to the signal.
    var appliedPreampGain: Float { _preampGain }

    /// Preamp gain in linear scale (RT-safe atomic read in process)
    private nonisolated(unsafe) var _preampGain: Float = 1.0

    /// Linear preamp gain currently in force (diagnostic/tests).
    var preampGain: Float { _preampGain }

    /// Preamp gain actually applied to the last rendered sample. Audio thread only.
    private nonisolated(unsafe) var _appliedGain: Float = 1.0

    /// Set once the audio thread has run this processor; until then a new preamp seeds the applied gain.
    private nonisolated(unsafe) var _hasRendered = false

    /// Frames over which a preamp change ramps (about 21 ms at 48 kHz).
    static let preampRampFrames = 1024

    /// Preamp target the current ramp heads for, and the frames it still needs. Audio thread only.
    private nonisolated(unsafe) var _rampTarget: Float = 1.0
    private nonisolated(unsafe) var _rampRemaining = 0

    /// Applied gain after the most recent buffer (tests).
    var appliedGainForTesting: Float { _appliedGain }

    /// Number of active filter sections (diagnostic)
    private nonisolated(unsafe) var _filterCount: UInt = 0

    init(sampleRate: Double) {
        super.init(
            sampleRate: sampleRate,
            maxSections: AutoEQProfile.maxFilters,
            category: "AutoEQProcessor"
        )
    }

    // MARK: - Profile Update

    /// Update the correction profile (call from main thread).
    /// Pass `nil` to disable correction.
    func updateProfile(_ profile: AutoEQProfile?) {
        dispatchPrecondition(condition: .onQueue(.main))
        _currentProfile = profile

        let validated = profile?.validated()
        guard let validated, !validated.filters.isEmpty else {
            // Disable: atomic writes
            setEnabled(false)
            _filterCount = 0
            _preampGain = 1.0
            swapSetup(nil)
            logger.info("AutoEQ disabled — \(profile == nil ? "nil profile" : "no valid filters after validation")")
            return
        }

        let filters = validated.filters
        let coefficients = BiquadMath.coefficientsForAutoEQFilters(
            filters, sampleRate: sampleRate,
            profileOptimizedRate: validated.optimizedSampleRate
        )

        guard let newSetup = coefficients.withUnsafeBufferPointer({ ptr in
            vDSP_biquad_CreateSetup(ptr.baseAddress!, vDSP_Length(filters.count))
        }) else {
            // Keep the previous profile active — don't break working audio
            logger.warning("vDSP_biquad_CreateSetup returned nil for \(filters.count) filters — skipping profile update")
            return
        }

        // Preamp: convert dB to linear gain (bypassed when preamp disabled — limiter handles peaks)
        let preampLinear = _preampEnabled ? powf(10.0, validated.preampDB / 20.0) : 1.0

        // Atomic state update + setup swap
        // A processor that has not rendered yet starts at its preamp instead of ramping from unity.
        if !_hasRendered { _appliedGain = preampLinear }
        _preampGain = preampLinear
        _filterCount = UInt(filters.count)
        // Coming out of bypass: clear stale filter state (applied by the audio thread).
        swapSetup(newSetup, resetState: !isEnabled)
        setEnabled(true)

        let preampStatus = self._preampEnabled ? "active" : "bypassed"
        logger.info("AutoEQ applied: \"\(validated.name)\" — \(filters.count) filters, preamp \(validated.preampDB, format: .fixed(precision: 1)) dB (\(preampStatus)), gain \(preampLinear, format: .fixed(precision: 3))x, rate \(self.sampleRate, format: .fixed(precision: 0)) Hz")

        // Note: Do NOT reset delay buffers here - the filter naturally adapts to new
        // coefficients using existing state, producing smooth transitions without clicks.
    }

    // MARK: - Preamp Mode

    /// Toggle profile preamp on/off. When off, relies on downstream limiter for peak control.
    func setPreampEnabled(_ enabled: Bool) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard enabled != _preampEnabled else { return }
        _preampEnabled = enabled
        logger.info("AutoEQ preamp \(enabled ? "enabled" : "bypassed (limiter-only)")")
        // Re-apply current profile to update the preamp gain atomically
        if let profile = _currentProfile {
            updateProfile(profile)
        }
    }

    /// Copies the preamp flag and profile of `other` (crossfade secondary). The flag goes first,
    /// so the profile is applied with the right preamp.
    func adoptSettings(from other: AutoEQProcessor?) {
        setPreampEnabled(other?.preampEnabled ?? true)
        if let profile = other?.currentProfile { updateProfile(profile) }
    }

    // MARK: - BiquadProcessor Overrides

    override func recomputeCoefficients() -> (coefficients: [Double], sectionCount: Int)? {
        guard let profile = _currentProfile?.validated(), !profile.filters.isEmpty else { return nil }
        let coefficients = BiquadMath.coefficientsForAutoEQFilters(
            profile.filters, sampleRate: sampleRate,
            profileOptimizedRate: profile.optimizedSampleRate
        )
        return (coefficients, profile.filters.count)
    }

    /// Bypassed audio is at unity, so the next ramp starts from 1.0.
    override func bypassed() {
        _hasRendered = true
        _appliedGain = 1.0
    }

    /// Apply preamp gain before the biquad cascade (RT-safe). A change ramps linearly over
    /// `preampRampFrames` instead of stepping within one buffer.
    override func preProcess(output: UnsafeMutablePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }
        _hasRendered = true
        let target = _preampGain
        let current = _appliedGain

        if current == target {
            if target != 1.0 {
                var gain = target
                vDSP_vsmul(output, 1, &gain, output, 1, vDSP_Length(frameCount * 2))
            }
            return
        }

        // A new target restarts a fixed-length ramp; later buffers continue it until it lands.
        if target != _rampTarget {
            _rampTarget = target
            _rampRemaining = Self.preampRampFrames
        }
        let rampFrames = min(frameCount, _rampRemaining)
        var increment = (target - current) / Float(_rampRemaining)
        let end = rampFrames == _rampRemaining ? target : current + increment * Float(rampFrames)
        _rampRemaining -= rampFrames

        var start = current
        vDSP_vrampmul(output, 2, &start, &increment, output, 2, vDSP_Length(rampFrames))
        start = current
        vDSP_vrampmul(output.advanced(by: 1), 2, &start, &increment, output.advanced(by: 1), 2, vDSP_Length(rampFrames))

        if frameCount > rampFrames {
            var gain = end
            let tail = output.advanced(by: rampFrames * 2)
            vDSP_vsmul(tail, 1, &gain, tail, 1, vDSP_Length((frameCount - rampFrames) * 2))
        }
        _appliedGain = end
    }
}

// FineTune/Audio/EQ/BiquadProcessor.swift
import Foundation
import Accelerate
import Synchronization
import os

// vDSP_biquad_Setup is a C typedef of OpaquePointer; the Sendable conformance
// doesn't survive the typealias, so this wrapper carries the safety claim that
// the rt-safety.md "deferred destruction" pattern already documents: the 500ms
// delay before vDSP_biquad_DestroySetup exceeds worst-case audio buffer
// duration (4096 frames @ 44.1kHz ≈ 93ms), so the audio thread has moved past
// the old setup by the time the closure fires.
private struct BiquadSetupBox: @unchecked Sendable {
    let setup: vDSP_biquad_Setup
}

/// Base class for RT-safe biquad filter processors.
///
/// Manages delay buffers, atomic setup swaps, and the core stereo biquad processing loop.
/// Subclasses provide coefficient computation via `recomputeCoefficients()` and optional
/// pre-processing via `preProcess()`.
///
/// ## RT-Safety
/// `process()` runs on CoreAudio's HAL I/O thread. Everything it shares with the main
/// thread (setup pointer, enable flag, reset epoch) lives in `Atomic` values. Setup
/// updates use atomic pointer exchanges with deferred destruction (500ms grace period).
/// The delay buffers are only ever written by the audio thread (or at init/deinit): the
/// main thread asks for a clear by bumping a reset epoch that `process()` honours before
/// it touches the filter state, so a clear never races the cascade.
///
/// ## Subclasses
/// - `EQProcessor`: Per-app 10-band graphic EQ
/// - `AutoEQProcessor`: Per-device headphone correction
class BiquadProcessor: @unchecked Sendable, BiquadProcessable {

    let logger: Logger

    /// Current sample rate in Hz. Main thread only.
    private(set) var sampleRate: Double

    // MARK: - RT-Safe State

    /// Bit pattern of the current `vDSP_biquad_Setup` (0 = none). Exchanged atomically;
    /// the old setup is deferred-destroyed.
    private let _setupBits = Atomic<UInt>(0)

    /// Processing enable flag. Audio callback reads this atomically at entry.
    private let _enabled: Atomic<Bool>

    /// Bumped (main thread) to request a delay-buffer clear. The audio thread compares it
    /// with `_appliedResetEpoch` at the top of every callback.
    private let _resetEpoch = Atomic<UInt64>(0)

    /// Last epoch the audio thread honoured. Audio thread only.
    private nonisolated(unsafe) var _appliedResetEpoch: UInt64 = 0

    // MARK: - Pre-allocated Delay Buffers

    private let delayBufferL: UnsafeMutablePointer<Float>
    private let delayBufferR: UnsafeMutablePointer<Float>
    private let delayBufferSize: Int

    /// Whether biquad processing is active (RT-safe read).
    var isEnabled: Bool { _enabled.load(ordering: .acquiring) }

    /// Set the processing enable flag. Main thread only.
    func setEnabled(_ enabled: Bool) {
        _enabled.store(enabled, ordering: .releasing)
    }

    // MARK: - Init / Deinit

    /// - Parameters:
    ///   - sampleRate: Initial device sample rate in Hz.
    ///   - maxSections: Maximum number of biquad sections. Determines delay buffer size: `(2 * maxSections) + 2`.
    ///   - category: Logger category for this processor instance.
    ///   - initiallyEnabled: Whether processing starts enabled. Default `false`.
    init(sampleRate: Double, maxSections: Int, category: String, initiallyEnabled: Bool = false) {
        self.sampleRate = sampleRate
        self.logger = Logger(subsystem: "com.studiobaeks.BetterTune", category: category)
        self._enabled = Atomic<Bool>(initiallyEnabled)
        self.delayBufferSize = (2 * maxSections) + 2

        delayBufferL = .allocate(capacity: delayBufferSize)
        delayBufferL.initialize(repeating: 0, count: delayBufferSize)
        delayBufferR = .allocate(capacity: delayBufferSize)
        delayBufferR.initialize(repeating: 0, count: delayBufferSize)
    }

    deinit {
        let bits = _setupBits.load(ordering: .acquiring)
        if let setup = OpaquePointer(bitPattern: bits) {
            vDSP_biquad_DestroySetup(setup)
        }
        delayBufferL.deallocate()
        delayBufferR.deallocate()
    }

    // MARK: - Setup Management (main thread)

    /// Atomically swap the biquad setup, deferring destruction of the old one.
    ///
    /// The 500ms delay ensures the audio thread has moved on from the old setup.
    /// Worst-case audio buffer is 4096 frames @ 44.1kHz = 93ms, plus scheduling jitter.
    ///
    /// - Parameter resetState: Also clear the filter state. The clear is requested
    ///   *before* the new setup is published and the audio thread reads the setup
    ///   *before* the epoch, so any callback that sees the new setup also sees the
    ///   clear request, and the processor is never switched off in between.
    func swapSetup(_ newSetup: vDSP_biquad_Setup?, resetState: Bool = false) {
        if resetState { requestDelayReset() }
        let newBits = newSetup.map { UInt(bitPattern: $0) } ?? 0
        let oldBits = _setupBits.exchange(newBits, ordering: .sequentiallyConsistent)
        if let old = OpaquePointer(bitPattern: oldBits) {
            let box = BiquadSetupBox(setup: old)
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
                vDSP_biquad_DestroySetup(box.setup)
            }
        }
    }

    /// Ask the audio thread to clear the filter state before its next buffer.
    /// Never disables processing and never writes state from the calling thread.
    func requestDelayReset() {
        _resetEpoch.wrappingAdd(1, ordering: .sequentiallyConsistent)
    }

    /// Clear the filter state (applied by the audio thread at the start of its next callback).
    func resetDelayBuffers() {
        requestDelayReset()
    }

    /// Update sample rate and recompute coefficients.
    ///
    /// Calls `recomputeCoefficients()` to get new coefficients from the subclass,
    /// then swaps the setup and requests a state clear in one step. Processing stays
    /// enabled throughout, so there is no window where the signal bypasses the filter.
    func updateSampleRate(_ newRate: Double) {
        dispatchPrecondition(condition: .onQueue(.main))
        let oldRate = sampleRate
        guard newRate != sampleRate else { return }
        sampleRate = newRate

        guard let (coefficients, sectionCount) = recomputeCoefficients() else {
            // No state loaded — rate saved for future use
            return
        }

        let newSetup = coefficients.withUnsafeBufferPointer { ptr in
            vDSP_biquad_CreateSetup(ptr.baseAddress!, vDSP_Length(sectionCount))
        }

        guard let newSetup else {
            logger.warning("vDSP_biquad_CreateSetup returned nil at \(newRate, format: .fixed(precision: 0))Hz")
            return
        }

        swapSetup(newSetup, resetState: true)

        logger.info("Sample rate: \(oldRate, format: .fixed(precision: 0))Hz → \(newRate, format: .fixed(precision: 0))Hz")
    }

    // MARK: - Subclass Hooks

    /// Override to provide coefficients for the current state at the current sample rate.
    /// Called during `updateSampleRate()`. Return `nil` if no state is loaded.
    ///
    /// - Returns: Tuple of (flat coefficient array in vDSP format, number of biquad sections),
    ///   or `nil` to skip recomputation.
    func recomputeCoefficients() -> (coefficients: [Double], sectionCount: Int)? {
        return nil
    }

    /// Override to apply pre-processing before the biquad cascade (e.g. preamp gain).
    /// Called after input is copied to output, before biquad processing. **Must be RT-safe.**
    ///
    /// Default implementation is a no-op.
    func preProcess(output: UnsafeMutablePointer<Float>, frameCount: Int) {
        // No-op — subclasses override
    }

    /// Called on the audio thread when a buffer passes through unprocessed (bypassed or no
    /// setup). Override to drop audio-thread-only ramp state that would otherwise be stale
    /// when processing resumes. **Must be RT-safe.** Default is a no-op.
    func bypassed() {}

    // MARK: - Audio Processing (RT-safe)

    /// Process stereo interleaved audio. RT-safe: no allocations, locks, ObjC, or I/O.
    /// Can process in-place (input == output).
    ///
    /// - Parameters:
    ///   - input: Input buffer (stereo interleaved Float32).
    ///   - output: Output buffer (stereo interleaved Float32).
    ///   - frameCount: Number of stereo frames (total samples / 2).
    func process(input: UnsafePointer<Float>, output: UnsafeMutablePointer<Float>, frameCount: Int) {
        // Read order matters: setup first, then epoch (see `swapSetup(_:resetState:)`).
        let enabled = _enabled.load(ordering: .acquiring)
        let setupBits = _setupBits.load(ordering: .sequentiallyConsistent)
        let epoch = _resetEpoch.load(ordering: .sequentiallyConsistent)
        if epoch != _appliedResetEpoch {
            _appliedResetEpoch = epoch
            clearDelayBuffers()
        }

        // Bypass: copy input to output
        guard enabled, let setup = OpaquePointer(bitPattern: setupBits) else {
            bypassed()
            if input != UnsafePointer(output) {
                memcpy(output, input, frameCount * 2 * MemoryLayout<Float>.size)
            }
            return
        }

        // Copy input to output for in-place processing
        if input != UnsafePointer(output) {
            memcpy(output, input, frameCount * 2 * MemoryLayout<Float>.size)
        }

        // Subclass hook for pre-processing (e.g. preamp gain)
        preProcess(output: output, frameCount: frameCount)

        // Stereo biquad cascade: stride=2 for interleaved L/R data
        vDSP_biquad(setup, delayBufferL, output, 2, output, 2, vDSP_Length(frameCount))
        vDSP_biquad(setup, delayBufferR, output.advanced(by: 1), 2, output.advanced(by: 1), 2, vDSP_Length(frameCount))

        // Non-finite safety net. One vectorised sum over the whole buffer: any NaN or
        // +/-Inf anywhere makes the sum non-finite (Inf + -Inf = NaN), unlike a check of
        // the first sample, which misses a blow-up that starts mid-buffer. On a hit the
        // state is cleared so the filter cannot keep re-emitting the poison.
        var sum: Float = 0
        vDSP_sve(output, 1, &sum, vDSP_Length(frameCount * 2))
        if !sum.isFinite {
            clearDelayBuffers()
            memset(output, 0, frameCount * 2 * MemoryLayout<Float>.size)
        }
    }

    /// Copies the filter state of `other` into this processor (mix-bus state transplant,
    /// design 7.4). Call only while neither processor is rendering, or from `other`'s own
    /// audio thread while this one has not started. No-op when the section counts differ.
    final func copyFilterState(from other: BiquadProcessor) {
        guard other.delayBufferSize == delayBufferSize else { return }
        memcpy(delayBufferL, other.delayBufferL, delayBufferSize * MemoryLayout<Float>.size)
        memcpy(delayBufferR, other.delayBufferR, delayBufferSize * MemoryLayout<Float>.size)
        // A reset requested while this processor was being set up must not wipe the copy.
        _appliedResetEpoch = _resetEpoch.load(ordering: .sequentiallyConsistent)
    }

    /// Zero the filter state. Audio thread only (or when no audio thread can be running).
    private func clearDelayBuffers() {
        memset(delayBufferL, 0, delayBufferSize * MemoryLayout<Float>.size)
        memset(delayBufferR, 0, delayBufferSize * MemoryLayout<Float>.size)
    }
}

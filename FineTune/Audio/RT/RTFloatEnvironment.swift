// FineTune/Audio/RT/RTFloatEnvironment.swift
// BetterTune: flush-to-zero / denormals-are-zero for the IO thread entry.
import Foundation

/// Per-thread floating-point mode. HAL IO threads start with denormals enabled, which makes IIR
/// tails (biquads, reverbs) slow by 10-100x once signals decay. Call `enableFlushToZero()` once at
/// the top of the first callback on a thread (the setting is per thread, so it is not inherited).
nonisolated enum RTFloatEnvironment {
    /// Opaque saved state, for tests and for restoring a thread that is not owned by us.
    struct Saved: Sendable {
        fileprivate var control: UInt64
    }

    /// FPCR.FZ on arm64. Other architectures are not supported by this app and get a no-op.
    private static let fzBit: UInt64 = 1 << 24

    /// Turns on flush-to-zero (and denormals-are-zero where the CPU has the bit). Returns the
    /// previous state. Does not allocate.
    @discardableResult
    static func enableFlushToZero() -> Saved {
        #if arch(arm64)
        var env = fenv_t()
        fegetenv(&env)
        let old = env.__fpcr
        env.__fpcr = old | fzBit
        fesetenv(&env)
        return Saved(control: old)
        #else
        return Saved(control: 0)
        #endif
    }

    /// Idempotent per-thread entry for IO callbacks: enables flush-to-zero once, then costs one
    /// register read. The thread keeps the setting, so it is not restored.
    @inline(__always)
    static func ensureFlushToZero() {
        if !isFlushToZeroEnabled { enableFlushToZero() }
    }

    static func restore(_ saved: Saved) {
        #if arch(arm64)
        var env = fenv_t()
        fegetenv(&env)
        env.__fpcr = saved.control
        fesetenv(&env)
        #endif
    }

    /// True when the calling thread currently flushes denormals.
    static var isFlushToZeroEnabled: Bool {
        #if arch(arm64)
        var env = fenv_t()
        fegetenv(&env)
        return env.__fpcr & fzBit != 0
        #else
        return false
        #endif
    }
}

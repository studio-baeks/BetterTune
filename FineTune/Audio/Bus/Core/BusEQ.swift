// FineTune/Audio/Bus/Core/BusEQ.swift
// BetterTune: bus-native 10-band graphic EQ (strip and master). Parameters travel as a POD
// block through a TripleBuffer; filter state is plain memory so it can be transplanted.
import Foundation

/// Coefficients of the 10 peaking sections, ready for the audio thread (vDSP layout:
/// `[b0, b1, b2, a1, a2]` per section, `a0` normalised to 1).
nonisolated struct BusEQBlock: BitwiseCopyable, Sendable {
    static let sectionCount = EQSettings.bandCount
    static let coefficientCount = sectionCount * 5

    /// False for a disabled or flat curve; the audio thread then skips the cascade.
    var isActive: Bool
    var coefficients: InlineArray<50, Double>

    /// Flat, inactive block.
    static let off: BusEQBlock = {
        var c = InlineArray<50, Double>(repeating: 0)
        var s = 0
        while s < sectionCount { c[s * 5] = 1; s += 1 }
        return BusEQBlock(isActive: false, coefficients: c)
    }()

    init(isActive: Bool, coefficients: InlineArray<50, Double>) {
        self.isActive = isActive
        self.coefficients = coefficients
    }

    /// Main thread: computes coefficients for `settings` at `sampleRate`.
    init(settings: EQSettings, sampleRate: Double) {
        var block = Self.off
        guard settings.isEnabled, !settings.isFlat, sampleRate > 0 else {
            self = block
            return
        }
        let flat = BiquadMath.coefficientsForAllBands(gains: settings.clampedGains, sampleRate: sampleRate)
        if flat.count == Self.coefficientCount, flat.allSatisfy(\.isFinite) {
            var i = 0
            while i < Self.coefficientCount { block.coefficients[i] = flat[i]; i += 1 }
            block.isActive = true
        }
        self = block
    }
}

/// Audio-thread cascade of up to 10 transposed direct-form II sections, in place on
/// interleaved stereo. All memory is allocated once in `init`.
nonisolated final class BusEQ: @unchecked Sendable {
    private let coefficients: UnsafeMutablePointer<Double>
    /// Per section: z1L, z2L, z1R, z2R.
    private let state: UnsafeMutablePointer<Double>
    private var active = false
    private var identityMask: UInt16 = 0

    private static var sections: Int { BusEQBlock.sectionCount }

    init() {
        coefficients = .allocate(capacity: BusEQBlock.coefficientCount)
        coefficients.initialize(repeating: 0, count: BusEQBlock.coefficientCount)
        state = .allocate(capacity: BusEQBlock.sectionCount * 4)
        state.initialize(repeating: 0, count: BusEQBlock.sectionCount * 4)
        var s = 0
        while s < Self.sections { coefficients[s * 5] = 1; s += 1 }
        identityMask = UInt16((1 << Self.sections) - 1)
    }

    deinit {
        coefficients.deallocate()
        state.deallocate()
    }

    var isActive: Bool { active }

    /// Adopts a new coefficient block. State is kept while the EQ stays active (smooth
    /// transitions) and cleared when it becomes active again after being off.
    func adopt(_ block: UnsafePointer<BusEQBlock>) {
        var mask: UInt16 = 0
        var s = 0
        while s < Self.sections {
            let b0 = block.pointee.coefficients[s * 5]
            let rest = abs(block.pointee.coefficients[s * 5 + 1]) + abs(block.pointee.coefficients[s * 5 + 2])
                + abs(block.pointee.coefficients[s * 5 + 3]) + abs(block.pointee.coefficients[s * 5 + 4])
            if b0 == 1 && rest == 0 { mask |= UInt16(1) << UInt16(s) }
            var k = 0
            while k < 5 { coefficients[s * 5 + k] = block.pointee.coefficients[s * 5 + k]; k += 1 }
            s += 1
        }
        identityMask = mask
        let nowActive = block.pointee.isActive
        if nowActive && !active { clear() }
        active = nowActive
    }

    func clear() {
        memset(state, 0, Self.sections * 4 * MemoryLayout<Double>.size)
    }

    /// Copies only the delay lines (design 7.4); coefficients stay this EQ's own.
    func copyDelayLines(from other: BusEQ) {
        memcpy(state, other.state, Self.sections * 4 * MemoryLayout<Double>.size)
    }

    /// In place on interleaved stereo. Callers keep non-finite samples out of the input.
    func process(_ buffer: UnsafeMutablePointer<Float>, frames: Int) {
        guard active, frames > 0 else { return }
        var s = 0
        while s < Self.sections {
            if identityMask & (UInt16(1) << UInt16(s)) != 0 { s += 1; continue }
            let c = coefficients + s * 5
            let b0 = c[0], b1 = c[1], b2 = c[2], a1 = c[3], a2 = c[4]
            let z = state + s * 4
            var z1L = z[0], z2L = z[1], z1R = z[2], z2R = z[3]
            var i = 0
            while i < frames {
                let xL = Double(buffer[2 * i])
                let yL = b0 * xL + z1L
                z1L = b1 * xL - a1 * yL + z2L
                z2L = b2 * xL - a2 * yL
                buffer[2 * i] = Float(yL)
                let xR = Double(buffer[2 * i + 1])
                let yR = b0 * xR + z1R
                z1R = b1 * xR - a1 * yR + z2R
                z2R = b2 * xR - a2 * yR
                buffer[2 * i + 1] = Float(yR)
                i += 1
            }
            z[0] = z1L; z[1] = z2L; z[2] = z1R; z[3] = z2R
            s += 1
        }
        // Denormal-safe state: FTZ covers Float, but Double state needs an explicit floor.
        var k = 0
        let total = Self.sections * 4
        while k < total {
            if abs(state[k]) < 1e-30 { state[k] = 0 }
            k += 1
        }
    }
}

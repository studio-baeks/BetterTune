// FineTune/Audio/Bus/Core/BusMath.swift
// BetterTune: pure math shared by the bus DSP core (balance law, PDC, stereo-ize).
import Foundation

/// Balance law (design 4.2): unity at centre, cosine taper on the attenuated side.
///
/// Balance `b` runs from -1 (left) to +1 (right). Moving right attenuates the left channel
/// by `cos(b * pi / 2)` and leaves the right one at unity; moving left mirrors it. Full
/// deflection silences the far channel exactly.
nonisolated enum BusBalance {
    @inline(__always)
    static func gains(_ balance: Float) -> (left: Float, right: Float) {
        guard balance.isFinite else { return (1, 1) }
        let b = min(max(balance, -1), 1)
        if b == 0 { return (1, 1) }
        let taper = abs(b) >= 1 ? 0 : cosf(abs(b) * (Float.pi / 2))
        return b > 0 ? (taper, 1) : (1, taper)
    }
}

/// Plugin delay compensation (design 6.4).
///
/// Lanes are aligned by delaying the faster ones: `delay[l] = (max Ld) - Ld[l]`. A lane's
/// latency is the total latency of its device AU chain, bypassed units included (a bypassed
/// unit keeps its latency in the budget). The master chain latency is common to every lane
/// and never enters the per-lane term. App chains are never aligned against each other.
nonisolated enum PDCMath {
    /// Extra delay frames per lane, index-aligned with `laneLatencies`.
    static func laneCompensation(laneLatencies: [Int]) -> [Int] {
        let clean = laneLatencies.map { max(0, $0) }
        let longest = clean.max() ?? 0
        return clean.map { longest - $0 }
    }

    /// Latency a bus adds on top of the tap hop (design 6.4, UI IN-2), in frames:
    /// master chain + slowest lane chain + the slowest lane's user delay. `laneUserDelays`
    /// is index-aligned with `laneLatencies`.
    static func totalLatency(masterLatency: Int, laneLatencies: [Int], laneUserDelays: [Int]) -> Int {
        precondition(laneLatencies.count == laneUserDelays.count)
        let slowest = laneLatencies.map { max(0, $0) }.max() ?? 0
        var userDelayOfSlowest = 0
        for (index, latency) in laneLatencies.enumerated() where max(0, latency) == slowest {
            userDelayOfSlowest = max(userDelayOfSlowest, max(0, laneUserDelays[index]))
        }
        return max(0, masterLatency) + slowest + userDelayOfSlowest
    }
}

/// Collapses an interleaved N-channel tap buffer to stereo.
///
/// 1 channel feeds both sides; 2 channels pass through; more channels fold the even-indexed
/// channels into the left side and the odd-indexed ones into the right side (an average, so
/// a full-scale signal on every channel stays at full scale).
nonisolated enum BusStereoize {
    /// Writes `frames` stereo frames (interleaved) to `dst`.
    @inline(__always)
    static func fold(
        _ src: UnsafePointer<Float>, channels: Int, frames: Int, into dst: UnsafeMutablePointer<Float>
    ) {
        switch channels {
        case ..<1:
            memset(dst, 0, frames * 2 * MemoryLayout<Float>.size)
        case 1:
            var i = 0
            while i < frames { let v = src[i]; dst[2 * i] = v; dst[2 * i + 1] = v; i += 1 }
        case 2:
            memcpy(dst, src, frames * 2 * MemoryLayout<Float>.size)
        default:
            let evens = (channels + 1) / 2
            let odds = channels / 2
            let evenScale = 1 / Float(evens)
            let oddScale = 1 / Float(odds)
            var i = 0
            while i < frames {
                let base = i * channels
                var l: Float = 0
                var r: Float = 0
                var c = 0
                while c < channels {
                    if c & 1 == 0 { l += src[base + c] } else { r += src[base + c] }
                    c += 1
                }
                dst[2 * i] = l * evenScale
                dst[2 * i + 1] = r * oddScale
                i += 1
            }
        }
    }
}

nonisolated enum BusRamp {
    /// Snaps `value` onto `target` once the one-pole ramp (coefficient `k`) can no longer close
    /// the gap in Float (the step `(target - value) * k` drops below half an ulp), so a ramp
    /// always ends exactly on its target and a strip can be recognised as settled.
    @inline(__always)
    static func settle(_ value: Float, to target: Float, coefficient k: Float) -> Float {
        let stall = max(value.magnitude, target.magnitude).ulp / k
        return abs(value - target) < max(1e-5, stall) ? target : value
    }
}

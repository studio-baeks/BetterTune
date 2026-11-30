// FineTune/Audio/AU/AUPlanarBuffers.swift
// BetterTune: interleaved <-> planar stereo conversion for AU chains (design 9.2).
import Foundation

/// Conversion between the DSP core's interleaved stereo layout and the planar
/// (non-interleaved) layout Audio Units are configured for. Pure pointer loops: no
/// allocation, safe on the audio thread. Loops are written as `while` so unoptimised Debug
/// builds do not go through the generic Range iterator, which allocates.
enum AUPlanarBuffers {
    @inline(__always)
    static func deinterleave(_ interleaved: UnsafePointer<Float>,
                             left: UnsafeMutablePointer<Float>,
                             right: UnsafeMutablePointer<Float>,
                             frames: Int) {
        var i = 0
        while i < frames {
            left[i] = interleaved[2 * i]
            right[i] = interleaved[2 * i + 1]
            i += 1
        }
    }

    @inline(__always)
    static func interleave(left: UnsafePointer<Float>,
                           right: UnsafePointer<Float>,
                           into interleaved: UnsafeMutablePointer<Float>,
                           frames: Int) {
        var i = 0
        while i < frames {
            interleaved[2 * i] = left[i]
            interleaved[2 * i + 1] = right[i]
            i += 1
        }
    }
}

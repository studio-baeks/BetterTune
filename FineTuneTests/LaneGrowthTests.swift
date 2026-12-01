// A lane rebuilt with a larger delay ring must continue the signal, not restart silent.

import Testing
import Foundation
@testable import FineTune

@Suite("Lane delay growth")
@MainActor
struct LaneGrowthTests {
    private static let rate: Double = 48_000

    private func run(_ lane: LaneProcessor, value: Float, frames: Int) -> [Float] {
        let input = [Float](repeating: value, count: frames * 2)
        var out = [Float](repeating: 0, count: frames * 2)
        input.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                lane.process(source: src.baseAddress!, frameCount: frames, output: dst.baseAddress!, outputChannels: 2, left: 0, right: 1)
            }
        }
        return out
    }

    @Test("the grown lane keeps playing right after the swap when state is transplanted")
    func grownLaneContinues() {
        let old = LaneProcessor(deviceUID: "a", sampleRate: Self.rate, settings: .neutral, maxDelayMs: 250, maxFrames: 256)
        for _ in 0..<64 { _ = run(old, value: 0.5, frames: 256) }

        var wanted = LaneSettings.neutral
        wanted.delayMs = 300
        let grown = LaneProcessor(deviceUID: "a", sampleRate: Self.rate, settings: wanted, maxDelayMs: 550, maxFrames: 256)
        grown.transplant(from: old)
        let out = run(grown, value: 0.5, frames: 256)

        #expect(out.contains { abs($0) > 0.1 }, "the first block after the swap must not be silent")
    }

    @Test("a cold grown lane is silent for the whole delay (what the transplant avoids)")
    func coldLaneIsSilent() {
        var wanted = LaneSettings.neutral
        wanted.delayMs = 300
        let cold = LaneProcessor(deviceUID: "a", sampleRate: Self.rate, settings: wanted, maxDelayMs: 550, maxFrames: 256)
        let out = run(cold, value: 0.5, frames: 256)
        #expect(!out.contains { abs($0) > 0.1 })
    }
}

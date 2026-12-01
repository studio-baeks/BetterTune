// FineTuneTests/LoudnessRobustnessTests.swift
// Legacy loudness equalizer: non-finite input and long-run accumulator accuracy.
import Foundation
import Testing
@testable import FineTune

@Suite("Loudness robustness")
struct LoudnessRobustnessTests {
    @Test("a non-finite input sample does not poison the equalizer")
    func nonFiniteInput() {
        for bad in [Float.nan, Float.infinity, -Float.infinity] {
            for channels in [2, 3] {
                var settings = LoudnessEqualizerSettings()
                settings.enabled = true
                let eq = LoudnessEqualizer(settings: settings, sampleRate: 48_000)
                func block(_ frames: Int, poison: Bool) -> [Float] {
                    var input = (0..<frames * channels).map { 0.1 * sinf(Float($0 / channels) * 0.05) }
                    if poison { input[10 * channels] = bad }
                    var out = [Float](repeating: 0, count: input.count)
                    input.withUnsafeBufferPointer { i in
                        out.withUnsafeMutableBufferPointer { o in
                            eq.process(input: i.baseAddress!, output: o.baseAddress!, frameCount: frames, channelCount: channels)
                        }
                    }
                    return out
                }
                _ = block(48_000, poison: false)
                _ = block(512, poison: true)
                let clean = block(48_000, poison: false)
                #expect(clean.allSatisfy { $0.isFinite }, "\(bad) with \(channels) channels")
                #expect(clean.contains { $0 != 0 })
            }
        }
    }

    @Test("float rounding in the running sum does not raise the silence floor")
    func noDriftAfterLongRun() {
        var settings = LoudnessEqualizerSettings()
        settings.analysisWindowMs = 30
        settings.analysisHopMs = 15
        let detector = LoudnessDetector(settings: settings, sampleRate: 48_000)
        var state: UInt32 = 12_345
        for _ in 0..<4_000_000 {
            state = state &* 1_664_525 &+ 1_013_904_223
            let v = (Float(state >> 8) / Float(1 << 24)) * 2 - 1
            _ = detector.ingest(weightedSample: v)
        }
        var last: Float = 0
        for _ in 0..<(720 * 400) { if let l = detector.ingest(weightedSample: 0) { last = l } }
        #expect(last < -100, "level after silence was \(last)")
    }
}

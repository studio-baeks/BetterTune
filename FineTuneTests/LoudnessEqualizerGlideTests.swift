// The leveler's applied gain must glide between analysis hops, not jump once per hop.

import Testing
import Foundation
@testable import FineTune

@Suite("LoudnessEqualizer gain glide")
struct LoudnessEqualizerGlideTests {
    private func squareBlock(amplitude: Float, frames: Int) -> [Float] {
        (0..<frames).flatMap { i -> [Float] in
            let v: Float = (i / 48) % 2 == 0 ? amplitude : -amplitude
            return [v, v]
        }
    }

    @Test("applied gain never steps by more than a sliver between neighbouring samples")
    func noGainSteps() {
        var settings = LoudnessEqualizerSettings()
        settings.enabled = true
        let leveler = LoudnessEqualizer(settings: settings, sampleRate: 48_000)

        var previous: Float?
        var largestStep: Float = 0
        func run(amplitude: Float, seconds: Double) {
            let frames = Int(48_000 * seconds)
            let input = squareBlock(amplitude: amplitude, frames: frames)
            var output = [Float](repeating: 0, count: input.count)
            input.withUnsafeBufferPointer { src in
                output.withUnsafeMutableBufferPointer { dst in
                    leveler.process(input: src.baseAddress!, output: dst.baseAddress!, frameCount: frames, channelCount: 2)
                }
            }
            for frame in 0..<frames {
                let gain = abs(output[frame * 2]) / amplitude
                if let previous { largestStep = max(largestStep, abs(gain - previous)) }
                previous = gain
            }
        }
        run(amplitude: 0.1, seconds: 3)
        run(amplitude: 0.9, seconds: 2)
        run(amplitude: 0.1, seconds: 3)

        #expect(largestStep < 0.01, "gain stepped by \(largestStep) between two samples")
    }
}

// FineTuneTests/DSPCorrectnessTests.swift
// ISO 226 exponent fix, loudness headroom, EQ flat-skip, non-finite guard, reset behaviour.

import Foundation
import Testing
@testable import FineTune

private func cascadeDB(_ coeffs: [Double], at frequency: Double, sampleRate: Double) -> Double {
    let w = 2.0 * Double.pi * frequency / sampleRate
    var magnitude = 1.0
    for offset in stride(from: 0, to: coeffs.count, by: 5) {
        let c = Array(coeffs[offset..<(offset + 5)])
        let nr = c[0] + c[1] * cos(w) + c[2] * cos(2 * w)
        let ni = -(c[1] * sin(w) + c[2] * sin(2 * w))
        let dr = 1.0 + c[3] * cos(w) + c[4] * cos(2 * w)
        let di = -(c[3] * sin(w) + c[4] * sin(2 * w))
        magnitude *= sqrt((nr * nr + ni * ni) / (dr * dr + di * di))
    }
    return 20.0 * log10(magnitude)
}

// MARK: - ISO 226

@Suite("ISO 226:2023 — threshold term exponent")
struct ISO226ThresholdExponentTests {

    /// Independent evaluation of Formula (1) with the threshold term raised to alpha_f.
    private func reference(phon: Double, index: Int) -> Double {
        let af = ISO226Contours.loudnessPerceptionExponents[index]
        let lu = ISO226Contours.transferMagnitudesDB[index]
        let tf = ISO226Contours.hearingThresholdsDB[index]
        let ar = 0.3, tr = 2.4, p0sq = 4e-10
        let inner = pow(p0sq, ar - af) * (pow(10, ar * phon / 10) - pow(10, ar * tr / 10))
            + pow(10, af * (tf + lu) / 10)
        return 10.0 / af * log10(inner) - lu
    }

    @Test("Contour uses alpha_f for the frequency's own threshold term",
          arguments: [20.0, 40.0, 60.0, 80.0, 90.0])
    func matchesAlphaFFormula(phon: Double) {
        let contour = ISO226Contours.contourSPL(atPhon: phon)
        for index in 0..<29 {
            #expect(abs(contour[index] - reference(phon: phon, index: index)) < 1e-9)
        }
    }

    @Test("Spot checks against the published ISO 226 contours (2003 edition, 2023 changes < 0.2 dB)")
    func publishedSpotChecks() {
        // 20 Hz, 100 Hz and 125 Hz values from the ISO 226:2003 tables.
        let c20 = ISO226Contours.contourSPL(atPhon: 20)
        let c40 = ISO226Contours.contourSPL(atPhon: 40)
        let c60 = ISO226Contours.contourSPL(atPhon: 60)
        #expect(abs(c20[0] - 89.58) < 0.2)
        #expect(abs(c40[0] - 99.85) < 0.2)
        #expect(abs(c60[0] - 109.51) < 0.2)
        #expect(abs(c40[8] - 60.59) < 0.3)   // 125 Hz
    }

    @Test("The alpha_r variant (FineTune PR #410) is distinguishable and rejected")
    func rejectsAlphaRVariant() {
        // With alpha_r in the threshold term the 20 Hz / 20 phon point is ~88.2 dB.
        let c20 = ISO226Contours.contourSPL(atPhon: 20)
        #expect(c20[0] > 89.0)
    }

    @Test("Contours rise monotonically with phon at every frequency")
    func monotonicInPhon() {
        var previous = ISO226Contours.contourSPL(atPhon: 20)
        for phon in stride(from: 25.0, through: 90.0, by: 5.0) {
            let current = ISO226Contours.contourSPL(atPhon: phon)
            for index in 0..<29 { #expect(current[index] > previous[index]) }
            previous = current
        }
    }
}

// MARK: - Loudness headroom

@Suite("LoudnessCompensator — automatic headroom")
struct LoudnessHeadroomTests {

    @Test("Realised response after the pre-gain never exceeds 0 dB",
          arguments: [44_100.0, 48_000.0, 96_000.0])
    func realisedGainNeverPositive(sampleRate: Double) {
        for volume in stride(from: Float(0.0), through: 1.0, by: 0.05) {
            let phon = ISO226Contours.estimatedPhon(fromSystemVolume: volume)
            let gains = LoudnessCompensator.fittedSectionGains(forPhon: phon, sampleRate: sampleRate)
            let headroom = Double(LoudnessCompensator.headroomDB(forSectionGains: gains, sampleRate: sampleRate))
            let coeffs = LoudnessCompensator.coefficientsForBands(gains: gains, sampleRate: sampleRate)

            var worst = -Double.infinity
            for index in 0..<4096 {
                let f = 2.0 * pow((sampleRate / 2.0 - 10.0) / 2.0, Double(index) / 4095.0)
                worst = max(worst, cascadeDB(coeffs, at: f, sampleRate: sampleRate) - headroom)
            }
            #expect(worst <= 1e-9, "volume \(volume) @ \(sampleRate): peak \(worst) dB above 0")
            #expect(headroom >= 0)
        }
    }

    @Test("A boosting curve gets a matching negative pre-gain; a cut-only curve gets none")
    func headroomMatchesBoost() {
        let boosted = LoudnessCompensator.fittedSectionGains(forPhon: 30, sampleRate: 48_000)
        let headroom = LoudnessCompensator.headroomDB(forSectionGains: boosted, sampleRate: 48_000)
        #expect(headroom > 3, "30 phon should boost the bass by several dB, headroom \(headroom)")

        let flat = LoudnessCompensator.headroomDB(forSectionGains: [0, 0, 0, 0], sampleRate: 48_000)
        #expect(flat == 0)
        let cut = LoudnessCompensator.headroomDB(forSectionGains: [-6, -3, -3, -6], sampleRate: 48_000)
        #expect(cut == 0)
    }

    @Test("updateForVolume sets the pre-gain and clears it at the reference level")
    func updateSetsPreGain() {
        let processor = LoudnessCompensator(sampleRate: 48_000)
        processor.updateForVolume(0.1)
        #expect(processor.isEnabled)
        #expect(processor.preGainDB < -3)
        processor.updateForVolume(1.0)
        #expect(!processor.isEnabled)
        #expect(processor.preGainDB == 0)
    }

    @Test("A sine at the strongest boost never comes out louder than it went in")
    func signalDoesNotExceedInput() {
        let processor = LoudnessCompensator(sampleRate: 48_000)
        processor.updateForVolume(0.05)
        let frames = 8192
        let input = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
        let output = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
        defer { input.deallocate(); output.deallocate() }

        for frequency in [30.0, 60.0, 120.0, 3200.0, 12_000.0] {
            var peak: Float = 0
            for block in 0..<4 {
                for i in 0..<frames {
                    let t = Double(block * frames + i)
                    let s = Float(0.5 * sin(2.0 * Double.pi * frequency * t / 48_000.0))
                    input[i * 2] = s; input[i * 2 + 1] = s
                }
                processor.process(input: input, output: output, frameCount: frames)
                if block >= 2 {
                    for i in 0..<(frames * 2) { peak = max(peak, abs(output[i])) }
                }
            }
            #expect(peak <= 0.5 * 1.01, "\(frequency) Hz peak \(peak) exceeds the input amplitude")
        }
    }
}

// MARK: - EQ flat-skip, non-finite guard, reset

@Suite("BiquadProcessor — flat skip, guard and reset")
struct BiquadProcessorRobustnessTests {

    private func makeBuffers(_ frames: Int) -> (UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>) {
        (.allocate(capacity: frames * 2), .allocate(capacity: frames * 2))
    }

    @Test("Flat curve is skipped even when enabled; any boost turns processing back on")
    func flatSkip() {
        let processor = EQProcessor(sampleRate: 48_000)
        #expect(!processor.isEnabled, "flat default EQ is skipped")

        var settings = EQSettings.flat
        settings.isEnabled = true
        processor.updateSettings(settings)
        #expect(!processor.isEnabled)

        settings.bandGains[3] = 4
        processor.updateSettings(settings)
        #expect(processor.isEnabled)

        settings.bandGains[3] = 0.004
        processor.updateSettings(settings)
        #expect(!processor.isEnabled, "sub-0.01 dB is treated as flat")

        settings.bandGains[3] = 4
        settings.isEnabled = false
        processor.updateSettings(settings)
        #expect(!processor.isEnabled, "disabled stays off")
    }

    @Test("Skipped flat EQ is a bit-exact passthrough")
    func flatPassthrough() {
        let processor = EQProcessor(sampleRate: 48_000)
        let frames = 256
        let (input, output) = makeBuffers(frames)
        defer { input.deallocate(); output.deallocate() }
        for i in 0..<(frames * 2) { input[i] = Float(sin(Double(i) * 0.3)) }
        processor.process(input: input, output: output, frameCount: frames)
        for i in 0..<(frames * 2) { #expect(output[i] == input[i]) }
    }

    @Test("Leaving the flat skip starts from clean filter state")
    func cleanStateAfterFlat() {
        let processor = EQProcessor(sampleRate: 48_000)
        var settings = EQSettings.flat
        settings.bandGains[5] = 12
        processor.updateSettings(settings)

        let frames = 1024
        let (input, output) = makeBuffers(frames)
        defer { input.deallocate(); output.deallocate() }
        for i in 0..<(frames * 2) { input[i] = Float(sin(Double(i / 2) * 0.13)) }
        processor.process(input: input, output: output, frameCount: frames)

        processor.updateSettings(.flat)
        processor.updateSettings(settings)

        for i in 0..<(frames * 2) { input[i] = 0 }
        processor.process(input: input, output: output, frameCount: frames)
        for i in 0..<(frames * 2) { #expect(output[i] == 0, "stale state leaked at sample \(i)") ; if output[i] != 0 { break } }
    }

    @Test("NaN or Inf anywhere in the buffer is caught and the state recovers")
    func nonFiniteAnywhere() {
        for poison in [Float.nan, Float.infinity, -Float.infinity] {
            for position in [0, 1, 300, 1022, 1023] {
                let processor = EQProcessor(sampleRate: 48_000)
                var settings = EQSettings.flat
                settings.bandGains[5] = 6
                processor.updateSettings(settings)

                let frames = 1024
                let (input, output) = makeBuffers(frames)
                defer { input.deallocate(); output.deallocate() }
                for i in 0..<(frames * 2) { input[i] = 0.25 }
                input[position * 2 + 1] = poison

                processor.process(input: input, output: output, frameCount: frames)
                var finite = true
                for i in 0..<(frames * 2) where !output[i].isFinite { finite = false; break }
                #expect(finite, "poison \(poison) at frame \(position) escaped")

                // Next clean buffer matches a pristine processor (state was reset).
                let fresh = EQProcessor(sampleRate: 48_000)
                fresh.updateSettings(settings)
                let (_, freshOut) = makeBuffers(frames)
                defer { freshOut.deallocate() }
                for i in 0..<(frames * 2) { input[i] = Float(sin(Double(i / 2) * 0.2)) * 0.25 }
                processor.process(input: input, output: output, frameCount: frames)
                fresh.process(input: input, output: freshOut, frameCount: frames)
                for i in 0..<(frames * 2) {
                    #expect(abs(output[i] - freshOut[i]) < 1e-6)
                    if abs(output[i] - freshOut[i]) >= 1e-6 { break }
                }
            }
        }
    }

    @MainActor
    @Test("Sample-rate update never bypasses the filter")
    func sampleRateUpdateStaysEnabled() {
        let processor = EQProcessor(sampleRate: 44_100)
        var settings = EQSettings.flat
        settings.bandGains[5] = 12
        processor.updateSettings(settings)
        #expect(processor.isEnabled)

        // A concurrent reader must never see the processor switched off.
        let observedOff = Atomic(false)
        let stop = Atomic(false)
        let reader = Thread {
            while !stop.get() { if !processor.isEnabled { observedOff.set(true) } }
        }
        reader.start()
        for rate in [48_000.0, 96_000.0, 44_100.0, 48_000.0, 88_200.0] {
            processor.updateSampleRate(rate)
            #expect(processor.isEnabled)
        }
        stop.set(true)
        #expect(!observedOff.get(), "isEnabled dipped during updateSampleRate")
    }

    @MainActor
    @Test("Sample-rate update clears filter state on the next buffer")
    func sampleRateUpdateResetsState() {
        let processor = EQProcessor(sampleRate: 44_100)
        var settings = EQSettings.flat
        settings.bandGains[5] = 12
        processor.updateSettings(settings)

        let frames = 1024
        let (input, output) = makeBuffers(frames)
        defer { input.deallocate(); output.deallocate() }
        for i in 0..<(frames * 2) { input[i] = Float(sin(Double(i / 2) * 0.13)) }
        processor.process(input: input, output: output, frameCount: frames)

        processor.updateSampleRate(48_000)
        for i in 0..<(frames * 2) { input[i] = 0 }
        processor.process(input: input, output: output, frameCount: frames)
        for i in 0..<(frames * 2) { #expect(output[i] == 0); if output[i] != 0 { break } }
    }
}

/// Minimal lock-free-ish flag for cross-thread test signalling.
private final class Atomic<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ v: T) { lock.lock(); value = v; lock.unlock() }
}

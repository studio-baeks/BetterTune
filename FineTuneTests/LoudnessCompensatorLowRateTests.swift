// FineTuneTests/LoudnessCompensatorLowRateTests.swift
// The loudness fit at sample rates where the 10 kHz high shelf is above Nyquist.
import Foundation
import Testing
@testable import FineTune

@Suite("LoudnessCompensator low sample rates")
struct LoudnessCompensatorLowRateTests {
    private func responseDB(_ coeffs: [Double], at frequency: Double, rate: Double) -> Double {
        let w = 2 * Double.pi * frequency / rate
        var mag = 1.0
        for o in stride(from: 0, to: coeffs.count, by: 5) {
            let c = Array(coeffs[o..<o + 5])
            let nr = c[0] + c[1] * cos(w) + c[2] * cos(2 * w), ni = -(c[1] * sin(w) + c[2] * sin(2 * w))
            let dr = 1 + c[3] * cos(w) + c[4] * cos(2 * w), di = -(c[3] * sin(w) + c[4] * sin(2 * w))
            mag *= sqrt((nr * nr + ni * ni) / (dr * dr + di * di))
        }
        return 20 * log10(mag)
    }

    private func rmsError(rate: Double, phon: Double, upTo limit: Double) -> (Double, [Float]) {
        let gains = LoudnessCompensator.fittedSectionGains(forPhon: phon, sampleRate: rate)
        let coeffs = LoudnessCompensator.coefficientsForBands(gains: gains, sampleRate: rate)
        let target = ISO226Contours.compensationGains(atPhon: phon)
        let freqs = stride(from: 20.0, through: limit, by: 20.0)
        var sum = 0.0, n = 0.0
        for f in freqs {
            let e = responseDB(coeffs, at: f, rate: rate) - ISO226Contours.interpolateCompensation(target, atFrequency: f)
            sum += e * e; n += 1
        }
        return ((sum / n).squareRoot(), gains)
    }

    @Test("a section above Nyquist gets no gain and the others still fit", arguments: [8_000.0, 16_000.0])
    func bypassedSectionIsIgnored(rate: Double) {
        let (error, gains) = rmsError(rate: rate, phon: 40, upTo: 6_000)
        #expect(gains[3] == 0)
        #expect(gains.allSatisfy { $0.isFinite })
        let (reference, _) = rmsError(rate: 48_000, phon: 40, upTo: 6_000)
        #expect(error < reference + 1.0, "error \(error) dB vs \(reference) dB at 48 kHz")
    }
}

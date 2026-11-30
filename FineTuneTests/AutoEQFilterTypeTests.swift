// FineTuneTests/AutoEQFilterTypeTests.swift
// Parser and coefficient tests for the EqualizerAPO filter types BetterTune supports.

import Foundation
import Testing
@testable import FineTune

/// Magnitude (dB) of a cascade of vDSP-format sections [b0, b1, b2, a1, a2] at `frequency`.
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

private func parse(_ text: String) -> AutoEQParser.ParseResult {
    AutoEQParser.parseDetailed(text: text, name: "T", source: .imported)
}

@Suite("AutoEQParser — filter types")
struct AutoEQParserFilterTypeTests {

    @Test("PK, PEQ, LS/HS with Q and LSC/HSC parse as before")
    func existingTypes() throws {
        let text = """
        Preamp: -6.2 dB
        Filter 1: ON PK Fc 100 Hz Gain -2.3 dB Q 1.41
        Filter 2: ON PEQ Fc 200 Hz Gain 1 dB Q 2
        Filter 3: ON LSC Fc 105 Hz Gain 7.0 dB Q 0.71
        Filter 4: ON HSC Fc 8000 Hz Gain -3 dB Q 0.7
        Filter 5: ON LS Fc 60 Hz Gain 2 dB Q 0.9
        Filter 6: ON HS Fc 9000 Hz Gain -1 dB Q 0.9
        """
        let result = parse(text)
        let profile = try #require(result.profile)
        #expect(result.issues.isEmpty)
        #expect(profile.preampDB == -6.2)
        #expect(profile.filters.map(\.type) == [.peaking, .peaking, .lowShelf, .highShelf, .lowShelf, .highShelf])
    }

    @Test("LP and HP without Q default to 1/sqrt2; LPQ and HPQ take the given Q")
    func lowAndHighPass() throws {
        let profile = try #require(parse("""
        Filter 1: ON LP Fc 12000 Hz
        Filter 2: ON HP Fc 30 Hz
        Filter 3: ON LPQ Fc 10000 Hz Q 1.2
        Filter 4: ON HPQ Fc 40 Hz Q 0.9
        """).profile)
        #expect(profile.filters.map(\.type) == [.lowPass, .highPass, .lowPass, .highPass])
        #expect(abs(profile.filters[0].q - 0.7071) < 1e-3)
        #expect(profile.filters[0].gainDB == 0)
        #expect(profile.filters[2].q == Double(Float(1.2)))
        #expect(profile.filters[3].q == Double(Float(0.9)))
    }

    @Test("LPQ without Q is reported, not silently dropped")
    func lpqNeedsQ() {
        let result = parse("""
        Filter 1: ON PK Fc 100 Hz Gain 1 dB Q 1
        Filter 2: ON LPQ Fc 10000 Hz
        """)
        #expect(result.profile?.filters.count == 1)
        #expect(result.issues.count == 1)
        #expect(result.issues[0].lineNumber == 2)
        #expect(result.issues[0].reason == "missing Q")
    }

    @Test("Notch and band-pass parse with and without Q")
    func notchAndBandPass() throws {
        let profile = try #require(parse("""
        Filter 1: ON NO Fc 1000 Hz Q 10
        Filter 2: ON NO Fc 2000 Hz
        Filter 3: ON BP Fc 500 Hz Q 2
        """).profile)
        #expect(profile.filters.map(\.type) == [.notch, .notch, .bandPass])
        #expect(profile.filters[0].q == 10)
        #expect(abs(profile.filters[1].q - 0.7071) < 1e-3)
    }

    @Test("LS/HS without Q are first-order shelves; LSC/HSC without Q use 1/sqrt2")
    func shelfSlopeForms() throws {
        let profile = try #require(parse("""
        Filter 1: ON LS Fc 100 Hz Gain 4 dB
        Filter 2: ON HS Fc 8000 Hz Gain -4 dB
        Filter 3: ON LSC Fc 100 Hz Gain 4 dB
        Filter 4: ON HSC Fc 8000 Hz Gain -4 dB
        """).profile)
        #expect(profile.filters.map(\.type) == [.lowShelfFirstOrder, .highShelfFirstOrder, .lowShelf, .highShelf])
        #expect(abs(profile.filters[2].q - 0.7071) < 1e-3)
    }

    @Test("BW Oct and BW Hz are converted to Q")
    func bandwidthForms() throws {
        let profile = try #require(parse("""
        Filter 1: ON PK Fc 1000 Hz Gain 3 dB BW Oct 1
        Filter 2: ON PK Fc 1000 Hz Gain 3 dB BW Hz 500
        """).profile)
        // 1 octave at 1 kHz is Q ~ 1.41; 500 Hz bandwidth is Q = 2.
        #expect(abs(profile.filters[0].q - 1.414) < 0.02)
        #expect(abs(profile.filters[1].q - 2.0) < 1e-6)
    }

    @Test("Up to 20 filters are kept; the rest are reported")
    func filterLimit() throws {
        let lines = (1...25).map { "Filter \($0): ON PK Fc \(100 + $0 * 10) Hz Gain 1 dB Q 1" }
        let result = parse(lines.joined(separator: "\n"))
        let profile = try #require(result.profile)
        #expect(AutoEQProfile.maxFilters == 20)
        #expect(profile.filters.count == 20)
        #expect(result.issues.count == 5)
        #expect(result.issues.allSatisfy { $0.reason.contains("limit") })
        #expect(result.issues[0].lineNumber == 21)
    }

    @Test("Disabled filters, comments and blank lines are not reported")
    func quietLines() {
        let result = parse("""
        # comment

        Filter 1: OFF PK Fc 100 Hz Gain 1 dB Q 1
        Filter 2: ON PK Fc 200 Hz Gain 1 dB Q 1
        """)
        #expect(result.profile?.filters.count == 1)
        #expect(result.issues.isEmpty)
        #expect(result.issueSummary() == nil)
    }

    @Test("Malformed and unsupported lines are reported with line numbers")
    func malformedLines() {
        let result = parse("""
        Filter 1: ON PK Fc abc Hz Gain 1 dB Q 1
        Filter 2: ON PK Fc 100 Hz Q 1
        Filter 3: ON PK Fc 100 Hz Gain 1 dB
        Filter 4: ON PK Fc -5 Hz Gain 1 dB Q 1
        Filter 5: ON PK Fc 100 Hz Gain 50 dB Q 1
        Filter 6: ON PK Fc 100 Hz Gain 1 dB Q 0
        Filter 7: ON PK Fc 100 Hz Gain nan dB Q 1
        Filter 8: ON AP Fc 100 Hz Q 1
        Filter 9: PK Fc 100 Hz Gain 1 dB Q 1
        Preamp: loud
        GraphicEQ: 100 1; 200 2
        Filter 10: ON PK Fc 1000 Hz Gain 2 dB Q 1
        """)
        #expect(result.profile?.filters.count == 1)
        #expect(result.issues.map(\.lineNumber) == [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11])
        #expect(result.issues[7].reason.contains("unsupported type"))
        #expect(result.issues[10].reason == "unsupported line")
        let summary = result.issueSummary()
        #expect(summary?.contains("line 1") == true)
        #expect(summary?.contains("+9 more") == true)
    }

    @Test("A file with no usable filters yields no profile but still explains why")
    func noUsableFilters() {
        let result = parse("Filter 1: ON AP Fc 100 Hz Q 1")
        #expect(result.profile == nil)
        #expect(result.issues.count == 1)
        #expect(AutoEQParser.parse(text: "", name: "x", source: .imported) == nil)
    }

    @Test("Preamp is clamped and a bad preamp keeps 0")
    func preamp() {
        #expect(parse("Preamp: -45 dB\nFilter 1: ON PK Fc 100 Hz Gain 1 dB Q 1").profile?.preampDB == -30)
        #expect(parse("Preamp: x dB\nFilter 1: ON PK Fc 100 Hz Gain 1 dB Q 1").profile?.preampDB == 0)
    }

    @Test("validated() keeps new filter types and up to 20 filters")
    func validatedKeepsTypes() {
        let filters = (0..<25).map { _ in
            AutoEQFilter(type: .notch, frequency: 1000, gainDB: 0, q: 5)
        }
        let profile = AutoEQProfile(id: "x", name: "x", source: .imported, preampDB: 0, filters: filters)
        #expect(profile.validated().filters.count == 20)
    }
}

@Suite("BiquadMath — LP/HP/BP/notch and first-order shelves")
struct BiquadMathNewTypeTests {
    let fs = 48_000.0

    @Test("Low-pass: 0 dB at DC side, -3 dB at Fc (Q 1/sqrt2), steep above")
    func lowPass() {
        let c = BiquadMath.lowPassCoefficients(frequency: 1000, q: 0.70710678, sampleRate: fs)
        #expect(abs(cascadeDB(c, at: 20, sampleRate: fs)) < 0.01)
        #expect(abs(cascadeDB(c, at: 1000, sampleRate: fs) + 3.01) < 0.05)
        #expect(cascadeDB(c, at: 10_000, sampleRate: fs) < -35)
    }

    @Test("High-pass mirrors low-pass")
    func highPass() {
        let c = BiquadMath.highPassCoefficients(frequency: 1000, q: 0.70710678, sampleRate: fs)
        #expect(abs(cascadeDB(c, at: 20_000, sampleRate: fs)) < 0.5)
        #expect(abs(cascadeDB(c, at: 1000, sampleRate: fs) + 3.01) < 0.05)
        #expect(cascadeDB(c, at: 100, sampleRate: fs) < -35)
    }

    @Test("Low-pass Q raises a resonance peak at Fc")
    func lowPassResonance() {
        let c = BiquadMath.lowPassCoefficients(frequency: 1000, q: 4, sampleRate: fs)
        #expect(abs(cascadeDB(c, at: 1000, sampleRate: fs) - 20.0 * log10(4.0)) < 0.2)
    }

    @Test("Notch removes Fc and leaves the rest alone")
    func notch() {
        let c = BiquadMath.notchCoefficients(frequency: 1000, q: 5, sampleRate: fs)
        #expect(cascadeDB(c, at: 1000, sampleRate: fs) < -60)
        #expect(abs(cascadeDB(c, at: 100, sampleRate: fs)) < 0.1)
        #expect(abs(cascadeDB(c, at: 10_000, sampleRate: fs)) < 0.3)
    }

    @Test("Band-pass peaks at 0 dB at Fc")
    func bandPass() {
        let c = BiquadMath.bandPassCoefficients(frequency: 1000, q: 2, sampleRate: fs)
        #expect(abs(cascadeDB(c, at: 1000, sampleRate: fs)) < 0.01)
        #expect(cascadeDB(c, at: 100, sampleRate: fs) < -15)
        #expect(cascadeDB(c, at: 10_000, sampleRate: fs) < -15)
    }

    @Test("First-order low shelf: full gain at DC, half the dB gain at Fc, unity at HF")
    func firstOrderLowShelf() {
        let c = BiquadMath.firstOrderLowShelfCoefficients(frequency: 1000, gainDB: 8, sampleRate: fs)
        #expect(abs(cascadeDB(c, at: 5, sampleRate: fs) - 8) < 0.05)
        #expect(abs(cascadeDB(c, at: 1000, sampleRate: fs) - 4) < 0.15)
        #expect(abs(cascadeDB(c, at: 20_000, sampleRate: fs)) < 0.8)
        #expect(c[2] == 0 && c[4] == 0)
    }

    @Test("First-order high shelf: unity at DC, half gain at Fc, full gain at HF")
    func firstOrderHighShelf() {
        let c = BiquadMath.firstOrderHighShelfCoefficients(frequency: 4000, gainDB: -6, sampleRate: fs)
        #expect(abs(cascadeDB(c, at: 5, sampleRate: fs)) < 0.05)
        #expect(abs(cascadeDB(c, at: 4000, sampleRate: fs) + 3) < 0.15)
        #expect(abs(cascadeDB(c, at: 23_500, sampleRate: fs) + 6) < 1.0)
    }

    @Test("coefficientsForAutoEQFilters produces one stable section per filter of every type")
    func everyTypeProducesSection() {
        let types: [AutoEQFilter.FilterType] = [
            .peaking, .lowShelf, .highShelf, .lowPass, .highPass, .bandPass, .notch,
            .lowShelfFirstOrder, .highShelfFirstOrder
        ]
        for rate in [44_100.0, 48_000.0, 96_000.0] {
            let filters = types.map { AutoEQFilter(type: $0, frequency: 1200, gainDB: 3, q: 0.9) }
            let coeffs = BiquadMath.coefficientsForAutoEQFilters(filters, sampleRate: rate)
            #expect(coeffs.count == types.count * 5)
            #expect(coeffs.allSatisfy { $0.isFinite })
            for index in 0..<types.count {
                let a1 = coeffs[index * 5 + 3], a2 = coeffs[index * 5 + 4]
                // Stability triangle for 1 + a1 z^-1 + a2 z^-2.
                #expect(abs(a2) < 1 && abs(a1) < 1 + a2, "type \(types[index]) at \(rate) Hz unstable")
            }
        }
    }

    @Test("Pre-warp keeps the response shape across sample rates for the new types")
    func preWarpKeepsShape() {
        let filters = [
            AutoEQFilter(type: .lowPass, frequency: 8000, gainDB: 0, q: 0.7071),
            AutoEQFilter(type: .notch, frequency: 3000, gainDB: 0, q: 4),
            AutoEQFilter(type: .highPass, frequency: 60, gainDB: 0, q: 0.7071),
        ]
        let at48 = BiquadMath.coefficientsForAutoEQFilters(filters, sampleRate: 48_000)
        let at441 = BiquadMath.coefficientsForAutoEQFilters(filters, sampleRate: 44_100, profileOptimizedRate: 48_000)
        for f in [100.0, 1000.0, 2900.0, 3100.0, 6000.0, 8000.0] {
            let a = cascadeDB(at48, at: f, sampleRate: 48_000)
            let b = cascadeDB(at441, at: f, sampleRate: 44_100)
            #expect(abs(a - b) < 1.0, "\(f) Hz: \(a) dB at 48k vs \(b) dB at 44.1k")
        }
    }

    @Test("A filter above Nyquist is bypassed, not unstable")
    func aboveNyquistBypassed() {
        let filters = [AutoEQFilter(type: .lowPass, frequency: 30_000, gainDB: 0, q: 0.7)]
        let coeffs = BiquadMath.coefficientsForAutoEQFilters(filters, sampleRate: 48_000, profileOptimizedRate: 48_000)
        #expect(coeffs == [1, 0, 0, 0, 0])
    }
}

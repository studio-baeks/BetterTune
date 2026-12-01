// FineTuneTests/DelayMathTests.swift
// BetterTune: delay stepping, rounding, distance, parsing and trim math (DL-1, DL-2, LN-1).

import Testing
import Foundation
@testable import FineTune

@Suite("DelayMath")
struct DelayMathTests {

    // MARK: Samples

    @Test("ms to samples rounds to the nearest sample")
    func samplesRounding() {
        #expect(DelayMath.samples(forMs: 1, sampleRate: 48_000) == 48)
        #expect(DelayMath.samples(forMs: 0.0104, sampleRate: 48_000) == 0)
        #expect(DelayMath.samples(forMs: 0.0105, sampleRate: 48_000) == 1)
        #expect(DelayMath.samples(forMs: 10, sampleRate: 44_100) == 441)
        #expect(DelayMath.samples(forMs: -5, sampleRate: 48_000) == 0)
        #expect(DelayMath.samples(forMs: .nan, sampleRate: 48_000) == 0)
        #expect(DelayMath.samples(forMs: 5, sampleRate: 0) == 0)
    }

    @Test("applied delay is a whole number of samples")
    func appliedDelay() {
        // 1 ms at 44.1 kHz is 44.1 samples: the lane plays 44.
        let applied = DelayMath.appliedMs(1, sampleRate: 44_100)
        #expect(abs(applied - 44.0 / 44_100 * 1000) < 1e-9)
        #expect(DelayMath.appliedMs(0, sampleRate: 48_000) == 0)
    }

    // MARK: Stepping

    @Test("default step is 0.1 ms and lands on the grid without float noise")
    func tenthStep() {
        #expect(DelayMath.stepped(0, direction: 1, size: .tenthMs, sampleRate: 48_000) == 0.1)
        #expect(DelayMath.stepped(0.3, direction: 1, size: .tenthMs, sampleRate: 48_000) == 0.4)
        #expect(DelayMath.stepped(0.3, direction: -1, size: .tenthMs, sampleRate: 48_000) == 0.2)
        #expect(DelayMath.stepped(0.7, direction: 1, size: .tenthMs, sampleRate: 48_000) == 0.8)
    }

    @Test("off-grid values move to the next grid point, not by a full step")
    func offGridStep() {
        #expect(DelayMath.stepped(12.34, direction: 1, size: .tenthMs, sampleRate: 48_000) == 12.4)
        #expect(DelayMath.stepped(12.34, direction: -1, size: .tenthMs, sampleRate: 48_000) == 12.3)
        #expect(DelayMath.stepped(12.34, direction: 1, size: .millisecond, sampleRate: 48_000) == 13)
        #expect(DelayMath.stepped(12.34, direction: -1, size: .millisecond, sampleRate: 48_000) == 12)
    }

    @Test("sample step moves exactly one sample")
    func sampleStep() {
        let up = DelayMath.stepped(1, direction: 1, size: .sample, sampleRate: 48_000)
        #expect(DelayMath.samples(forMs: up, sampleRate: 48_000) == 49)
        let down = DelayMath.stepped(1, direction: -1, size: .sample, sampleRate: 48_000)
        #expect(DelayMath.samples(forMs: down, sampleRate: 48_000) == 47)
        // 44.1 kHz: a sample is 22.68 µs.
        let step = DelayMath.stepped(0, direction: 1, size: .sample, sampleRate: 44_100)
        #expect(abs(step - 1000.0 / 44_100) < 1e-9)
    }

    @Test("stepping clamps to 0…1000 ms")
    func stepClamps() {
        #expect(DelayMath.stepped(0, direction: -1, size: .tenthMs, sampleRate: 48_000) == 0)
        #expect(DelayMath.stepped(0, direction: -1, size: .sample, sampleRate: 48_000) == 0)
        #expect(DelayMath.stepped(1000, direction: 1, size: .millisecond, sampleRate: 48_000) == 1000)
        #expect(DelayMath.stepped(999.95, direction: 1, size: .tenthMs, sampleRate: 48_000) == 1000)
        #expect(DelayMath.stepped(5, direction: 0, size: .tenthMs, sampleRate: 48_000) == 5)
    }

    @Test("modifier keys pick the step size, Option winning over Shift")
    func modifierMapping() {
        #expect(DelayStepSize.from(option: false, shift: false) == .tenthMs)
        #expect(DelayStepSize.from(option: true, shift: false) == .sample)
        #expect(DelayStepSize.from(option: false, shift: true) == .millisecond)
        #expect(DelayStepSize.from(option: true, shift: true) == .sample)
    }

    // MARK: Slider mapping

    @Test("slider mapping round-trips", arguments: [0.0, 0.1, 1.0, 10.0, 50.5, 123.4, 300.0, 1000.0])
    func sliderRoundTrip(ms: Double) {
        let position = DelayMath.sliderPosition(forMs: ms)
        #expect(position >= 0 && position <= 1)
        #expect(abs(DelayMath.ms(forSliderPosition: position) - ms) < 1e-6)
    }

    @Test("slider gives the low range most of the travel")
    func sliderResolution() {
        #expect(DelayMath.sliderPosition(forMs: 0) == 0)
        #expect(DelayMath.sliderPosition(forMs: 1000) == 1)
        #expect(DelayMath.sliderPosition(forMs: 1) > 0.09)
        #expect(DelayMath.sliderPosition(forMs: 300) < 0.7)
        var last = -1.0
        for step in 0...100 {
            let position = DelayMath.sliderPosition(forMs: Double(step) * 10)
            #expect(position > last)
            last = position
        }
    }

    @Test("slider output is snapped to 0.1 ms and clamped")
    func sliderSnap() {
        let ms = DelayMath.ms(forSliderPosition: 0.2345)
        #expect(abs(ms / 0.1 - (ms / 0.1).rounded()) < 1e-6)
        #expect(DelayMath.ms(forSliderPosition: -1) == 0)
        #expect(DelayMath.ms(forSliderPosition: 5) == 1000)
        #expect(DelayMath.ms(forSliderPosition: .nan) == 0)
    }

    // MARK: Scroll

    @Test("scroll notches move by the chosen step")
    func scrollSensitivity() {
        // A mouse notch is 10 scroll units.
        #expect(abs(DelayMath.scrollSensitivity(size: .tenthMs, sampleRate: 48_000) * 10 - 0.1) < 1e-9)
        #expect(abs(DelayMath.scrollSensitivity(size: .millisecond, sampleRate: 48_000) * 10 - 1) < 1e-9)
        #expect(abs(DelayMath.scrollSensitivity(size: .sample, sampleRate: 48_000) * 10 - 1000.0 / 48_000) < 1e-9)
    }

    // MARK: Distance

    @Test("1 ms is 34.3 cm")
    func distanceConversion() {
        #expect(abs(DelayMath.distanceCentimeters(forMs: 1) - 34.3) < 1e-9)
        #expect(abs(DelayMath.ms(forDistanceCentimeters: 343) - 10) < 1e-9)
        #expect(abs(DelayMath.ms(forDistanceCentimeters: DelayMath.distanceCentimeters(forMs: 7.7)) - 7.7) < 1e-9)
    }

    @Test("distance text switches units and precision")
    func distanceText() {
        #expect(DelayMath.distanceText(forMs: 0) == "0.0 cm")
        #expect(DelayMath.distanceText(forMs: 0.1) == "3.4 cm")
        #expect(DelayMath.distanceText(forMs: 1) == "34 cm")
        #expect(DelayMath.distanceText(forMs: 10) == "3.43 m")
        #expect(DelayMath.distanceText(forMs: 100) == "34.3 m")
        #expect(DelayMath.distanceText(forMs: 1000) == "343 m")
    }

    // MARK: Text

    @Test("field text has two decimals and clamps")
    func fieldText() {
        #expect(DelayMath.fieldText(forMs: 0) == "0.00")
        #expect(DelayMath.fieldText(forMs: 12.3456) == "12.35")
        #expect(DelayMath.fieldText(forMs: 5000) == "1000.00")
    }

    @Test("typed delays accept ms, distances and seconds", arguments: [
        ("12.5", 12.5), ("12.5 ms", 12.5), ("12,5ms", 12.5), (" 3 ", 3.0),
        ("343 cm", 10.0), ("3.43 m", 10.0), ("1 s", 1000.0), ("0", 0.0),
        ("5000", 1000.0),
    ])
    func parse(text: String, expected: Double) {
        let value = DelayMath.parseDelay(text)
        #expect(value != nil)
        #expect(abs((value ?? -1) - expected) < 1e-9)
    }

    @Test("unreadable or negative delays are rejected", arguments: ["", "abc", "-1", "ms", "1..2", "nan", "inf"])
    func parseRejects(text: String) {
        #expect(DelayMath.parseDelay(text) == nil)
    }

    // MARK: Trim

    @Test("trim snaps to 0.5 dB inside -24…+6")
    func trimSnap() {
        #expect(DelayMath.snappedTrim(0.26) == 0.5)
        #expect(DelayMath.snappedTrim(0.24) == 0)
        #expect(DelayMath.snappedTrim(-24.7) == -24)
        #expect(DelayMath.snappedTrim(7) == 6)
        #expect(DelayMath.snappedTrim(-3.2) == -3)
    }

    @Test("trim text and parsing")
    func trimText() {
        #expect(DelayMath.trimText(0) == "0.0")
        #expect(DelayMath.trimText(1.5) == "+1.5")
        #expect(DelayMath.trimText(-3) == "-3.0")
        #expect(DelayMath.parseTrim("-3.2 dB") == -3)
        #expect(DelayMath.parseTrim("+1.5") == 1.5)
        #expect(DelayMath.parseTrim("\u{2212}6") == -6)
        #expect(DelayMath.parseTrim("100") == 6)
        #expect(DelayMath.parseTrim("loud") == nil)
        #expect(DelayMath.parseTrim("") == nil)
    }
}

@Suite("DelayMath scroll accumulation")
struct DelayScrollAccumulationTests {
    @Test("ten notches accumulate against a live value")
    func accumulatesWithLiveValue() {
        var stored = 0.0
        for _ in 0..<10 {
            DelayMath.applyScroll(
                deltaY: 10, hasPreciseDeltas: false, isDirectionInverted: false, isMomentumTail: false,
                size: .tenthMs, sampleRate: 48_000,
                current: { stored }, set: { stored = $0 }
            )
        }
        #expect(abs(stored - 1.0) < 1e-9)
    }

    @Test("a stale snapshot only moves one step")
    func staleSnapshotStalls() {
        var stored = 0.0
        let snapshot = stored
        for _ in 0..<10 {
            DelayMath.applyScroll(
                deltaY: 10, hasPreciseDeltas: false, isDirectionInverted: false, isMomentumTail: false,
                size: .tenthMs, sampleRate: 48_000,
                current: { snapshot }, set: { stored = $0 }
            )
        }
        #expect(abs(stored - 0.1) < 1e-9)
    }
}

// FineTune/Views/Groups/DelayMath.swift
// BetterTune: pure math behind the delay and trim controls (DL-1, DL-2, LN-1).
import Foundation

/// How far one press of a delay stepper (or one keyboard/scroll notch) moves.
nonisolated enum DelayStepSize: Equatable, Sendable {
    /// 0.1 ms — the default.
    case tenthMs
    /// One sample at the current rate (Option).
    case sample
    /// 1 ms (Shift).
    case millisecond

    /// Option wins over Shift so fine adjustment is never accidentally coarse.
    static func from(option: Bool, shift: Bool) -> DelayStepSize {
        if option { return .sample }
        if shift { return .millisecond }
        return .tenthMs
    }
}

nonisolated enum DelayMath {
    static let minMs: Double = 0
    static let maxMs: Double = GroupMember.maxDelayMs
    /// Slider resolution.
    static let sliderStepMs: Double = 0.1
    /// Speed of sound at 20 °C: 1 ms = 34.3 cm.
    static let centimetersPerMs: Double = 34.3

    // MARK: Samples

    static func samples(forMs ms: Double, sampleRate: Double) -> Int {
        guard ms.isFinite, sampleRate.isFinite, sampleRate > 0 else { return 0 }
        return max(0, Int((ms / 1000 * sampleRate).rounded()))
    }

    static func ms(forSamples samples: Int, sampleRate: Double) -> Double {
        guard sampleRate.isFinite, sampleRate > 0 else { return 0 }
        return Double(samples) / sampleRate * 1000
    }

    /// The delay the lane actually applies: `ms` rounded to a whole number of samples.
    static func appliedMs(_ ms: Double, sampleRate: Double) -> Double {
        self.ms(forSamples: samples(forMs: ms, sampleRate: sampleRate), sampleRate: sampleRate)
    }

    static func clamp(_ ms: Double) -> Double {
        GroupMember.clampDelay(ms)
    }

    // MARK: Stepping

    /// Moves `ms` one step up (`direction > 0`) or down. Off-grid values first land on the
    /// next grid point in that direction, so a value typed as 12.34 steps to 12.4, not 12.44.
    static func stepped(_ ms: Double, direction: Int, size: DelayStepSize, sampleRate: Double) -> Double {
        guard direction != 0 else { return clamp(ms) }
        let sign = direction > 0 ? 1 : -1
        let next: Double
        switch size {
        case .tenthMs:
            next = gridStep(ms, grid: 0.1, sign: sign)
        case .millisecond:
            next = gridStep(ms, grid: 1, sign: sign)
        case .sample:
            let current = samples(forMs: ms, sampleRate: sampleRate)
            next = self.ms(forSamples: max(0, current + sign), sampleRate: sampleRate)
        }
        return clamp(next)
    }

    private static func gridStep(_ value: Double, grid: Double, sign: Int) -> Double {
        let position = value / grid
        let epsilon = 1e-6
        let target: Double
        if sign > 0 {
            target = floor(position + epsilon) + 1
        } else {
            target = ceil(position - epsilon) - 1
        }
        // Round away binary noise: 0.1 × 3 must come back as 0.3.
        return (target * grid * 1_000_000).rounded() / 1_000_000
    }

    /// Snaps to the 0.1 ms slider grid.
    static func snappedToSliderStep(_ ms: Double) -> Double {
        clamp((ms / sliderStepMs).rounded() * sliderStepMs)
    }

    // MARK: Slider mapping

    /// The slider covers 0…1000 ms but real alignment work happens below 50 ms, so the
    /// track is a cubic curve: the first tenth of the travel spans 0…1 ms and half of it
    /// reaches 125 ms, which keeps Bluetooth-sized delays (150–300 ms) within reach.
    static let sliderExponent: Double = 3

    static func sliderPosition(forMs ms: Double) -> Double {
        let t = clamp(ms) / maxMs
        return pow(t, 1 / sliderExponent)
    }

    static func ms(forSliderPosition position: Double) -> Double {
        guard position.isFinite else { return 0 }
        let t = min(max(position, 0), 1)
        return snappedToSliderStep(pow(t, sliderExponent) * maxMs)
    }

    // MARK: Scroll wheel

    /// Value change per scroll point for `ScrollWheelStep.apply` (mouse notches are
    /// `lineUnits` = 10 points, so a notch is one step of the chosen size).
    static func scrollSensitivity(size: DelayStepSize, sampleRate: Double) -> Double {
        switch size {
        case .tenthMs: 0.01
        case .millisecond: 0.1
        case .sample: sampleRate.isFinite && sampleRate > 0 ? 1000 / sampleRate / 10 : 0.002
        }
    }

    /// One scroll event applied to the delay. `current` is read live so repeated notches
    /// accumulate even when the caller's snapshot of the value is stale.
    static func applyScroll(
        deltaY: CGFloat,
        hasPreciseDeltas: Bool,
        isDirectionInverted: Bool,
        isMomentumTail: Bool,
        size: DelayStepSize,
        sampleRate: Double,
        current: () -> Double,
        set: (Double) -> Void
    ) {
        let old = current()
        var value = old
        ScrollWheelStep.apply(
            deltaY: deltaY,
            hasPreciseDeltas: hasPreciseDeltas,
            isDirectionInverted: isDirectionInverted,
            isMomentumTail: isMomentumTail,
            value: &value,
            sensitivity: scrollSensitivity(size: size, sampleRate: sampleRate),
            in: minMs...maxMs
        )
        let rounded = (value * 1000).rounded() / 1000
        if rounded != old { set(rounded) }
    }

    // MARK: Distance

    static func distanceCentimeters(forMs ms: Double) -> Double {
        guard ms.isFinite else { return 0 }
        return ms * centimetersPerMs
    }

    static func ms(forDistanceCentimeters cm: Double) -> Double {
        guard cm.isFinite else { return 0 }
        return cm / centimetersPerMs
    }

    /// "3.4 cm", "42 cm", "1.20 m", "343 m".
    static func distanceText(forMs ms: Double) -> String {
        let cm = abs(distanceCentimeters(forMs: ms))
        if cm < 10 { return String(format: "%.1f cm", cm) }
        if cm < 100 { return String(format: "%.0f cm", cm) }
        let m = cm / 100
        if m < 10 { return String(format: "%.2f m", m) }
        if m < 100 { return String(format: "%.1f m", m) }
        return String(format: "%.0f m", m)
    }

    // MARK: Text

    /// Delay as shown in the field: two decimals, no unit.
    static func fieldText(forMs ms: Double) -> String {
        String(format: "%.2f", clamp(ms))
    }

    /// Reads a typed delay. A bare number or an `ms` suffix is milliseconds; `cm` and `m`
    /// are distances converted at 34.3 cm/ms; `s` is seconds. Comma decimals are accepted.
    /// Returns nil for anything unreadable, otherwise a value clamped to 0…1000 ms.
    static func parseDelay(_ text: String) -> Double? {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        s = s.replacingOccurrences(of: ",", with: ".")
        guard !s.isEmpty else { return nil }

        var scale = 1.0
        var distanceCm = false
        for (suffix, factor, isDistance) in [("ms", 1.0, false), ("cm", 1.0, true), ("m", 100.0, true), ("s", 1000.0, false)] as [(String, Double, Bool)] {
            if s.hasSuffix(suffix) {
                s.removeLast(suffix.count)
                scale = factor
                distanceCm = isDistance
                break
            }
        }
        s = s.trimmingCharacters(in: .whitespaces)
        guard let value = Double(s), value.isFinite, value >= 0 else { return nil }
        let result = distanceCm ? ms(forDistanceCentimeters: value * scale) : value * scale
        return clamp(result)
    }

    // MARK: Trim

    static let trimStepDB: Float = 0.5

    static func snappedTrim(_ db: Float) -> Float {
        GroupMember.clampTrim((db / trimStepDB).rounded() * trimStepDB)
    }

    /// "+1.5", "-3.0", "0.0".
    static func trimText(_ db: Float) -> String {
        let value = GroupMember.clampTrim(db)
        if abs(value) < 0.05 { return "0.0" }
        return String(format: "%+.1f", value)
    }

    static func parseTrim(_ text: String) -> Float? {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        s = s.replacingOccurrences(of: ",", with: ".").replacingOccurrences(of: "\u{2212}", with: "-")
        if s.hasSuffix("db") { s.removeLast(2) }
        guard let value = Float(s.trimmingCharacters(in: .whitespaces)), value.isFinite else { return nil }
        return snappedTrim(value)
    }
}

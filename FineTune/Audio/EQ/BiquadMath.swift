import Foundation

/// Audio EQ Cookbook biquad coefficient calculations
/// Reference: Robert Bristow-Johnson's Audio EQ Cookbook
enum BiquadMath {
    /// Standard Q for graphic EQ (overlapping bands)
    static let graphicEQQ: Double = 1.4

    /// Compute peaking EQ biquad coefficients
    /// Returns [b0, b1, b2, a1, a2] normalized by a0 for vDSP_biquad
    static func peakingEQCoefficients(
        frequency: Double,
        gainDB: Float,
        q: Double,
        sampleRate: Double
    ) -> [Double] {
        let A = pow(10.0, Double(gainDB) / 40.0)
        let omega = 2.0 * .pi * frequency / sampleRate
        let sinW = sin(omega)
        let cosW = cos(omega)
        let alpha = sinW / (2.0 * q)

        let b0 = 1.0 + alpha * A
        let b1 = -2.0 * cosW
        let b2 = 1.0 - alpha * A
        let a0 = 1.0 + alpha / A
        let a1 = -2.0 * cosW
        let a2 = 1.0 - alpha / A

        // Normalize by a0 for vDSP_biquad format
        // vDSP difference equation: y[n] = b0*x[n] + b1*x[n-1] + b2*x[n-2] - a1*y[n-1] - a2*y[n-2]
        // Coefficients are passed as-is (vDSP internally subtracts a1/a2)
        return [
            b0 / a0,
            b1 / a0,
            b2 / a0,
            a1 / a0,
            a2 / a0
        ]
    }

    /// Compute low shelf biquad coefficients (RBJ cookbook)
    /// Returns [b0, b1, b2, a1, a2] normalized by a0 for vDSP_biquad
    static func lowShelfCoefficients(
        frequency: Double,
        gainDB: Float,
        q: Double,
        sampleRate: Double
    ) -> [Double] {
        let A = pow(10.0, Double(gainDB) / 40.0)
        let omega = 2.0 * .pi * frequency / sampleRate
        let sinW = sin(omega)
        let cosW = cos(omega)
        let alpha = sinW / (2.0 * q)
        let twoSqrtAAlpha = 2.0 * sqrt(A) * alpha

        let b0 = A * ((A + 1.0) - (A - 1.0) * cosW + twoSqrtAAlpha)
        let b1 = 2.0 * A * ((A - 1.0) - (A + 1.0) * cosW)
        let b2 = A * ((A + 1.0) - (A - 1.0) * cosW - twoSqrtAAlpha)
        let a0 = (A + 1.0) + (A - 1.0) * cosW + twoSqrtAAlpha
        let a1 = -2.0 * ((A - 1.0) + (A + 1.0) * cosW)
        let a2 = (A + 1.0) + (A - 1.0) * cosW - twoSqrtAAlpha

        return [b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0]
    }

    /// Compute high shelf biquad coefficients (RBJ cookbook)
    /// Returns [b0, b1, b2, a1, a2] normalized by a0 for vDSP_biquad
    static func highShelfCoefficients(
        frequency: Double,
        gainDB: Float,
        q: Double,
        sampleRate: Double
    ) -> [Double] {
        let A = pow(10.0, Double(gainDB) / 40.0)
        let omega = 2.0 * .pi * frequency / sampleRate
        let sinW = sin(omega)
        let cosW = cos(omega)
        let alpha = sinW / (2.0 * q)
        let twoSqrtAAlpha = 2.0 * sqrt(A) * alpha

        let b0 = A * ((A + 1.0) + (A - 1.0) * cosW + twoSqrtAAlpha)
        let b1 = -2.0 * A * ((A - 1.0) + (A + 1.0) * cosW)
        let b2 = A * ((A + 1.0) + (A - 1.0) * cosW - twoSqrtAAlpha)
        let a0 = (A + 1.0) - (A - 1.0) * cosW + twoSqrtAAlpha
        let a1 = 2.0 * ((A - 1.0) - (A + 1.0) * cosW)
        let a2 = (A + 1.0) - (A - 1.0) * cosW - twoSqrtAAlpha

        return [b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0]
    }

    /// Compute high-pass biquad coefficients (RBJ cookbook, 2nd-order Butterworth)
    /// Returns [b0, b1, b2, a1, a2] normalized by a0 for vDSP_biquad
    static func highPassCoefficients(
        frequency: Double,
        q: Double,
        sampleRate: Double
    ) -> [Double] {
        let omega = 2.0 * .pi * frequency / sampleRate
        let sinW = sin(omega)
        let cosW = cos(omega)
        let alpha = sinW / (2.0 * q)

        let b0 =  (1.0 + cosW) / 2.0
        let b1 = -(1.0 + cosW)
        let b2 =  (1.0 + cosW) / 2.0
        let a0 =  1.0 + alpha
        let a1 = -2.0 * cosW
        let a2 =  1.0 - alpha

        return [b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0]
    }

    /// Compute low-pass biquad coefficients (RBJ cookbook, 2nd-order)
    /// Returns [b0, b1, b2, a1, a2] normalized by a0 for vDSP_biquad
    static func lowPassCoefficients(
        frequency: Double,
        q: Double,
        sampleRate: Double
    ) -> [Double] {
        let omega = 2.0 * .pi * frequency / sampleRate
        let sinW = sin(omega)
        let cosW = cos(omega)
        let alpha = sinW / (2.0 * q)

        let b0 = (1.0 - cosW) / 2.0
        let b1 = 1.0 - cosW
        let b2 = (1.0 - cosW) / 2.0
        let a0 = 1.0 + alpha
        let a1 = -2.0 * cosW
        let a2 = 1.0 - alpha

        return [b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0]
    }

    /// Compute band-pass biquad coefficients (RBJ cookbook, constant 0 dB peak gain)
    /// Returns [b0, b1, b2, a1, a2] normalized by a0 for vDSP_biquad
    static func bandPassCoefficients(
        frequency: Double,
        q: Double,
        sampleRate: Double
    ) -> [Double] {
        let omega = 2.0 * .pi * frequency / sampleRate
        let sinW = sin(omega)
        let cosW = cos(omega)
        let alpha = sinW / (2.0 * q)

        let a0 = 1.0 + alpha
        return [alpha / a0, 0.0, -alpha / a0, (-2.0 * cosW) / a0, (1.0 - alpha) / a0]
    }

    /// Compute notch biquad coefficients (RBJ cookbook)
    /// Returns [b0, b1, b2, a1, a2] normalized by a0 for vDSP_biquad
    static func notchCoefficients(
        frequency: Double,
        q: Double,
        sampleRate: Double
    ) -> [Double] {
        let omega = 2.0 * .pi * frequency / sampleRate
        let sinW = sin(omega)
        let cosW = cos(omega)
        let alpha = sinW / (2.0 * q)

        let a0 = 1.0 + alpha
        let b1 = -2.0 * cosW
        return [1.0 / a0, b1 / a0, 1.0 / a0, b1 / a0, (1.0 - alpha) / a0]
    }

    /// First-order (6 dB/oct) low shelf. `frequency` is the shelf midpoint, where the
    /// response is half the shelf gain in dB (EqualizerAPO `LS` without Q).
    /// Returns [b0, b1, b2, a1, a2] with b2 = a2 = 0.
    static func firstOrderLowShelfCoefficients(
        frequency: Double,
        gainDB: Float,
        sampleRate: Double
    ) -> [Double] {
        let sqrtA = pow(10.0, Double(gainDB) / 40.0)
        let k = tan(.pi * frequency / sampleRate)
        let a0 = 1.0 + k / sqrtA
        return [
            (1.0 + sqrtA * k) / a0,
            (sqrtA * k - 1.0) / a0,
            0.0,
            (k / sqrtA - 1.0) / a0,
            0.0
        ]
    }

    /// First-order (6 dB/oct) high shelf, midpoint at `frequency`
    /// (EqualizerAPO `HS` without Q). Returns [b0, b1, b2, a1, a2] with b2 = a2 = 0.
    static func firstOrderHighShelfCoefficients(
        frequency: Double,
        gainDB: Float,
        sampleRate: Double
    ) -> [Double] {
        let sqrtA = pow(10.0, Double(gainDB) / 40.0)
        let k = tan(.pi * frequency / sampleRate)
        let a0 = 1.0 / sqrtA + k
        return [
            (sqrtA + k) / a0,
            (k - sqrtA) / a0,
            0.0,
            (k - 1.0 / sqrtA) / a0,
            0.0
        ]
    }

    /// Correct a filter frequency optimized at `sourceRate` for use at `targetRate`.
    /// Uses inverse bilinear transform (digital→analog) then forward (analog→digital).
    static func preWarpFrequency(
        _ freq: Double,
        from sourceRate: Double,
        to targetRate: Double
    ) -> Double {
        // Map from source digital domain to analog (undo source bilinear transform)
        let fAnalog = (sourceRate / .pi) * tan(.pi * freq / sourceRate)
        // Map from analog to target digital domain (apply target bilinear transform)
        return (targetRate / .pi) * atan(.pi * fAnalog / targetRate)
    }

    /// Compute coefficients for AutoEQ filters (peaking, shelves, LP/HP/BP/notch).
    /// Returns flat array of 5*N Doubles for vDSP_biquad_CreateSetup.
    ///
    /// - Parameters:
    ///   - filters: Filter parameters from an AutoEQ profile.
    ///   - sampleRate: Device's actual sample rate (Hz).
    ///   - profileOptimizedRate: Sample rate the profile was optimized for (Hz).
    ///     When different from `sampleRate`, filter frequencies are pre-warped to
    ///     compensate for the bilinear transform's frequency warping.
    static func coefficientsForAutoEQFilters(
        _ filters: [AutoEQFilter],
        sampleRate: Double,
        profileOptimizedRate: Double = 48000
    ) -> [Double] {
        var allCoeffs: [Double] = []
        allCoeffs.reserveCapacity(filters.count * 5)

        let needsPreWarp = abs(profileOptimizedRate - sampleRate) > 1.0

        for filter in filters {
            var frequency = filter.frequency

            // Pre-warp frequency if profile was optimized for a different sample rate
            if needsPreWarp {
                frequency = preWarpFrequency(frequency, from: profileOptimizedRate, to: sampleRate)
            }

            // Bypass invalid or above-Nyquist filters (pre-warp can produce
            // negative frequencies when the source filter is above its own Nyquist)
            if frequency <= 0 || frequency >= sampleRate / 2.0 {
                allCoeffs.append(contentsOf: [1.0, 0.0, 0.0, 0.0, 0.0])
                continue
            }

            let coeffs: [Double]
            switch filter.type {
            case .peaking:
                coeffs = peakingEQCoefficients(
                    frequency: frequency, gainDB: filter.gainDB,
                    q: filter.q, sampleRate: sampleRate)
            case .lowShelf:
                coeffs = lowShelfCoefficients(
                    frequency: frequency, gainDB: filter.gainDB,
                    q: filter.q, sampleRate: sampleRate)
            case .highShelf:
                coeffs = highShelfCoefficients(
                    frequency: frequency, gainDB: filter.gainDB,
                    q: filter.q, sampleRate: sampleRate)
            case .lowPass:
                coeffs = lowPassCoefficients(
                    frequency: frequency, q: filter.q, sampleRate: sampleRate)
            case .highPass:
                coeffs = highPassCoefficients(
                    frequency: frequency, q: filter.q, sampleRate: sampleRate)
            case .bandPass:
                coeffs = bandPassCoefficients(
                    frequency: frequency, q: filter.q, sampleRate: sampleRate)
            case .notch:
                coeffs = notchCoefficients(
                    frequency: frequency, q: filter.q, sampleRate: sampleRate)
            case .lowShelfFirstOrder:
                coeffs = firstOrderLowShelfCoefficients(
                    frequency: frequency, gainDB: filter.gainDB, sampleRate: sampleRate)
            case .highShelfFirstOrder:
                coeffs = firstOrderHighShelfCoefficients(
                    frequency: frequency, gainDB: filter.gainDB, sampleRate: sampleRate)
            }
            allCoeffs.append(contentsOf: coeffs)
        }

        return allCoeffs
    }

    /// Compute coefficients for all 10 bands
    /// Returns 50 Doubles: [band0: b0,b1,b2,a1,a2, band1: ..., ...]
    static func coefficientsForAllBands(
        gains: [Float],
        sampleRate: Double
    ) -> [Double] {
        guard gains.count == EQSettings.bandCount else {
            // Return unity (passthrough) coefficients for all bands
            return (0..<EQSettings.bandCount).flatMap { _ in [1.0, 0.0, 0.0, 0.0, 0.0] }
        }

        var allCoeffs: [Double] = []
        allCoeffs.reserveCapacity(50)

        for (index, frequency) in EQSettings.frequencies.enumerated() {
            // Bands at or above Nyquist cannot exist in the signal — bypass with unity gain.
            // Without this guard, omega > pi produces negative alpha, yielding unstable
            // biquad coefficients (poles outside the unit circle) that cause exponentially
            // growing output heard as robotic/static distortion.
            if frequency >= sampleRate / 2.0 {
                allCoeffs.append(contentsOf: [1.0, 0.0, 0.0, 0.0, 0.0])
                continue
            }
            let bandCoeffs = peakingEQCoefficients(
                frequency: frequency,
                gainDB: gains[index],
                q: graphicEQQ,
                sampleRate: sampleRate
            )
            allCoeffs.append(contentsOf: bandCoeffs)
        }

        return allCoeffs
    }
}

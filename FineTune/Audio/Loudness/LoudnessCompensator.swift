import Foundation
import Accelerate
import Synchronization

/// RT-safe loudness compensation processor based on ISO 226:2023 equal-loudness contours.
///
/// Applies frequency-dependent gain to counteract the human ear's reduced sensitivity
/// to bass and treble at low listening levels. At the reference level (~80 phon),
/// compensation is flat (bypassed). At lower levels, the contour difference is
/// normalized around 1 kHz so only spectral balance is corrected. The app then fits
/// that target curve with a low-cost four-section shelf/bell cascade. A negative pre-gain
/// equal to the largest boost of the realised response keeps the cascade from exceeding
/// unity, so bass boost does not drive the downstream SoftLimiter into audible distortion.
///
/// Subclass of `BiquadProcessor` — inherits atomic setup swaps, stereo biquad processing,
/// delay buffer management, and NaN safety. Follows the same pattern as `EQProcessor`.
final class LoudnessCompensator: BiquadProcessor, @unchecked Sendable {

    // MARK: - Configuration

    /// Four-section topology chosen to approximate the ISO-derived loudness target with
    /// minimal runtime DSP cost: low shelf, low-mid bell, upper-mid bell, high shelf.
    private enum LoudnessFilterKind {
        case lowShelf
        case peaking
        case highShelf
    }

    private struct LoudnessFilterDefinition {
        let kind: LoudnessFilterKind
        let frequency: Double
        let q: Double
    }

    private static let filterDefinitions: [LoudnessFilterDefinition] = [
        .init(kind: .lowShelf, frequency: 80, q: 0.707),
        .init(kind: .peaking, frequency: 180, q: 0.7),
        .init(kind: .peaking, frequency: 3200, q: 0.7),
        .init(kind: .highShelf, frequency: 10000, q: 0.85),
    ]
    static let bandFrequencies = filterDefinitions.map(\.frequency)
    static let bandCount = filterDefinitions.count

    private static let fitGridPointCount = 96
    private static let fitIterationCount = 3

    /// Resolution of the dense grid used to find the realised response peak.
    private static let headroomGridPointCount = 768
    /// Extra attenuation (dB) so grid sampling can never leave the peak above 0 dB.
    private static let headroomMarginDB = 0.01
    /// Frames over which a change of pre-gain is ramped (spans buffers when they are shorter).
    private static let preGainRampFrames = 2048

    // MARK: - State

    /// Phon level used for the last coefficient computation.
    private var _currentPhon: Double = 80.0

    /// Target pre-gain (linear Float, stored as bit pattern). Written by the main thread.
    private let _preGainTargetBits = Atomic<UInt32>(Float(1.0).bitPattern)

    /// Pre-gain currently applied. Audio thread only.
    private nonisolated(unsafe) var _preGainApplied: Float = 1.0

    /// Pre-gain applied to the last rendered sample (tests).
    var appliedPreGainForTesting: Float { _preGainApplied }

    /// Current target pre-gain in dB (<= 0).
    var preGainDB: Float {
        20.0 * log10f(Float(bitPattern: _preGainTargetBits.load(ordering: .relaxed)))
    }

    // MARK: - Init

    init(sampleRate: Double) {
        super.init(
            sampleRate: sampleRate,
            maxSections: Self.bandCount,
            category: "LoudnessCompensator",
            initiallyEnabled: false
        )
    }

    // MARK: - Volume Update

    /// Update compensation coefficients for a new system volume level.
    ///
    /// Converts volume → estimated phon, skips recomputation if phon changed by less
    /// than 1.0 (coalesces rapid slider drags), bypasses processor when at reference level.
    ///
    /// - Important: **Main thread only.** This method mutates `_eqSetup` and `_isEnabled`
    ///   which the RT audio callback reads via `nonisolated(unsafe)`. Calling from any other
    ///   thread creates a data race. Not annotated `@MainActor` because `BiquadProcessor`
    ///   is not actor-isolated and test call sites run on arbitrary Swift Testing threads.
    func updateForVolume(_ systemVolume: Float) {
        let phon = ISO226Contours.estimatedPhon(fromSystemVolume: systemVolume)

        // Coalesce rapid updates, but never skip a disabled processor because re-enabling
        // loudness from the UI must rebuild coefficients immediately even at the same volume.
        guard !isEnabled || abs(phon - _currentPhon) >= 1.0 else { return }
        _currentPhon = phon

        let gains = computeBandGains(phon: phon)

        // Bypass when all gains are negligible (near reference level)
        let allNegligible = gains.allSatisfy { abs($0) < 0.1 }
        if allNegligible {
            setEnabled(false)
            swapSetup(nil)
            setPreGainDB(0)
            return
        }

        let coefficients = Self.coefficientsForBands(gains: gains, sampleRate: sampleRate)
        let newSetup = coefficients.withUnsafeBufferPointer { ptr in
            vDSP_biquad_CreateSetup(ptr.baseAddress!, vDSP_Length(Self.bandCount))
        }
        setPreGainDB(-Self.headroomDB(forSectionGains: gains, sampleRate: sampleRate))
        // Coming out of bypass: clear stale filter state (applied by the audio thread).
        swapSetup(newSetup, resetState: !isEnabled)
        setEnabled(true)
    }

    private func setPreGainDB(_ db: Float) {
        let linear = powf(10.0, db / 20.0)
        _preGainTargetBits.store(linear.bitPattern, ordering: .relaxed)
    }

    // MARK: - Headroom

    /// Largest positive gain (dB, >= 0) of the realised cascade over 2 Hz to Nyquist (a shelf plateau keeps its full boost below the audible band),
    /// plus a small margin. Applying `-headroomDB` before the cascade keeps its
    /// response at or below 0 dB everywhere.
    static func headroomDB(forSectionGains gains: [Float], sampleRate: Double) -> Float {
        let coefficients = coefficientsForBands(gains: gains, sampleRate: sampleRate)
        let nyquist = sampleRate / 2.0
        var peakDB = 0.0

        func probe(_ frequency: Double) {
            guard frequency < nyquist else { return }
            let omega = 2.0 * Double.pi * frequency / sampleRate
            let db = 20.0 * log10(cascadeMagnitude(coefficients: coefficients, sectionCount: bandCount, omega: omega))
            if db.isFinite { peakDB = max(peakDB, db) }
        }

        for index in 0..<headroomGridPointCount {
            let t = Double(index) / Double(headroomGridPointCount - 1)
            probe(2.0 * pow(nyquist / 2.0, t) * (index == headroomGridPointCount - 1 ? 0.999 : 1.0))
        }
        for frequency in bandFrequencies { probe(frequency) }
        return peakDB > 0 ? Float(peakDB + headroomMarginDB) : 0
    }

    // MARK: - Pre-gain (RT-safe)

    /// While bypassed the signal is at unity, so the next ramp starts from 1.0, not from
    /// the value the ramp had when processing stopped.
    override func bypassed() {
        _preGainApplied = 1.0
    }

    /// Apply the headroom pre-gain before the cascade. A change ramps linearly over
    /// `preGainRampFrames` so a volume step never produces a zipper click.
    override func preProcess(output: UnsafeMutablePointer<Float>, frameCount: Int) {
        let target = Float(bitPattern: _preGainTargetBits.load(ordering: .relaxed))
        let current = _preGainApplied
        guard frameCount > 0 else { return }

        if current == target {
            if target != 1.0 {
                var gain = target
                vDSP_vsmul(output, 1, &gain, output, 1, vDSP_Length(frameCount * 2))
            }
            return
        }

        let rampFrames = min(frameCount, Self.preGainRampFrames)
        var increment = (target - current) / Float(Self.preGainRampFrames)
        let end = rampFrames == Self.preGainRampFrames ? target : current + increment * Float(rampFrames)

        // Interleaved stereo: ramp each channel with stride 2.
        var start = current
        vDSP_vrampmul(output, 2, &start, &increment, output, 2, vDSP_Length(rampFrames))
        start = current
        vDSP_vrampmul(output.advanced(by: 1), 2, &start, &increment, output.advanced(by: 1), 2, vDSP_Length(rampFrames))

        if frameCount > rampFrames {
            var gain = end
            let tail = output.advanced(by: rampFrames * 2)
            vDSP_vsmul(tail, 1, &gain, tail, 1, vDSP_Length((frameCount - rampFrames) * 2))
        }
        _preGainApplied = end
    }

    // MARK: - Coefficient Computation

    /// Compute per-section gains (dB) for the fixed four-filter loudness topology.
    private func computeBandGains(phon: Double) -> [Float] {
        Self.fittedSectionGains(forPhon: phon, sampleRate: sampleRate)
    }

    /// Fit the fixed four-section loudness topology to the ISO-derived target curve.
    static func fittedSectionGains(forPhon phon: Double, sampleRate: Double) -> [Float] {
        let targetCurve = targetCurveDB(forPhon: phon, sampleRate: sampleRate)
        let basisResponses = basisResponsesDB(sampleRate: sampleRate)
        // Sections at or above Nyquist are bypassed (see coefficientsForBands); fit only the rest.
        let active = (0..<bandCount).filter { filterDefinitions[$0].frequency < sampleRate / 2.0 }
        let gramMatrix = gramMatrix(for: basisResponses, indices: active)

        var sectionGains = [Double](repeating: 0.0, count: bandCount)
        for _ in 0..<fitIterationCount {
            let realized = realizedResponseDB(sectionGains: sectionGains, sampleRate: sampleRate)
            let residual = zip(targetCurve, realized).map { target, fitted in
                target - fitted
            }
            let rhs = active.map { basisResponses[$0] }.map { basis in
                zip(basis, residual).reduce(0.0) { partial, pair in
                    partial + pair.0 * pair.1
                }
            }
            guard let delta = solveLinearSystem(gramMatrix, rhs: rhs) else { break }
            for (position, index) in active.enumerated() {
                sectionGains[index] += delta[position]
            }
        }

        return sectionGains.map(Float.init)
    }

    /// Build the flat coefficient array for `vDSP_biquad_CreateSetup`.
    static func coefficientsForBands(gains: [Float], sampleRate: Double) -> [Double] {
        guard gains.count == bandCount else {
            return (0..<bandCount).flatMap { _ in [1.0, 0.0, 0.0, 0.0, 0.0] }
        }

        var allCoeffs: [Double] = []
        allCoeffs.reserveCapacity(bandCount * 5)
        for (index, filter) in filterDefinitions.enumerated() {
            guard filter.frequency < sampleRate / 2.0 else {
                allCoeffs.append(contentsOf: [1.0, 0.0, 0.0, 0.0, 0.0])
                continue
            }
            let coeffs: [Double]
            switch filter.kind {
            case .lowShelf:
                coeffs = BiquadMath.lowShelfCoefficients(
                    frequency: filter.frequency,
                    gainDB: gains[index],
                    q: filter.q,
                    sampleRate: sampleRate
                )
            case .peaking:
                coeffs = BiquadMath.peakingEQCoefficients(
                    frequency: filter.frequency,
                    gainDB: gains[index],
                    q: filter.q,
                    sampleRate: sampleRate
                )
            case .highShelf:
                coeffs = BiquadMath.highShelfCoefficients(
                    frequency: filter.frequency,
                    gainDB: gains[index],
                    q: filter.q,
                    sampleRate: sampleRate
                )
            }
            allCoeffs.append(contentsOf: coeffs)
        }
        return allCoeffs
    }

    // MARK: - BiquadProcessor Overrides

    override func recomputeCoefficients() -> (coefficients: [Double], sectionCount: Int)? {
        // Called by updateSampleRate() — recompute for current phon at new sample rate
        let gains = computeBandGains(phon: _currentPhon)
        let allNegligible = gains.allSatisfy { abs($0) < 0.1 }
        guard !allNegligible else { return nil }
        setPreGainDB(-Self.headroomDB(forSectionGains: gains, sampleRate: sampleRate))
        let coefficients = Self.coefficientsForBands(gains: gains, sampleRate: sampleRate)
        return (coefficients, Self.bandCount)
    }

    private static func cascadeMagnitude(coefficients: [Double], sectionCount: Int, omega: Double) -> Double {
        let cosW = cos(omega)
        let sinW = sin(omega)
        let cos2W = cos(2.0 * omega)
        let sin2W = sin(2.0 * omega)

        var magnitude = 1.0
        for offset in stride(from: 0, to: sectionCount * 5, by: 5) {
            let numeratorReal = coefficients[offset] + coefficients[offset + 1] * cosW + coefficients[offset + 2] * cos2W
            let numeratorImag = -(coefficients[offset + 1] * sinW + coefficients[offset + 2] * sin2W)
            let denominatorReal = 1.0 + coefficients[offset + 3] * cosW + coefficients[offset + 4] * cos2W
            let denominatorImag = -(coefficients[offset + 3] * sinW + coefficients[offset + 4] * sin2W)

            let numeratorMagnitudeSquared = numeratorReal * numeratorReal + numeratorImag * numeratorImag
            let denominatorMagnitudeSquared = denominatorReal * denominatorReal + denominatorImag * denominatorImag
            magnitude *= sqrt(numeratorMagnitudeSquared / denominatorMagnitudeSquared)
        }

        return magnitude
    }

    private static func targetCurveDB(forPhon phon: Double, sampleRate: Double) -> [Double] {
        let compensation = ISO226Contours.compensationGains(atPhon: phon)
        let fitFrequencies = fitGridFrequencies(sampleRate: sampleRate)
        return fitFrequencies.map { frequency in
            ISO226Contours.interpolateCompensation(compensation, atFrequency: frequency)
        }
    }

    private static func basisResponsesDB(sampleRate: Double) -> [[Double]] {
        let fitFrequencies = fitGridFrequencies(sampleRate: sampleRate)
        return filterDefinitions.map { filter in
            // A bypassed section has no response (its RBJ coefficients are meaningless above Nyquist).
            guard filter.frequency < sampleRate / 2.0 else {
                return [Double](repeating: 0, count: fitFrequencies.count)
            }
            let coefficients: [Double]
            switch filter.kind {
            case .lowShelf:
                coefficients = BiquadMath.lowShelfCoefficients(
                    frequency: filter.frequency,
                    gainDB: 1.0,
                    q: filter.q,
                    sampleRate: sampleRate
                )
            case .peaking:
                coefficients = BiquadMath.peakingEQCoefficients(
                    frequency: filter.frequency,
                    gainDB: 1.0,
                    q: filter.q,
                    sampleRate: sampleRate
                )
            case .highShelf:
                coefficients = BiquadMath.highShelfCoefficients(
                    frequency: filter.frequency,
                    gainDB: 1.0,
                    q: filter.q,
                    sampleRate: sampleRate
                )
            }

            return fitFrequencies.map { frequency in
                let omega = 2.0 * Double.pi * frequency / sampleRate
                return 20.0 * log10(cascadeMagnitude(coefficients: coefficients, sectionCount: 1, omega: omega))
            }
        }
    }

    private static func realizedResponseDB(sectionGains: [Double], sampleRate: Double) -> [Double] {
        let coefficients = coefficientsForBands(gains: sectionGains.map(Float.init), sampleRate: sampleRate)
        return fitGridFrequencies(sampleRate: sampleRate).map { frequency in
            let omega = 2.0 * Double.pi * frequency / sampleRate
            return 20.0 * log10(cascadeMagnitude(coefficients: coefficients, sectionCount: bandCount, omega: omega))
        }
    }

    /// 20 Hz to 20 kHz, cut below Nyquist (the response above it only aliases).
    private static func fitGridFrequencies(sampleRate: Double) -> [Double] {
        (0..<fitGridPointCount).map { index in
            20.0 * pow(20_000.0 / 20.0, Double(index) / Double(fitGridPointCount - 1))
        }.filter { $0 < sampleRate / 2.0 }
    }

    private static func gramMatrix(for basisResponses: [[Double]], indices: [Int]) -> [[Double]] {
        indices.map { row in
            indices.map { column in
                zip(basisResponses[row], basisResponses[column]).reduce(0.0) { partial, pair in
                    partial + pair.0 * pair.1
                }
            }
        }
    }

    private static func solveLinearSystem(_ matrix: [[Double]], rhs: [Double]) -> [Double]? {
        var augmented = matrix.enumerated().map { index, row in
            row + [rhs[index]]
        }
        let size = rhs.count

        for pivotIndex in 0..<size {
            let bestPivotIndex = (pivotIndex..<size).max { lhs, rhsIndex in
                abs(augmented[lhs][pivotIndex]) < abs(augmented[rhsIndex][pivotIndex])
            } ?? pivotIndex

            guard abs(augmented[bestPivotIndex][pivotIndex]) > 1e-12 else {
                return nil
            }

            if bestPivotIndex != pivotIndex {
                augmented.swapAt(bestPivotIndex, pivotIndex)
            }

            let pivot = augmented[pivotIndex][pivotIndex]
            for column in pivotIndex...size {
                augmented[pivotIndex][column] /= pivot
            }

            for row in 0..<size where row != pivotIndex {
                let factor = augmented[row][pivotIndex]
                guard factor != 0 else { continue }
                for column in pivotIndex...size {
                    augmented[row][column] -= factor * augmented[pivotIndex][column]
                }
            }
        }

        return (0..<size).map { augmented[$0][size] }
    }

}

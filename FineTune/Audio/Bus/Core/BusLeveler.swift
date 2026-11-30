// FineTune/Audio/Bus/Core/BusLeveler.swift
// BetterTune: per-app and master loudness leveler for the bus core. Same algorithm as
// `LoudnessEqualizer` (K-weighted window, envelope, gain computer), rebuilt with fixed
// memory and copyable state so a rebuilt generation can continue the envelope.
import Accelerate
import Foundation

nonisolated final class BusLeveler: @unchecked Sendable {
    /// Longest analysis window supported; longer settings are clamped.
    static let maxWindowSeconds: Float = 1.0

    private let rate: Float
    private let capacity: Int
    private let ring: UnsafeMutablePointer<Float>

    private var settings = LoudnessEqualizerSettings()
    private var gainComputer = GainComputer(settings: LoudnessEqualizerSettings())
    private var windowSamples = 1
    private var inverseWindow: Float = 1
    private var hopSamples = 1
    private var detectorAttack: Float = 0
    private var detectorRelease: Float = 0
    private var gainAttack: Float = 0
    private var gainRelease: Float = 0
    /// 5 ms smoothing of the applied linear gain between hops.
    private let applySmoothing: Float

    // K-weighting (transposed direct form II, two stages).
    private var k1: (b0: Float, b1: Float, b2: Float, a1: Float, a2: Float) = (1, 0, 0, 0, 0)
    private var k2: (b0: Float, b1: Float, b2: Float, a1: Float, a2: Float) = (1, 0, 0, 0, 0)
    private var z: (Float, Float, Float, Float) = (0, 0, 0, 0)

    // Running state.
    private var writeIndex = 0
    private var hopCounter = 0
    private var runningSum: Double = 0
    private var smoothedLevel: Float = -120
    private var gainDb: Float = 0
    private var targetLinear: Float = 1
    private var appliedLinear: Float = 1

    init(sampleRate: Double) {
        rate = Float(max(sampleRate, 1))
        capacity = max(1, Int(rate * Self.maxWindowSeconds))
        ring = .allocate(capacity: capacity)
        ring.initialize(repeating: 0, count: capacity)
        applySmoothing = 1 - expf(-1 / (rate * 0.005))

        let shelf = BiquadMath.highShelfCoefficients(frequency: 1500, gainDB: 4, q: 1 / 2.0.squareRoot(), sampleRate: Double(rate))
        k1 = (Float(shelf[0]), Float(shelf[1]), Float(shelf[2]), Float(shelf[3]), Float(shelf[4]))
        let hp = BiquadMath.highPassCoefficients(frequency: 38, q: 1 / 2.0.squareRoot(), sampleRate: Double(rate))
        k2 = (Float(hp[0]), Float(hp[1]), Float(hp[2]), Float(hp[3]), Float(hp[4]))
        configure(LoudnessEqualizerSettings())
    }

    deinit { ring.deallocate() }

    var isEnabled: Bool { settings.enabled }
    /// Current leveler gain in dB (for tests and meters).
    var currentGainDb: Float { gainDb }

    /// Applies settings. No allocation; safe on the audio thread. A change of window length
    /// restarts the analysis window; switching on from off restarts the whole detector.
    func configure(_ new: LoudnessEqualizerSettings) {
        let windowMs = min(max(new.analysisWindowMs, 1), Self.maxWindowSeconds * 1000)
        let hopMs = max(new.analysisHopMs, 1)
        let newWindow = min(capacity, max(1, Int(windowMs / 1000 * rate)))
        let wasEnabled = settings.enabled
        let windowChanged = newWindow != windowSamples

        settings = new
        gainComputer = GainComputer(settings: new)
        windowSamples = newWindow
        inverseWindow = 1 / Float(newWindow)
        hopSamples = max(1, Int(hopMs / 1000 * rate))
        detectorAttack = LoudnessEqualizerMath.timeConstantCoefficient(timeMs: new.detectorAttackMs, stepMs: hopMs)
        detectorRelease = LoudnessEqualizerMath.timeConstantCoefficient(timeMs: new.detectorReleaseMs, stepMs: hopMs)
        gainAttack = LoudnessEqualizerMath.timeConstantCoefficient(timeMs: new.gainAttackMs, stepMs: hopMs)
        gainRelease = LoudnessEqualizerMath.timeConstantCoefficient(timeMs: new.gainReleaseMs, stepMs: hopMs)

        if new.enabled && !wasEnabled { reset() } else if windowChanged { clearWindow() }
    }

    func reset() {
        clearWindow()
        z = (0, 0, 0, 0)
        smoothedLevel = -120
        gainDb = 0
        targetLinear = 1
        appliedLinear = 1
    }

    private func clearWindow() {
        memset(ring, 0, capacity * MemoryLayout<Float>.size)
        writeIndex = 0
        hopCounter = 0
        runningSum = 0
    }

    // MARK: - Audio thread

    /// In place on interleaved stereo.
    func process(_ buffer: UnsafeMutablePointer<Float>, frames: Int) {
        guard settings.enabled else { return }
        var i = 0
        while i < frames {
            let l = buffer[2 * i]
            let r = buffer[2 * i + 1]
            let weighted = kWeight((l + r) * 0.5)
            ingest(weighted)
            appliedLinear += (targetLinear - appliedLinear) * applySmoothing
            buffer[2 * i] = l * appliedLinear
            buffer[2 * i + 1] = r * appliedLinear
            i += 1
        }
    }

    /// Advances the detector as if `frames` frames of digital silence had been processed,
    /// without touching an audio buffer. Used when the owning strip is skipped.
    func feedSilence(frames: Int) {
        guard settings.enabled else { return }
        z = (0, 0, 0, 0)
        var i = 0
        while i < frames {
            ingest(0)
            appliedLinear += (targetLinear - appliedLinear) * applySmoothing
            i += 1
        }
    }

    @inline(__always)
    private func kWeight(_ x: Float) -> Float {
        let y1 = k1.b0 * x + z.0
        let n0 = k1.b1 * x - k1.a1 * y1 + z.1
        let n1 = k1.b2 * x - k1.a2 * y1
        let y2 = k2.b0 * y1 + z.2
        let n2 = k2.b1 * y1 - k2.a1 * y2 + z.3
        let n3 = k2.b2 * y1 - k2.a2 * y2
        z = (n0, n1, n2, n3)
        return y2
    }

    @inline(__always)
    private func ingest(_ weighted: Float) {
        let old = ring[writeIndex]
        let square = weighted * weighted
        ring[writeIndex] = square
        runningSum += Double(square) - Double(old)
        writeIndex += 1
        if writeIndex >= windowSamples { writeIndex = 0 }
        hopCounter += 1
        if hopCounter >= hopSamples {
            hopCounter = 0
            let meanSquare = Float(max(0, runningSum)) * inverseWindow
            let level = LoudnessEqualizerMath.meanSquareToDb(meanSquare)
            smoothedLevel += (level > smoothedLevel ? detectorAttack : detectorRelease) * (level - smoothedLevel)
            let desired = gainComputer.desiredGainDb(forLevelDb: smoothedLevel)
            let coefficient = desired < gainDb ? gainAttack : gainRelease
            gainDb += coefficient * (desired - gainDb)
            targetLinear = LoudnessEqualizerMath.dbToLinear(gainDb)
        }
    }

    // MARK: - State transplant (design 7.4)

    /// Copies the detector window, envelope, gain and K-weighting state from `other`.
    /// Settings stay this leveler's own; a window that differs in length keeps the newest
    /// samples that fit.
    func copyState(from other: BusLeveler) {
        guard other.rate == rate else { return }
        z = other.z
        smoothedLevel = other.smoothedLevel
        gainDb = other.gainDb
        targetLinear = other.targetLinear
        appliedLinear = other.appliedLinear
        hopCounter = other.hopCounter % max(1, hopSamples)
        if other.windowSamples == windowSamples {
            memcpy(ring, other.ring, capacity * MemoryLayout<Float>.size)
            writeIndex = other.writeIndex % windowSamples
            runningSum = other.runningSum
        } else {
            memset(ring, 0, capacity * MemoryLayout<Float>.size)
            let span = min(windowSamples, other.windowSamples)
            var sum: Double = 0
            var k = 1
            while k <= span {
                let src = ((other.writeIndex - k) % other.windowSamples + other.windowSamples) % other.windowSamples
                let dst = ((other.writeIndex - k) % windowSamples + windowSamples) % windowSamples
                ring[dst] = other.ring[src]
                sum += Double(ring[dst])
                k += 1
            }
            writeIndex = other.writeIndex % windowSamples
            runningSum = sum
        }
    }
}

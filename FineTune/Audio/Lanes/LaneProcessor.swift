// FineTune/Audio/Lanes/LaneProcessor.swift
// BetterTune: per-device ("lane") processing for multi-device output.
import Accelerate
import Foundation
import Synchronization

/// Processing for one output device inside a multi-device aggregate.
///
/// Chain: gain ramp (trim × software volume × mute/solo) → channel mode → polarity →
/// balance → device EQ → AutoEQ → loudness compensation → device AU chain → soft limiter →
/// delay (user delay + PDC) → device channels.
///
/// Threading: `apply(_:)` runs on the main thread; `process(...)` runs on the HAL I/O
/// thread. Scalar parameters cross through `Atomic`s; the biquad processors use their own
/// atomic setup swaps. `process` does not allocate, lock or log.
final class LaneProcessor: @unchecked Sendable {
    let deviceUID: String
    let sampleRate: Double
    /// Largest block `process` accepts; callers split longer buffers.
    let maxFrames: Int
    /// Delay values above this are clamped (ring capacity minus one block).
    let maxDelayFrames: Int

    // MARK: Main → RT parameters

    private let targetGainBits: Atomic<UInt32>
    private let channelModeIndex: Atomic<UInt8>
    private let invert: Atomic<Bool>
    private let targetDelay: Atomic<Int>
    /// Balance in -1…1 (bit pattern); the audio thread turns it into ramped channel gains.
    private let balanceBits: Atomic<UInt32>
    /// Plugin delay compensation added to the user delay (design 6.4).
    private let targetPDC: Atomic<Int>
    /// `Unmanaged<AUChain>` bit pattern of the device AU chain (0 = none). The lane retains
    /// every chain it has ever published until it is deallocated.
    private let auChainBits = Atomic<UInt>(0)

    // MARK: Processors

    let deviceEQ: EQProcessor
    let autoEQ: AutoEQProcessor
    let loudness: LoudnessCompensator

    // MARK: RT-only state

    private var currentGain: Float
    private var currentBalanceL: Float
    private var currentBalanceR: Float
    private let gainCoefficient: Float
    private let scratch: UnsafeMutablePointer<Float>
    private let ring: UnsafeMutablePointer<Float>
    private let ringFrames: Int
    private let ringMask: Int
    private var writeIndex = 0
    private var activeDelay: Int
    private var fadeFromDelay = 0
    /// 0 = no delay crossfade running; otherwise 1…fadeLength.
    private var fadePosition = 0
    private let fadeLength: Int

    // MARK: Main-thread change tracking

    private var appliedEQ: EQSettings?
    private var appliedProfile: AutoEQProfile?
    private var appliedPreamp: Bool?
    private var appliedLoudness: (enabled: Bool, volume: Float)?
    private var chainOwner: AUChain?
    private var retiredChains: [AUChain] = []

    /// - Parameters:
    ///   - maxDelayMs: Ring capacity in milliseconds. Delays above it are clamped.
    ///   - maxFrames: Largest block size handed to `process`.
    ///   - balance: Initial balance, -1 (left) … +1 (right).
    ///   - pdcFrames: Initial plugin delay compensation added to the user delay.
    init(deviceUID: String, sampleRate: Double, settings: LaneSettings, maxDelayMs: Double = GroupMember.maxDelayMs, maxFrames: Int = 4096,
         balance: Float = 0, pdcFrames: Int = 0) {
        self.deviceUID = deviceUID
        self.sampleRate = sampleRate
        self.maxFrames = max(1, maxFrames)

        let delayCapacity = Int((max(0, maxDelayMs) / 1000 * sampleRate).rounded(.up))
        var frames = 1
        while frames < delayCapacity + self.maxFrames + 1 { frames <<= 1 }
        ringFrames = frames
        ringMask = frames - 1
        maxDelayFrames = frames - self.maxFrames - 1

        ring = .allocate(capacity: frames * 2)
        ring.initialize(repeating: 0, count: frames * 2)
        scratch = .allocate(capacity: self.maxFrames * 2)
        scratch.initialize(repeating: 0, count: self.maxFrames * 2)

        gainCoefficient = 1 - expf(-1 / (Float(sampleRate) * 0.010))  // 10 ms ramp
        fadeLength = max(1, Int(sampleRate * 0.020))                  // 20 ms delay crossfade

        let initialGain = settings.gain.isFinite ? max(0, settings.gain) : 0
        currentGain = initialGain
        targetGainBits = Atomic(initialGain.bitPattern)
        channelModeIndex = Atomic(settings.channelMode.index)
        invert = Atomic(settings.invertPolarity)
        let initialDelay = Self.frames(forMs: settings.delayMs, sampleRate: sampleRate, limit: frames - self.maxFrames - 1)
        let initialPDC = max(0, pdcFrames)
        targetDelay = Atomic(initialDelay)
        targetPDC = Atomic(initialPDC)
        activeDelay = min(initialDelay + initialPDC, frames - self.maxFrames - 1)
        let initialBalance = Self.sanitizedBalance(balance)
        balanceBits = Atomic(initialBalance.bitPattern)
        let initialGains = BusBalance.gains(initialBalance)
        currentBalanceL = initialGains.left
        currentBalanceR = initialGains.right

        deviceEQ = EQProcessor(sampleRate: sampleRate)
        autoEQ = AutoEQProcessor(sampleRate: sampleRate)
        loudness = LoudnessCompensator(sampleRate: sampleRate)
        applyProcessors(settings)
    }

    deinit {
        ring.deallocate()
        scratch.deallocate()
    }

    static func sanitizedBalance(_ balance: Float) -> Float {
        balance.isFinite ? min(max(balance, -1), 1) : 0
    }

    static func frames(forMs ms: Double, sampleRate: Double, limit: Int) -> Int {
        guard ms.isFinite, ms > 0 else { return 0 }
        return min(Int((ms / 1000 * sampleRate).rounded()), max(0, limit))
    }

    // MARK: - Main thread

    /// Publishes new settings. Main thread only.
    func apply(_ settings: LaneSettings) {
        let gain = settings.gain.isFinite ? max(0, settings.gain) : 0
        targetGainBits.store(gain.bitPattern, ordering: .relaxed)
        channelModeIndex.store(settings.channelMode.index, ordering: .relaxed)
        invert.store(settings.invertPolarity, ordering: .relaxed)
        targetDelay.store(Self.frames(forMs: settings.delayMs, sampleRate: sampleRate, limit: maxDelayFrames), ordering: .relaxed)
        applyProcessors(settings)
    }

    /// Balance, -1 (left) … +1 (right). Ramped on the audio thread. Main thread only.
    func setBalance(_ balance: Float) {
        balanceBits.store(Self.sanitizedBalance(balance).bitPattern, ordering: .relaxed)
    }

    /// Plugin delay compensation in frames, added to the user delay (clamped to the ring).
    /// Applied through the 20 ms delay crossfade. Main thread only.
    func setPDCFrames(_ frames: Int) {
        targetPDC.store(max(0, frames), ordering: .relaxed)
    }

    var pdcFrames: Int { targetPDC.load(ordering: .relaxed) }

    /// The user's delay in frames (without PDC); safe from any thread.
    var userDelayFrames: Int { targetDelay.load(ordering: .relaxed) }

    /// Installs (or removes) the device AU chain. Main thread only. The previous chain stays
    /// retained until the lane is deallocated, so the audio thread can never use freed memory.
    func setAUChain(_ chain: AUChain?) {
        if let old = chainOwner { retiredChains.append(old) }
        chainOwner = chain
        let bits = chain.map { UInt(bitPattern: Unmanaged.passUnretained($0).toOpaque()) } ?? 0
        auChainBits.store(bits, ordering: .releasing)
    }

    var auChain: AUChain? { chainOwner }

    private func applyProcessors(_ settings: LaneSettings) {
        if appliedEQ != settings.deviceEQ {
            deviceEQ.updateSettings(settings.deviceEQ)
            appliedEQ = settings.deviceEQ
        }
        if appliedPreamp != settings.autoEQPreampEnabled {
            autoEQ.setPreampEnabled(settings.autoEQPreampEnabled)
            appliedPreamp = settings.autoEQPreampEnabled
        }
        if appliedProfile != settings.autoEQProfile {
            autoEQ.updateProfile(settings.autoEQProfile)
            appliedProfile = settings.autoEQProfile
        }
        let loudnessState = (settings.loudnessCompensationEnabled, settings.loudnessVolume)
        if appliedLoudness?.enabled != loudnessState.0 || appliedLoudness?.volume != loudnessState.1 {
            if settings.loudnessCompensationEnabled {
                loudness.updateForVolume(settings.loudnessVolume)
            } else {
                loudness.setEnabled(false)
            }
            appliedLoudness = loudnessState
        }
    }

    /// Delay currently applied on the audio thread, in frames (for tests and diagnostics).
    var currentDelayFrames: Int { activeDelay }

    // MARK: - Audio thread

    /// Processes one block and writes it into an interleaved device buffer.
    ///
    /// - Parameters:
    ///   - source: Stereo interleaved input, `frameCount` frames.
    ///   - output: Device buffer start for this block (already offset to the block's first frame).
    ///   - outputChannels: Interleaved channel count of `output`.
    ///   - left, right: Channel indices inside `output`. Equal indices write a mono mix.
    func process(
        source: UnsafePointer<Float>,
        frameCount: Int,
        output: UnsafeMutablePointer<Float>,
        outputChannels: Int,
        left: Int,
        right: Int
    ) {
        let frames = min(frameCount, maxFrames)
        guard frames > 0 else { return }

        let target = Float(bitPattern: targetGainBits.load(ordering: .relaxed))
        let mode = channelModeIndex.load(ordering: .relaxed)
        let sign: Float = invert.load(ordering: .relaxed) ? -1 : 1
        var gain = currentGain
        let k = gainCoefficient
        let balanceTarget = BusBalance.gains(Float(bitPattern: balanceBits.load(ordering: .relaxed)))
        var balL = currentBalanceL
        var balR = currentBalanceR

        var i = 0
        while i < frames {
            let l = source[2 * i]
            let r = source[2 * i + 1]
            var outL: Float
            var outR: Float
            switch mode {
            case 1: outL = r; outR = l
            case 2: let m = (l + r) * 0.5; outL = m; outR = m
            case 3: outL = l; outR = l
            case 4: outL = r; outR = r
            default: outL = l; outR = r
            }
            gain += (target - gain) * k
            balL += (balanceTarget.left - balL) * k
            balR += (balanceTarget.right - balR) * k
            let g = gain * sign
            scratch[2 * i] = outL * g * balL
            scratch[2 * i + 1] = outR * g * balR
            i += 1
        }
        if abs(gain - target) < 1e-6 { gain = target }
        if abs(balL - balanceTarget.left) < 1e-6 { balL = balanceTarget.left }
        if abs(balR - balanceTarget.right) < 1e-6 { balR = balanceTarget.right }
        currentGain = gain
        currentBalanceL = balL
        currentBalanceR = balR

        if deviceEQ.isEnabled { deviceEQ.process(input: scratch, output: scratch, frameCount: frames) }
        if autoEQ.isEnabled { autoEQ.process(input: scratch, output: scratch, frameCount: frames) }
        if loudness.isEnabled { loudness.process(input: scratch, output: scratch, frameCount: frames) }
        let chainBits = auChainBits.load(ordering: .acquiring)
        if chainBits != 0, let raw = UnsafeRawPointer(bitPattern: chainBits) {
            Unmanaged<AUChain>.fromOpaque(raw)._withUnsafeGuaranteedRef { $0.render(interleaved: scratch, frames: frames) }
        }
        SoftLimiter.processBuffer(scratch, sampleCount: frames * 2)

        // Start a delay crossfade when the target moved and no fade is running.
        let wanted = min(targetDelay.load(ordering: .relaxed) &+ targetPDC.load(ordering: .relaxed), maxDelayFrames)
        if fadePosition == 0 && wanted != activeDelay {
            fadeFromDelay = activeDelay
            activeDelay = wanted
            fadePosition = 1
        }

        let channels = max(1, outputChannels)
        let safeLeft = min(max(left, 0), channels - 1)
        let safeRight = min(max(right, 0), channels - 1)
        let mono = safeLeft == safeRight
        let fadeScale = 1 / Float(fadeLength)
        var w = writeIndex

        i = 0
        while i < frames {
            ring[2 * w] = scratch[2 * i]
            ring[2 * w + 1] = scratch[2 * i + 1]

            let readNew = (w &- activeDelay) & ringMask
            var l = ring[2 * readNew]
            var r = ring[2 * readNew + 1]

            if fadePosition > 0 {
                let readOld = (w &- fadeFromDelay) & ringMask
                let x = Float(fadePosition) * fadeScale
                l = ring[2 * readOld] * (1 - x) + l * x
                r = ring[2 * readOld + 1] * (1 - x) + r * x
                fadePosition += 1
                if fadePosition > fadeLength { fadePosition = 0 }
            }

            let base = i * channels
            if mono {
                output[base + safeLeft] = (l + r) * 0.5
            } else {
                output[base + safeLeft] = l
                output[base + safeRight] = r
            }
            w = (w + 1) & ringMask
            i += 1
        }
        writeIndex = w
    }

    // MARK: - State transplant (design 7.4)

    /// Copies the running state of `old` into this lane: gain and balance ramp positions,
    /// biquad delay lines (device EQ, AutoEQ, loudness) and the delay ring with its
    /// crossfade, so a rebuilt generation continues the signal without a seam. Ideally called
    /// from `old`'s audio thread or while neither lane renders. `LaneSet.transplantState` calls
    /// it from the main thread while `old` still renders: the write index is read once, so the
    /// ring copy stays contiguous, but biquad and gain fields may be slightly stale.
    func transplant(from old: LaneProcessor) {
        currentGain = old.currentGain
        currentBalanceL = old.currentBalanceL
        currentBalanceR = old.currentBalanceR
        deviceEQ.copyFilterState(from: old.deviceEQ)
        autoEQ.copyFilterState(from: old.autoEQ)
        loudness.copyFilterState(from: old.loudness)

        // Ring: copy the most recent `span` frames so every pending delayed sample survives,
        // even when the two rings differ in size.
        let span = min(ringFrames, old.ringFrames) - 1
        let w0 = old.writeIndex
        var k = 1
        while k <= span {
            let src = (w0 &- k) & old.ringMask
            let dst = (w0 &- k) & ringMask
            ring[2 * dst] = old.ring[2 * src]
            ring[2 * dst + 1] = old.ring[2 * src + 1]
            k += 1
        }
        writeIndex = w0 & ringMask
        // Keep this lane's own target delay; start a crossfade when it differs from the
        // delay the old lane was playing, so a PDC or delay change across the swap is smooth.
        activeDelay = min(old.activeDelay, maxDelayFrames)
        fadeFromDelay = min(old.fadeFromDelay, maxDelayFrames)
        fadePosition = min(old.fadePosition, fadeLength)
    }
}

/// Buffer placement of one lane, stored without any reference types so the audio
/// thread can read it without retain/release traffic.
nonisolated struct LaneRoute: Sendable {
    var bufferIndex: Int
    var leftChannel: Int
    var rightChannel: Int
}

/// The lanes of one aggregate plus the shared stereo source buffer.
final class LaneSet: @unchecked Sendable {
    let layout: LaneLayout
    let lanes: ContiguousArray<LaneProcessor>
    let laneCount: Int
    /// `laneCount` routes, index-aligned with `lanes`.
    let routes: UnsafeMutablePointer<LaneRoute>
    let maxFrames: Int
    let maxDelayMs: Double
    /// Stereo interleaved pre-stage buffer (`maxFrames` frames).
    let source: UnsafeMutablePointer<Float>

    init(layout: LaneLayout, sampleRate: Double, settings: (String) -> LaneSettings, maxDelayMs: Double = GroupMember.maxDelayMs, maxFrames: Int = 4096) {
        self.layout = layout
        self.maxFrames = max(1, maxFrames)
        self.maxDelayMs = maxDelayMs
        self.lanes = ContiguousArray(layout.lanes.map {
            LaneProcessor(deviceUID: $0.deviceUID, sampleRate: sampleRate, settings: settings($0.deviceUID), maxDelayMs: maxDelayMs, maxFrames: maxFrames)
        })
        laneCount = layout.lanes.count
        routes = .allocate(capacity: max(1, laneCount))
        for (i, lane) in layout.lanes.enumerated() {
            (routes + i).initialize(to: LaneRoute(bufferIndex: lane.bufferIndex, leftChannel: lane.leftChannel, rightChannel: lane.rightChannel))
        }
        source = .allocate(capacity: self.maxFrames * 2)
        source.initialize(repeating: 0, count: self.maxFrames * 2)
    }

    deinit {
        source.deallocate()
        routes.deinitialize(count: laneCount)
        routes.deallocate()
    }

    /// Carries the running state of the matching lanes of `old` into this set (same layout),
    /// so a set rebuilt for a larger delay ring continues the signal instead of starting silent.
    /// Called on the main thread while `old` may still render: the copy can miss a few
    /// frames written meanwhile, which is far shorter than the gap a cold ring would leave.
    func transplantState(from old: LaneSet) {
        for lane in lanes {
            if let source = old.lanes.first(where: { $0.deviceUID == lane.deviceUID }) {
                lane.transplant(from: source)
            }
        }
    }

    /// Main thread only.
    func apply(_ settings: (String) -> LaneSettings) {
        for lane in lanes { lane.apply(settings(lane.deviceUID)) }
    }

    /// True when some lane wants more delay than its ring holds (needs a bigger set).
    func needsLargerCapacity(_ settings: (String) -> LaneSettings) -> Bool {
        lanes.contains { lane in
            LaneProcessor.frames(forMs: settings(lane.deviceUID).delayMs, sampleRate: lane.sampleRate, limit: .max) > lane.maxDelayFrames
        }
    }

    /// Ring capacity for a set of lane settings: current largest delay plus 250 ms of
    /// headroom, at least 250 ms, at most the 1 s maximum.
    static func capacityMs(for settings: [LaneSettings]) -> Double {
        let largest = settings.map(\.delayMs).max() ?? 0
        return min(GroupMember.maxDelayMs, max(250, largest + 250))
    }
}

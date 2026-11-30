// FineTune/Audio/Bus/Core/AppStrip.swift
// BetterTune: one per-app strip of the bus core (design 4.2). The rest strip is the same type.
import Accelerate
import Foundation
import Synchronization

/// `tap (N ch) -> stereo-ize -> ramped gain (volume x boost x mute x gate) -> balance ->
/// app EQ -> app AU chain -> per-app leveler -> VU peak -> mix +=`.
///
/// Threads: `process` runs on the IO thread and never allocates, locks, logs or sends ObjC
/// messages. Parameters arrive through a `TripleBuffer` of POD snapshots; everything else
/// the main thread touches is an atomic. A strip whose input is silent (below -90 dBFS for
/// two blocks), whose ramps have settled and whose AU tails have elapsed is skipped: it
/// costs one level scan, keeps its leveler window fed with silence and adds nothing to the mix.
nonisolated final class AppStrip: @unchecked Sendable {
    /// Level below which input counts as silence for the skip rule (-90 dBFS).
    static let silenceThreshold: Float = 3.1622777e-5
    /// Blocks of silence required before a strip may be skipped.
    static let silentBlocksToSkip = 2
    /// Gain and balance ramp, `1 - exp(-1 / (rate * 0.030))` as in the legacy per-app tap.
    static let rampSeconds: Float = 0.030

    /// Main-thread only; the audio thread never reads it (`BusCore.relabel` may change it).
    private(set) var identity: BusAppIdentity
    let sampleRate: Double
    let maxFrames: Int

    // MARK: Main -> RT

    private let params: TripleBuffer<StripParams>
    private let auChainBits = Atomic<UInt>(0)
    /// Frames of silence an AU chain needs before the strip may be skipped (tails + latency).
    private let chainHorizon = Atomic<Int>(0)

    // MARK: RT -> main

    private let peakBits = Atomic<UInt32>(0)
    private let processedBlocks = Atomic<UInt64>(0)
    private let skippedBlocks = Atomic<UInt64>(0)

    // MARK: Main-thread bookkeeping

    private var chainOwner: AUChain?
    private var retiredChains: [AUChain] = []
    private var lastState = AppDSPState()
    private var gate: Float = 1

    // MARK: RT-only state

    private let scratch: UnsafeMutablePointer<Float>
    private let eq = BusEQ()
    private let leveler: BusLeveler
    private let rampCoefficient: Float
    private var targetGain: Float
    private var currentGain: Float
    private var targetBalanceL: Float = 1
    private var targetBalanceR: Float = 1
    private var currentBalanceL: Float = 1
    private var currentBalanceR: Float = 1
    private var silentBlocks = 0
    private var idleFrames = 0

    init(identity: BusAppIdentity, sampleRate: Double, maxFrames: Int = 4096, state: AppDSPState = AppDSPState()) {
        self.identity = identity
        self.sampleRate = sampleRate
        self.maxFrames = max(1, maxFrames)
        let initial = state.stripParams(sampleRate: sampleRate)
        params = TripleBuffer(initial: initial)
        scratch = .allocate(capacity: self.maxFrames * 2)
        scratch.initialize(repeating: 0, count: self.maxFrames * 2)
        leveler = BusLeveler(sampleRate: sampleRate)
        rampCoefficient = 1 - expf(-1 / (Float(max(sampleRate, 1)) * Self.rampSeconds))
        targetGain = initial.targetGain
        currentGain = initial.targetGain
        lastState = state
        adopt(initial)
        currentBalanceL = targetBalanceL
        currentBalanceR = targetBalanceR
    }

    deinit {
        params.destroy()
        scratch.deallocate()
    }

    // MARK: - Main thread

    /// Publishes new parameters. Main thread only.
    func apply(_ state: AppDSPState) {
        lastState = state
        params.publish(state.stripParams(sampleRate: sampleRate, gate: gate))
    }

    /// Strip gate (0...1), multiplied into the gain through the same ramp. Main thread only.
    func setGate(_ value: Float) {
        gate = value.isFinite ? min(max(value, 0), 1) : 1
        apply(lastState)
    }

    /// Installs (or removes) the app's AU chain. Retired chains stay alive until the strip
    /// is deallocated, so the audio thread can never touch freed memory. Main thread only.
    func setAUChain(_ chain: AUChain?) {
        if let old = chainOwner { retiredChains.append(old) }
        chainOwner = chain
        refreshChainHorizon()
        let bits = chain.map { UInt(bitPattern: Unmanaged.passUnretained($0).toOpaque()) } ?? 0
        auChainBits.store(bits, ordering: .releasing)
    }

    var auChain: AUChain? { chainOwner }

    func setIdentity(_ identity: BusAppIdentity) { self.identity = identity }

    /// Recomputes how long the chain needs after the input went silent. Call after plugin
    /// latency or tail changes. Main thread only.
    func refreshChainHorizon() {
        guard let chain = chainOwner else { chainHorizon.store(0, ordering: .relaxed); return }
        let total = chain.slots.reduce(0) { $0 + $1.tailFrames + $1.latencyFrames }
        chainHorizon.store(total, ordering: .relaxed)
    }

    /// Peak since the last call (linear, post-processing, pre-mix), then resets. Main thread.
    func consumePeak() -> Float {
        Float(bitPattern: peakBits.exchange(0, ordering: .relaxed))
    }

    /// Current leveler gain in dB, for meters and tests (a racy read of the audio thread's value).
    var levelerGainDb: Float { leveler.currentGainDb }

    var blocksProcessed: UInt64 { processedBlocks.load(ordering: .relaxed) }
    var blocksSkipped: UInt64 { skippedBlocks.load(ordering: .relaxed) }

    // MARK: - Audio thread

    /// Adopts the newest parameter snapshot, if any. Call once per callback.
    @inline(__always)
    func pollParameters() {
        if params.update() { adopt(params.current.pointee) }
    }

    private func adopt(_ p: StripParams) {
        targetGain = p.targetGain
        let b = BusBalance.gains(p.balance)
        targetBalanceL = b.left
        targetBalanceR = b.right
        withUnsafePointer(to: p.eq) { eq.adopt($0) }
        leveler.configure(p.leveler)
    }

    /// Processes one sub-block and adds the result to `mix` (interleaved stereo).
    ///
    /// - Parameters:
    ///   - input: This strip's tap buffer, already offset to the sub-block's first frame, or nil.
    ///   - channels: Interleaved channel count of `input`.
    ///   - availableFrames: Frames really present at `input` (0...frames); the rest counts as silence.
    ///   - frames: Sub-block length, at most `maxFrames`.
    func process(
        input: UnsafePointer<Float>?, channels: Int, availableFrames: Int, frames: Int,
        mix: UnsafeMutablePointer<Float>
    ) {
        let n = min(frames, maxFrames)
        guard n > 0 else { return }
        let avail = input == nil || channels < 1 ? 0 : min(max(availableFrames, 0), n)

        var inputSilent = true
        if let input, avail > 0 {
            var peak: Float = 0
            vDSP_maxmgv(input, 1, &peak, vDSP_Length(avail * channels))
            inputSilent = peak < Self.silenceThreshold
        }
        let muted = targetGain == 0 && currentGain == 0
        if inputSilent || muted {
            silentBlocks += 1
            idleFrames += n
        } else {
            silentBlocks = 0
            idleFrames = 0
        }
        let settled = currentGain == targetGain && currentBalanceL == targetBalanceL && currentBalanceR == targetBalanceR
        if settled && silentBlocks >= Self.silentBlocksToSkip && idleFrames >= chainHorizon.load(ordering: .relaxed) {
            leveler.feedSilence(frames: n)
            eq.clear()
            _ = peakBits.exchange(0, ordering: .relaxed)
            skippedBlocks.wrappingAdd(1, ordering: .relaxed)
            return
        }
        processedBlocks.wrappingAdd(1, ordering: .relaxed)

        // Stereo-ize (the missing tail of a short tap buffer counts as silence).
        if let input, avail > 0 {
            BusStereoize.fold(input, channels: channels, frames: avail, into: scratch)
        }
        if avail < n { memset(scratch + 2 * avail, 0, (n - avail) * 2 * MemoryLayout<Float>.size) }

        // A non-finite tap sample must not reach the filters.
        var sum: Float = 0
        vDSP_sve(scratch, 1, &sum, vDSP_Length(n * 2))
        if !sum.isFinite { memset(scratch, 0, n * 2 * MemoryLayout<Float>.size) }

        applyGainAndBalance(frames: n)

        eq.process(scratch, frames: n)
        let chainBits = auChainBits.load(ordering: .acquiring)
        if chainBits != 0, let raw = UnsafeRawPointer(bitPattern: chainBits) {
            Unmanaged<AUChain>.fromOpaque(raw)._withUnsafeGuaranteedRef { $0.render(interleaved: scratch, frames: n) }
        }
        leveler.process(scratch, frames: n)

        var peak: Float = 0
        vDSP_maxmgv(scratch, 1, &peak, vDSP_Length(n * 2))
        if peak.isFinite {
            publishPeak(peak)
            vDSP_vadd(mix, 1, scratch, 1, mix, 1, vDSP_Length(n * 2))
        }
    }

    @inline(__always)
    private func applyGainAndBalance(frames n: Int) {
        let k = rampCoefficient
        var gain = currentGain
        var balL = currentBalanceL
        var balR = currentBalanceR
        let tGain = targetGain, tL = targetBalanceL, tR = targetBalanceR
        if gain == tGain && balL == tL && balR == tR {
            let l = gain * balL, r = gain * balR
            if l != 1 || r != 1 {
                var i = 0
                while i < n { scratch[2 * i] *= l; scratch[2 * i + 1] *= r; i += 1 }
            }
            return
        }
        var i = 0
        while i < n {
            gain += (tGain - gain) * k
            balL += (tL - balL) * k
            balR += (tR - balR) * k
            scratch[2 * i] *= gain * balL
            scratch[2 * i + 1] *= gain * balR
            i += 1
        }
        gain = BusRamp.settle(gain, to: tGain, coefficient: k)
        balL = BusRamp.settle(balL, to: tL, coefficient: k)
        balR = BusRamp.settle(balR, to: tR, coefficient: k)
        currentGain = gain
        currentBalanceL = balL
        currentBalanceR = balR
    }

    @inline(__always)
    private func publishPeak(_ peak: Float) {
        let bits = peak.bitPattern
        var current = peakBits.load(ordering: .relaxed)
        while bits > current {
            let result = peakBits.compareExchange(expected: current, desired: bits, ordering: .relaxed)
            if result.exchanged { return }
            current = result.original
        }
    }

    // MARK: - State transplant (design 7.4)

    /// Copies ramp positions, EQ delay lines, the leveler envelope and the silence counters
    /// from the strip of the previous generation. Call from the old core's audio thread, or
    /// while neither renders.
    func transplant(from old: AppStrip) {
        currentGain = old.currentGain
        currentBalanceL = old.currentBalanceL
        currentBalanceR = old.currentBalanceR
        silentBlocks = old.silentBlocks
        idleFrames = old.idleFrames
        // Keep this strip's own EQ coefficients; only the delay lines carry over.
        eq.copyDelayLines(from: old.eq)
        leveler.copyState(from: old.leveler)
    }
}

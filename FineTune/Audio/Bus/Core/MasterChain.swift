// FineTune/Audio/Bus/Core/MasterChain.swift
// BetterTune: the master stage of a bus (design 4.3), run once per block on the mix.
import Accelerate
import Foundation
import Synchronization

/// `master gain/mute (incl. group master volume, generation gate) -> master EQ ->
/// master AU chain -> master leveler`. Loudness compensation is not here: it depends on each
/// device's listening level and lives in the lane.
nonisolated final class MasterChain: @unchecked Sendable {
    static let rampSeconds: Float = 0.010

    let sampleRate: Double
    let maxFrames: Int

    private let params: TripleBuffer<MasterParams>
    private let gateBits = Atomic<UInt32>(Float(1).bitPattern)
    private let auChainBits = Atomic<UInt>(0)
    private let peakBits = Atomic<UInt32>(0)

    private var chainOwner: AUChain?
    private var retiredChains: [AUChain] = []

    private let eq = BusEQ()
    private let leveler: BusLeveler
    private let rampCoefficient: Float
    private var targetGain: Float
    private var currentGain: Float
    /// Audio-thread only: false until the first block (or a transplant) has fixed the gain ramp position.
    private var gainPrimed = false

    /// Length of the fade-in after an IO restart (idle resume), in seconds.
    static let resumeFadeSeconds: Double = 0.006
    private let resumeFadeFrames: Int
    /// Set (any thread) while the IO is stopped; the next block starts a fade-in from silence.
    private let resumeFadeRequest = Atomic<Bool>(false)
    /// Audio-thread only: frames of the fade-in already played, `resumeFadeFrames` when none runs.
    private var resumeFadeDone: Int

    init(sampleRate: Double, maxFrames: Int = 4096, state: MasterDSPState = MasterDSPState()) {
        self.sampleRate = sampleRate
        self.maxFrames = max(1, maxFrames)
        let initial = state.masterParams(sampleRate: sampleRate)
        params = TripleBuffer(initial: initial)
        leveler = BusLeveler(sampleRate: sampleRate)
        rampCoefficient = 1 - expf(-1 / (Float(max(sampleRate, 1)) * Self.rampSeconds))
        targetGain = initial.targetGain
        currentGain = initial.targetGain
        resumeFadeFrames = max(1, Int(Self.resumeFadeSeconds * max(sampleRate, 1)))
        resumeFadeDone = resumeFadeFrames
        withUnsafePointer(to: initial.eq) { eq.adopt($0) }
        leveler.configure(initial.leveler)
    }

    deinit { params.destroy() }

    // MARK: Main thread

    func apply(_ state: MasterDSPState) {
        params.publish(state.masterParams(sampleRate: sampleRate))
    }

    /// Generation gate, 0 (silent warm-up or retiring) ... 1 (live). Ramped by the master gain.
    /// `snap` also jumps the ramp position to the gated target, so a core that has not rendered
    /// yet starts silent instead of ramping down from the initial gain. Only valid before the
    /// first render (the ramp position belongs to the audio thread).
    func setGate(_ gate: Float, snap: Bool = false) {
        let g = gate.isFinite ? min(max(gate, 0), 1) : 1
        gateBits.store(g.bitPattern, ordering: .relaxed)
        if snap { currentGain = targetGain * g }
    }

    var gate: Float { Float(bitPattern: gateBits.load(ordering: .relaxed)) }

    /// The IO stopped (idle suspension): the next block that renders fades in from silence over
    /// `resumeFadeSeconds`. Without it the first block steps from the stopped device's zeros
    /// straight to whatever sample the app is on, a click on every wake. Call while IO is
    /// stopped (or at least before it restarts); safe from any thread.
    func requestResumeFade() { resumeFadeRequest.store(true, ordering: .releasing) }

    func setAUChain(_ chain: AUChain?) {
        if let old = chainOwner { retiredChains.append(old) }
        chainOwner = chain
        let bits = chain.map { UInt(bitPattern: Unmanaged.passUnretained($0).toOpaque()) } ?? 0
        auChainBits.store(bits, ordering: .releasing)
    }

    var auChain: AUChain? { chainOwner }

    /// Latency of the master chain in frames; common to every lane (design 6.4).
    var latencyFrames: Int { chainOwner?.latencyFrames ?? 0 }

    func consumePeak() -> Float { Float(bitPattern: peakBits.exchange(0, ordering: .relaxed)) }

    // MARK: Audio thread

    @inline(__always)
    func pollParameters() {
        guard params.update() else { return }
        let p = params.current.pointee
        targetGain = p.targetGain
        withUnsafePointer(to: p.eq) { eq.adopt($0) }
        leveler.configure(p.leveler)
    }

    /// In place on the interleaved stereo mix.
    func process(_ mix: UnsafeMutablePointer<Float>, frames n: Int) {
        guard n > 0 else { return }
        let target = targetGain * Float(bitPattern: gateBits.load(ordering: .relaxed))
        if !gainPrimed {
            // A generation that starts gated must start silent, not ramp down from unity.
            gainPrimed = true
            currentGain = target
        }
        if resumeFadeRequest.load(ordering: .relaxed), resumeFadeRequest.exchange(false, ordering: .acquiring) {
            resumeFadeDone = 0
        }
        if resumeFadeDone < resumeFadeFrames {
            // Smoothstep from silence, per sample, ahead of the gain ramp and every filter.
            let total = Float(resumeFadeFrames)
            var i = 0
            while i < n && resumeFadeDone < resumeFadeFrames {
                let x = Float(resumeFadeDone) / total
                let g = x * x * (3 - 2 * x)
                mix[2 * i] *= g
                mix[2 * i + 1] *= g
                resumeFadeDone += 1
                i += 1
            }
        }
        var gain = currentGain
        if gain == target {
            if gain != 1 {
                var i = 0
                while i < n { mix[2 * i] *= gain; mix[2 * i + 1] *= gain; i += 1 }
            }
        } else {
            let k = rampCoefficient
            var i = 0
            while i < n {
                gain += (target - gain) * k
                mix[2 * i] *= gain
                mix[2 * i + 1] *= gain
                i += 1
            }
            gain = BusRamp.settle(gain, to: target, coefficient: k)
            currentGain = gain
        }
        eq.process(mix, frames: n)
        let chainBits = auChainBits.load(ordering: .acquiring)
        if chainBits != 0, let raw = UnsafeRawPointer(bitPattern: chainBits) {
            Unmanaged<AUChain>.fromOpaque(raw)._withUnsafeGuaranteedRef { $0.render(interleaved: mix, frames: n) }
        }
        leveler.process(mix, frames: n)

        var peak: Float = 0
        vDSP_maxmgv(mix, 1, &peak, vDSP_Length(n * 2))
        if !peak.isFinite {
            memset(mix, 0, n * 2 * MemoryLayout<Float>.size)
            eq.clear()
            leveler.reset()
            return
        }
        var current = peakBits.load(ordering: .relaxed)
        while peak.bitPattern > current {
            let result = peakBits.compareExchange(expected: current, desired: peak.bitPattern, ordering: .relaxed)
            if result.exchanged { break }
            current = result.original
        }
    }

    /// Copies the gain ramp position, EQ delay lines and leveler envelope (design 7.4).
    func transplant(from old: MasterChain) {
        // Never above what this core's own gate allows, so a gated warm-up stays silent.
        let target = targetGain * Float(bitPattern: gateBits.load(ordering: .relaxed))
        currentGain = min(old.currentGain, target)
        gainPrimed = true
        eq.copyDelayLines(from: old.eq)
        leveler.copyState(from: old.leveler)
    }
}

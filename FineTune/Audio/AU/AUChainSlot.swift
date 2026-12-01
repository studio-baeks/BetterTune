// FineTune/Audio/AU/AUChainSlot.swift
// BetterTune: one slot of an AU chain. Owns the render context, the latency-matched dry
// path and the real-time health logic (design 6.4, 9.3).
import Accelerate
import AudioToolbox
import Foundation
import os
import Synchronization

/// Counters of one slot, readable from any thread.
struct AUSlotHealth: Equatable, Sendable {
    var renderedBlocks: UInt64 = 0
    /// Blocks where the plugin failed validation and the dry block was used instead.
    var errorBlocks: UInt64 = 0
    /// Blocks that took longer than 70 percent of the IO cycle.
    var overloadBlocks: UInt64 = 0
    /// Blocks where the plugin was skipped because its tail had decayed.
    var idleSkippedBlocks: UInt64 = 0
    /// Times the slot switched itself to dry because of errors or overload.
    var autoBypassCount: Int = 0
    var lastRenderTicks: UInt64 = 0
    var maxRenderTicks: UInt64 = 0
    var isFaulted = false
    /// OSStatus of the most recent failed render (0 when none failed).
    var lastErrorStatus: Int32 = 0
    /// Offloaded slots: blocks whose result was not there in time (dry was used).
    var offloadMisses: UInt64 = 0
    var faultCause: AUFaultCause = .none

    /// Design 9.6 item 4: three auto-bypasses in one session disable the slot.
    var isUnstable: Bool { autoBypassCount >= AUChainSlot.unstableAutoBypassCount }
}

/// Why a slot latched its fault (shown as the reason of the failed badge).
enum AUFaultCause: UInt8, Sendable {
    case none, renderError, invalidOutput, tooSlow, timedOut

    var reason: String {
        switch self {
        case .none: "no fault"
        case .renderError: "the plugin returned an error"
        case .invalidOutput: "the plugin produced invalid audio"
        case .tooSlow: "the plugin was too slow for the audio cycle"
        case .timedOut: "the plugin did not answer in time"
        }
    }
}

/// One plugin position in an `AUChain`.
///
/// Threads: the initialisers, setters and `refreshLatency` run on a control thread. `process`
/// runs on the audio thread and does not allocate, lock, log or message Objective-C
/// objects; the plugin renders through the C shim. Everything the two sides share is an
/// `Atomic`. Bypass is done by the host: the dry path is delayed by the plugin's latency so
/// toggling bypass neither combs nor shifts alignment (design 6.4), with a 10 ms crossfade.
final class AUChainSlot: @unchecked Sendable {
    static let fadeSeconds = 0.010
    /// Longest plugin latency the dry path can match.
    static let maxLatencySeconds = 0.5
    static let errorWindowBlocks = 50
    static let errorsPerWindowLimit = 3
    static let overloadStreakLimit = 8
    static let overloadFraction = 0.7
    static let peakLimit: Float = 100
    static let unstableAutoBypassCount = 3
    /// Level below which input counts as silence for the tail rule (about -180 dBFS).
    static let silenceThreshold: Float = 1e-9

    let id: UUID
    let sampleRate: Double
    let maxFrames: Int
    let host: AUHost?
    /// Control-thread copy of the persisted state. `fullState` is refreshed by `captureState`.
    private(set) var state: AUSlotState

    // MARK: Shared with the audio thread

    private let userBypass: Atomic<Bool>
    private let enabled: Atomic<Bool>
    private let faulted = Atomic<Bool>(false)
    private let latency: Atomic<Int>
    private let tail: Atomic<Int>
    private let renderedBlocks = Atomic<UInt64>(0)
    private let errorBlocks = Atomic<UInt64>(0)
    private let overloadBlocks = Atomic<UInt64>(0)
    private let idleSkippedBlocks = Atomic<UInt64>(0)
    private let autoBypasses = Atomic<Int>(0)
    private let maxTicks = Atomic<UInt64>(0)
    private let lastError = Atomic<Int32>(0)
    /// Mach time at which the current plugin call started, 0 outside a call (design 9.6 item 3).
    private let inRenderSince = Atomic<UInt64>(0)
    private let causeStore = Atomic<UInt8>(0)
    private let missBlocks = Atomic<UInt64>(0)

    // MARK: Fixed resources

    private let context: OpaquePointer?
    private let abl: UnsafeMutablePointer<AudioBufferList>
    private let timestamp: UnsafeMutablePointer<AudioTimeStamp>
    private let ring: UnsafeMutablePointer<Float>
    private let ringFrames: Int
    private let ringMask: Int
    private let maxLatencyFrames: Int
    private let fadeStep: Float
    private let ticksPerFrame: Double
    /// Offloaded slots only: the worker pipeline and the one block it adds (design 9.6).
    private let pipeline: AUOffloadPipeline?
    let pipelineFrames: Int

    // MARK: Audio-thread state

    private var writePosition = 0
    private(set) var wetGain: Float
    private var idleFrames = 0
    private var windowBlocks = 0
    private var windowErrors = 0
    private var overloadStreak = 0
    private var pipelineSeq: UInt64 = 0
    private var pipelinePrimed = false
    private var smoothPrimed = false
    private var smoothSubstituted = false
    private var smoothLastL: Float = 0
    private var smoothLastR: Float = 0
    private var smoothOffL: Float = 0
    private var smoothOffR: Float = 0
    private var smoothRemaining = 0

    // MARK: Creation

    /// A slot around an allocated plugin. `startSettled` skips the fade-in (state restore);
    /// live insertion keeps it so the plugin crossfades in.
    ///
    /// - Parameter offloadFrames: when set, the plugin renders on a worker thread and the slot
    ///   adds one IO block (this many frames) of latency (design 9.6).
    convenience init(host: AUHost, state: AUSlotState, startSettled: Bool = false,
                     offloadFrames: Int? = nil, workgroup: IOWorkgroup? = nil,
                     startsWorker: Bool = true) throws {
        guard host.isAllocated else { throw AUHostError.notAllocated }
        var state = state
        state.latencyFrames = host.latencyFrames
        self.init(state: state, host: host, source: .unit(host.audioUnit), latencyFrames: host.latencyFrames,
                  tailFrames: host.tailFrames, sampleRate: host.sampleRate, maxFrames: host.maxFrames,
                  startSettled: startSettled, offloadFrames: offloadFrames, workgroup: workgroup,
                  startsWorker: startsWorker)
    }

    /// Offloaded slot around a bare render block (tests with fault-injection plugins). `host`
    /// only says who owns the unit the block belongs to, so teardown can be checked.
    convenience init(renderBlock: @escaping AURenderBlock, state: AUSlotState, latencyFrames: Int = 0,
                     tailFrames: Int = 0, sampleRate: Double, maxFrames: Int, startSettled: Bool = false,
                     offloadFrames: Int, startsWorker: Bool, workgroup: IOWorkgroup? = nil, host: AUHost? = nil) {
        self.init(state: state, host: host, source: .block(renderBlock), latencyFrames: latencyFrames,
                  tailFrames: tailFrames, sampleRate: sampleRate, maxFrames: maxFrames,
                  startSettled: startSettled, offloadFrames: offloadFrames, workgroup: workgroup,
                  startsWorker: startsWorker)
    }

    /// A slot around a bare render block. Used by tests to inject faulty plugins.
    convenience init(renderBlock: @escaping AURenderBlock, state: AUSlotState, latencyFrames: Int = 0,
                     tailFrames: Int = 0, sampleRate: Double, maxFrames: Int, startSettled: Bool = false) {
        self.init(state: state, host: nil, source: .block(renderBlock), latencyFrames: latencyFrames,
                  tailFrames: tailFrames, sampleRate: sampleRate, maxFrames: maxFrames,
                  startSettled: startSettled)
    }

    /// A placeholder for a plugin that is missing or could not be loaded. It passes audio
    /// through, delayed by the latency the plugin last reported so alignment does not move.
    convenience init(placeholder state: AUSlotState, sampleRate: Double, maxFrames: Int) {
        self.init(state: state, host: nil, source: .none, latencyFrames: state.latencyFrames,
                  tailFrames: 0, sampleRate: sampleRate, maxFrames: maxFrames, startSettled: true)
    }

    private enum RenderSource {
        case unit(AUAudioUnit)
        case block(AURenderBlock)
        case none
    }

    private init(state: AUSlotState, host: AUHost?, source: RenderSource, latencyFrames: Int,
                 tailFrames: Int, sampleRate: Double, maxFrames: Int, startSettled: Bool,
                 offloadFrames: Int? = nil, workgroup: IOWorkgroup? = nil, startsWorker: Bool = true) {
        precondition(sampleRate > 0 && maxFrames > 0)
        self.id = state.id
        self.state = state
        self.host = host
        self.sampleRate = sampleRate
        self.maxFrames = maxFrames
        self.userBypass = Atomic(state.isBypassed)
        self.enabled = Atomic(state.isEnabled)

        let maxLatency = Int((Self.maxLatencySeconds * sampleRate).rounded(.up))
        var capacity = 1
        while capacity < maxLatency + maxFrames { capacity <<= 1 }
        self.ringFrames = capacity
        self.ringMask = capacity - 1
        self.maxLatencyFrames = capacity - maxFrames
        let pipelineLatency = offloadFrames.map { min(max(1, $0), maxFrames) } ?? 0
        self.pipelineFrames = pipelineLatency
        self.latency = Atomic(min(max(0, latencyFrames) + pipelineLatency, capacity - maxFrames))
        self.tail = Atomic(max(0, tailFrames))

        ring = .allocate(capacity: 2 * capacity)
        ring.initialize(repeating: 0, count: 2 * capacity)
        let ablBytes = MemoryLayout<AudioBufferList>.size + MemoryLayout<AudioBuffer>.stride
        let raw = UnsafeMutableRawPointer.allocate(byteCount: ablBytes, alignment: 16)
        raw.initializeMemory(as: UInt8.self, repeating: 0, count: ablBytes)
        abl = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        abl.pointee.mNumberBuffers = 2
        timestamp = .allocate(capacity: 1)
        timestamp.initialize(to: AudioTimeStamp())
        timestamp.pointee.mRateScalar = 1
        timestamp.pointee.mFlags = [.sampleTimeValid, .hostTimeValid]

        fadeStep = Float(1.0 / max(1.0, (Self.fadeSeconds * sampleRate).rounded()))
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let ticksPerSecond = 1e9 * Double(timebase.denom) / Double(max(1, timebase.numer))
        ticksPerFrame = ticksPerSecond / sampleRate

        switch source {
        case .unit(let unit): context = bt_au_context_create_for_unit(unit, UInt32(maxFrames))
        case .block(let block): context = bt_au_context_create(block, UInt32(maxFrames))
        case .none: context = nil
        }
        if let context, offloadFrames != nil {
            pipeline = AUOffloadPipeline(context: context, maxFrames: maxFrames, startsThread: startsWorker,
                                         workgroup: workgroup)
        } else {
            pipeline = nil
        }
        let wantsWet = context != nil && state.isEnabled && !state.isBypassed
        wetGain = (startSettled && wantsWet) ? 1 : 0
    }

    deinit {
        // A worker stuck inside the plugin still uses the context: leak it rather than free it.
        if let pipeline, !pipeline.stop() {
            _ = Unmanaged.passRetained(pipeline)
            // The worker is still inside the plugin: releasing the host would deallocate the
            // unit's render resources under it (use after free, or a hang on an XPC unit).
            if let host { _ = Unmanaged.passRetained(host) }
        } else {
            bt_au_context_destroy(context)
        }
        ring.deallocate()
        UnsafeMutableRawPointer(abl).deallocate()
        timestamp.deallocate()
    }

    // MARK: Control-thread API

    /// False for placeholders and for slots whose render context could not be created.
    var hasPlugin: Bool { context != nil }

    /// Control thread, before the slot is inserted into a live chain: the wet path fades in
    /// instead of appearing at full gain (a slot built with `startSettled` for a generation that
    /// went live without waiting for it).
    func restartFadeIn() { wetGain = 0 }

    var latencyFrames: Int { latency.load(ordering: .relaxed) }
    var tailFrames: Int { tail.load(ordering: .relaxed) }
    var isBypassed: Bool { userBypass.load(ordering: .relaxed) }
    var isEnabled: Bool { enabled.load(ordering: .relaxed) }
    var isFaulted: Bool { faulted.load(ordering: .relaxed) }
    /// Control thread: the runtime has seen this slot's latched fault.
    var faultAcknowledged = false
    /// Control thread: when the runtime put this instance into its chain (its clock).
    var createdAt: TimeInterval = 0
    var isOffloaded: Bool { pipeline != nil }
    var faultCause: AUFaultCause { AUFaultCause(rawValue: causeStore.load(ordering: .relaxed)) ?? .none }
    /// Worker pipeline of an offloaded slot (tests drive it by hand).
    var offloadPipeline: AUOffloadPipeline? { pipeline }

    func setBypass(_ bypass: Bool) {
        state.isBypassed = bypass
        userBypass.store(bypass, ordering: .relaxed)
    }

    func setEnabled(_ isEnabled: Bool) {
        state.isEnabled = isEnabled
        enabled.store(isEnabled, ordering: .relaxed)
    }

    /// Clears a latched fault so the plugin may run again. A slot that has auto-bypassed
    /// `unstableAutoBypassCount` times this session stays disabled (design 9.6 item 4) unless
    /// `force` is set, which is the user's explicit "try again" and also resets the count.
    /// Returns whether the fault was cleared.
    @discardableResult
    func clearFault(force: Bool = false) -> Bool {
        if force { autoBypasses.store(0, ordering: .relaxed) }
        if autoBypasses.load(ordering: .relaxed) >= Self.unstableAutoBypassCount { return false }
        faulted.store(false, ordering: .relaxed)
        return true
    }

    /// Re-reads latency and tail from the plugin (it may change after a parameter edit).
    func refreshLatency() {
        guard let host else { return }
        let frames = min(host.latencyFrames, maxLatencyFrames - pipelineFrames)
        latency.store(frames + pipelineFrames, ordering: .relaxed)
        tail.store(host.tailFrames, ordering: .relaxed)
        state.latencyFrames = frames
    }

    /// Updates `state.fullState` from the plugin. Placeholders keep their stored state.
    @discardableResult
    func captureState() -> AUSlotState {
        if let host, let data = try? host.saveState() { state.fullState = data }
        return state
    }

    var health: AUSlotHealth {
        AUSlotHealth(renderedBlocks: renderedBlocks.load(ordering: .relaxed),
                     errorBlocks: errorBlocks.load(ordering: .relaxed),
                     overloadBlocks: overloadBlocks.load(ordering: .relaxed),
                     idleSkippedBlocks: idleSkippedBlocks.load(ordering: .relaxed),
                     autoBypassCount: autoBypasses.load(ordering: .relaxed),
                     lastRenderTicks: context.map { bt_au_last_render_ticks($0) } ?? 0,
                     maxRenderTicks: maxTicks.load(ordering: .relaxed),
                     isFaulted: faulted.load(ordering: .relaxed),
                     lastErrorStatus: lastError.load(ordering: .relaxed),
                     offloadMisses: missBlocks.load(ordering: .relaxed),
                     faultCause: faultCause)
    }

    /// Mach time at which the plugin call in progress started, or 0 when none is running. The
    /// Sentinel reads this from another thread to flag a plugin that hangs inside a render.
    var renderingSinceTicks: UInt64 { inRenderSince.load(ordering: .relaxed) }

    /// Number of times the plugin pulled its input through the shim.
    var shimPullCount: UInt64 { context.map { bt_au_pull_count($0) } ?? 0 }

    /// Number of times the plugin was rendered through the shim.
    var shimRenderCount: UInt64 { context.map { bt_au_render_count($0) } ?? 0 }

    // MARK: Audio-thread API

    /// True when `process` would return the input untouched and without side effects, so the
    /// chain can skip the whole block.
    @inline(__always)
    final var isInert: Bool {
        wetGain == 0 && latency.load(ordering: .relaxed) == 0 && !wantsWet()
    }

    @inline(__always)
    private final func wantsWet() -> Bool {
        context != nil && enabled.load(ordering: .relaxed)
            && !userBypass.load(ordering: .relaxed) && !faulted.load(ordering: .relaxed)
    }

    /// Processes one block of `frames` (at most `maxFrames`) planar stereo.
    ///
    /// - Returns: true when the result is in `outL`/`outR`; false when it is the input
    ///   itself, unchanged (nothing was written to `out` or `dry`).
    /// - Parameter dryL/dryR: scratch planes, `maxFrames` each.
    final func process(inL: UnsafePointer<Float>, inR: UnsafePointer<Float>,
                       outL: UnsafeMutablePointer<Float>, outR: UnsafeMutablePointer<Float>,
                       dryL: UnsafeMutablePointer<Float>, dryR: UnsafeMutablePointer<Float>,
                       frames: Int, sampleTime: Double) -> Bool {
        let delay = latency.load(ordering: .relaxed)
        let target: Float = wantsWet() ? 1 : 0

        // Steady dry: nothing to render, only the latency-matched delay.
        if target == 0 && wetGain == 0 {
            idleFrames = 0
            pipelinePrimed = false
            smoothPrimed = false
            if delay == 0 { return false }
            ringWrite(inL, inR, frames: frames)
            ringRead(outL, outR, frames: frames, delay: delay)
            writePosition &+= frames
            return true
        }

        // The plugin renders this block (or is fading). The dry copy is written first because
        // a plugin may process its input buffer in place.
        ringWrite(inL, inR, frames: frames)

        let silent = isSilent(inL, frames) && isSilent(inR, frames)
        idleFrames = silent ? idleFrames &+ frames : 0
        var useDry = false
        if idleFrames > tail.load(ordering: .relaxed) &+ delay &+ frames {
            // The tail has decayed: the plugin would only output silence.
            outL.update(repeating: 0, count: frames)
            outR.update(repeating: 0, count: frames)
            idleSkippedBlocks.wrappingAdd(1, ordering: .relaxed)
            pipelinePrimed = false
            smoothPrimed = false
        } else {
            useDry = !renderPlugin(inL, inR, outL, outR, frames: frames, sampleTime: sampleTime, delay: delay)
        }

        let startGain = wetGain
        let endGain: Float
        if useDry {
            // Error: dry for this block, and the slot stays dry until the fault is cleared
            // when it latched, so there is no step back to a suspect output.
            ringRead(outL, outR, frames: frames, delay: delay)
            endGain = faulted.load(ordering: .relaxed) ? 0 : startGain
            wetGain = endGain
        } else if startGain == target {
            endGain = target
        } else {
            endGain = target > startGain
                ? min(target, startGain + fadeStep * Float(frames))
                : max(target, startGain - fadeStep * Float(frames))
            ringRead(dryL, dryR, frames: frames, delay: delay)
            crossfade(wet: outL, dry: dryL, frames: frames, from: startGain, step: target > startGain ? fadeStep : -fadeStep, limit: target)
            crossfade(wet: outR, dry: dryR, frames: frames, from: startGain, step: target > startGain ? fadeStep : -fadeStep, limit: target)
            wetGain = endGain
        }
        if pipeline != nil { smoothSourceChange(outL, outR, frames: frames, substituted: useDry) }
        writePosition &+= frames
        return true
    }

    /// Offloaded slots: when the output switches between the plugin's result and the dry
    /// substitute (a miss, or the recovery after one), the two signals differ at the seam. The
    /// difference is added back and decays over the fade time, so there is no step (10 ms).
    private final func smoothSourceChange(_ outL: UnsafeMutablePointer<Float>, _ outR: UnsafeMutablePointer<Float>,
                                          frames: Int, substituted: Bool) {
        let fadeFrames = max(1, Int((Self.fadeSeconds * sampleRate).rounded()))
        if smoothPrimed && substituted != smoothSubstituted {
            smoothOffL = smoothLastL - outL[0]
            smoothOffR = smoothLastR - outR[0]
            smoothRemaining = fadeFrames
        }
        if smoothRemaining > 0 {
            var i = 0
            let scale = 1 / Float(fadeFrames)
            while i < frames && smoothRemaining > 0 {
                let w = Float(smoothRemaining) * scale
                outL[i] += smoothOffL * w
                outR[i] += smoothOffR * w
                smoothRemaining -= 1
                i += 1
            }
        }
        smoothLastL = outL[frames - 1]
        smoothLastR = outR[frames - 1]
        smoothSubstituted = substituted
        smoothPrimed = true
    }

    /// Offloaded plugin: hands this block to the worker and takes the previous block's result.
    /// Returns false (dry substitute) when that result is not there; the IO proc never waits.
    private final func renderOffloaded(_ pipeline: AUOffloadPipeline,
                                       _ inL: UnsafePointer<Float>, _ inR: UnsafePointer<Float>,
                                       _ outL: UnsafeMutablePointer<Float>, _ outR: UnsafeMutablePointer<Float>,
                                       frames: Int) -> Bool {
        pipelineSeq &+= 1
        let seq = pipelineSeq
        let queued = pipeline.submit(left: inL, right: inR, frames: frames, seq: seq)
        let expectResult = pipelinePrimed
        pipelinePrimed = queued
        var ok = false
        if expectResult {
            ok = pipeline.fetch(seq: seq &- 1, frames: frames, left: outL, right: outR) == .result
        }
        guard expectResult else { return false }
        renderedBlocks.wrappingAdd(1, ordering: .relaxed)
        windowBlocks &+= 1
        if !ok {
            missBlocks.wrappingAdd(1, ordering: .relaxed)
            errorBlocks.wrappingAdd(1, ordering: .relaxed)
            windowErrors &+= 1
            if windowErrors >= Self.errorsPerWindowLimit { latchFault(.timedOut) }
        }
        if windowBlocks >= Self.errorWindowBlocks { windowBlocks = 0; windowErrors = 0 }
        return ok
    }

    /// Renders the plugin into `out`. Returns false when the block failed validation.
    private final func renderPlugin(_ inL: UnsafePointer<Float>, _ inR: UnsafePointer<Float>,
                                    _ outL: UnsafeMutablePointer<Float>, _ outR: UnsafeMutablePointer<Float>,
                                    frames: Int, sampleTime: Double, delay: Int) -> Bool {
        guard let context else { return false }
        if let pipeline { return renderOffloaded(pipeline, inL, inR, outL, outR, frames: frames) }
        bt_au_set_input(context, inL, inR)
        let list = UnsafeMutableAudioBufferListPointer(abl)
        let bytes = UInt32(frames * MemoryLayout<Float>.size)
        list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: bytes, mData: outL)
        list[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: bytes, mData: outR)
        timestamp.pointee.mSampleTime = sampleTime
        let hostTime = mach_absolute_time()
        timestamp.pointee.mHostTime = hostTime

        inRenderSince.store(hostTime, ordering: .relaxed)
        let status = bt_au_render(context, UInt32(frames), timestamp, abl)
        inRenderSince.store(0, ordering: .relaxed)
        renderedBlocks.wrappingAdd(1, ordering: .relaxed)
        let ticks = bt_au_last_render_ticks(context)
        if ticks > maxTicks.load(ordering: .relaxed) { maxTicks.store(ticks, ordering: .relaxed) }

        // Plugins may substitute their own buffers: re-read the pointers.
        var ok = status == noErr
        if ok {
            if let left = list[0].mData?.assumingMemoryBound(to: Float.self), left != outL {
                outL.update(from: left, count: frames)
            }
            if let right = list[1].mData?.assumingMemoryBound(to: Float.self), right != outR {
                outR.update(from: right, count: frames)
            }
            ok = isSane(outL, frames) && isSane(outR, frames)
        }

        // Error window: three bad blocks in 50 latch a fault (design 9.3).
        windowBlocks &+= 1
        if !ok {
            if status != noErr { lastError.store(status, ordering: .relaxed) }
            errorBlocks.wrappingAdd(1, ordering: .relaxed)
            windowErrors &+= 1
            if windowErrors >= Self.errorsPerWindowLimit { latchFault(status != noErr ? .renderError : .invalidOutput) }
        }
        if windowBlocks >= Self.errorWindowBlocks { windowBlocks = 0; windowErrors = 0 }

        // Overload: more than 70 percent of the cycle for 8 consecutive blocks.
        if Double(ticks) > Self.overloadFraction * Double(frames) * ticksPerFrame {
            overloadBlocks.wrappingAdd(1, ordering: .relaxed)
            overloadStreak &+= 1
            if overloadStreak >= Self.overloadStreakLimit { latchFault(.tooSlow) }
        } else {
            overloadStreak = 0
        }
        return ok
    }

    private final func latchFault(_ cause: AUFaultCause) {
        guard !faulted.exchange(true, ordering: .relaxed) else { return }
        causeStore.store(cause.rawValue, ordering: .relaxed)
        autoBypasses.wrappingAdd(1, ordering: .relaxed)
        windowBlocks = 0
        windowErrors = 0
        overloadStreak = 0
    }

    // MARK: Helpers (audio thread)

    @inline(__always)
    private final func isSane(_ plane: UnsafePointer<Float>, _ frames: Int) -> Bool {
        var sum: Float = 0
        vDSP_sve(plane, 1, &sum, vDSP_Length(frames))
        guard sum.isFinite else { return false }
        var peak: Float = 0
        vDSP_maxmgv(plane, 1, &peak, vDSP_Length(frames))
        return peak <= Self.peakLimit
    }

    @inline(__always)
    private final func isSilent(_ plane: UnsafePointer<Float>, _ frames: Int) -> Bool {
        var peak: Float = 0
        vDSP_maxmgv(plane, 1, &peak, vDSP_Length(frames))
        return peak <= Self.silenceThreshold
    }

    @inline(__always)
    private final func ringWrite(_ left: UnsafePointer<Float>, _ right: UnsafePointer<Float>, frames: Int) {
        let start = writePosition & ringMask
        let first = min(frames, ringFrames - start)
        (ring + start).update(from: left, count: first)
        (ring + ringFrames + start).update(from: right, count: first)
        if first < frames {
            ring.update(from: left + first, count: frames - first)
            (ring + ringFrames).update(from: right + first, count: frames - first)
        }
    }

    /// Reads the block that was written `delay` frames before the current one.
    @inline(__always)
    private final func ringRead(_ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>,
                                frames: Int, delay: Int) {
        let start = (writePosition &- delay) & ringMask
        let first = min(frames, ringFrames - start)
        left.update(from: ring + start, count: first)
        right.update(from: ring + ringFrames + start, count: first)
        if first < frames {
            (left + first).update(from: ring, count: frames - first)
            (right + first).update(from: ring + ringFrames, count: frames - first)
        }
    }

    /// `wet = dry + g * (wet - dry)` with `g` ramping from `from` by `step` per sample.
    @inline(__always)
    private final func crossfade(wet: UnsafeMutablePointer<Float>, dry: UnsafePointer<Float>, frames: Int,
                                 from: Float, step: Float, limit: Float) {
        var gain = from
        var i = 0
        while i < frames {
            gain += step
            if step > 0 { if gain > limit { gain = limit } } else if gain < limit { gain = limit }
            wet[i] = dry[i] + gain * (wet[i] - dry[i])
            i += 1
        }
    }
}

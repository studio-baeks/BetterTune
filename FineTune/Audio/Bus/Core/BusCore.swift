// FineTune/Audio/Bus/Core/BusCore.swift
// BetterTune: the per-generation real-time graph of a bus (design 4.1).
import AudioToolbox
import Accelerate
import Foundation
import Synchronization

/// Commands and events of a core's `ParamMailbox` (design 5, 7.4).
nonisolated enum BusCoreMailbox {
    /// Command: copy this core's state into the core whose address is in `a`. `tag` is a token
    /// echoed in the completion event.
    static let transplantCommand: UInt32 = 1
    /// Event: the transplant with token `tag` finished.
    static let transplantDoneEvent: UInt32 = 1
}

/// The per-generation RT graph: preallocated stereo mix buffer, one `AppStrip` per slot plus
/// an optional rest strip, one `MasterChain`, one `LaneChain` per device.
///
/// ```
/// render(input ABL (taps as trailing buffers), output ABL, frames):
///   zero outputs; poll parameters; per sub-block of at most maxFrames:
///     mix = 0; mix += strip[s](tap buffer of slot s); mix += rest;
///     master(mix); lane[l](mix) -> output buffer of lane l
/// ```
///
/// Threading: `render` is the only audio-thread entry point. Every other method is for the
/// main thread (build, parameter updates, AU chains, PDC). Strips, lanes and the master are
/// held in raw `Unmanaged` tables so the audio thread does no reference counting.
nonisolated final class BusCore: @unchecked Sendable {
    nonisolated struct Config: Sendable {
        var sampleRate: Double
        var maxFrames = 4096
        var slotMap: SlotMap
        var layout: LaneLayout
        var maxDelayMs = GroupMember.maxDelayMs
        /// Stream of BetterTune's own sounds summed into the mix (nil = none). The core reads it
        /// only while `internalSource.currentOwner == core.internalToken`.
        var internalSource: BusInternalSource?

        init(sampleRate: Double, maxFrames: Int = 4096, slotMap: SlotMap, layout: LaneLayout,
             maxDelayMs: Double = GroupMember.maxDelayMs, internalSource: BusInternalSource? = nil) {
            self.internalSource = internalSource
            self.sampleRate = sampleRate
            self.maxFrames = maxFrames
            self.slotMap = slotMap
            self.layout = layout
            self.maxDelayMs = maxDelayMs
        }
    }

    /// Design capacities (4.1).
    static let maxSlots = 32
    static let maxLanes = 8

    let config: Config
    let sampleRate: Double
    let maxFrames: Int
    let loadMeter = BusLoadMeter()
    let mailbox: ParamMailbox

    let master: MasterChain
    let restStrip: AppStrip?
    let strips: ContiguousArray<AppStrip>
    let lanes: ContiguousArray<LaneChain>

    // Raw tables for the audio thread.
    private let stripTable: UnsafeMutablePointer<Unmanaged<AppStrip>>
    private let stripTapIndex: UnsafeMutablePointer<Int>
    private let laneTable: UnsafeMutablePointer<Unmanaged<LaneChain>>
    private let laneRoutes: UnsafeMutablePointer<LaneRoute>
    private let stripCount: Int
    private let laneCount: Int
    private let tapCount: Int
    private let restTapIndex: Int
    private let mix: UnsafeMutablePointer<Float>

    /// Internal source (design: BetterTune's own sounds). `internalScratch` holds one block.
    let internalSource: BusInternalSource?
    private let internalRef: Unmanaged<BusInternalSource>?
    private let internalScratch: UnsafeMutablePointer<BusStereoFrame>
    /// Identity under which this core may read the internal source.
    let internalToken: UInt64 = BusCore.nextToken()
    /// One bit per lane: the device is gone, the lane is skipped (output stays zero).
    private let deadLanes = Atomic<UInt32>(0)
    /// 0 planned, 1 cancelled (the controller gave up waiting), 2 copying on the old audio thread.
    private let transplantState = Atomic<UInt32>(0)

    private static let tokenCounter = Atomic<UInt64>(0)
    private static func nextToken() -> UInt64 { tokenCounter.add(1, ordering: .relaxed).newValue }

    /// Transplant plan, filled on the main thread: for each strip of this core the index of
    /// the strip of the old core to take state from (-1 none); same for lanes; rest strip.
    private let stripSource: UnsafeMutablePointer<Int>
    private let laneSource: UnsafeMutablePointer<Int>
    private var restPaired = false
    private var plannedOld: ObjectIdentifier?

    private var stripIndex: [BusAppIdentity: Int]
    private let laneIndex: [String: Int]

    @MainActor
    init(config: Config, store: BusParamStore) {
        self.config = config
        sampleRate = config.sampleRate
        let frames = max(1, config.maxFrames)
        maxFrames = frames
        mailbox = ParamMailbox()!

        // Strips, in slot-map order. Duplicates and overflow beyond the design capacity are ignored.
        var built: [AppStrip] = []
        var taps: [Int] = []
        var index: [BusAppIdentity: Int] = [:]
        for entry in config.slotMap.entries where built.count < Self.maxSlots && index[entry.identity] == nil {
            index[entry.identity] = built.count
            built.append(AppStrip(identity: entry.identity, sampleRate: config.sampleRate, maxFrames: frames,
                                  state: store.app(entry.identity)))
            taps.append(entry.tapIndex)
        }
        strips = ContiguousArray(built)
        stripIndex = index
        stripCount = built.count
        stripTable = .allocate(capacity: max(1, built.count))
        stripTapIndex = .allocate(capacity: max(1, built.count))
        stripSource = .allocate(capacity: max(1, built.count))
        for (i, strip) in built.enumerated() {
            (stripTable + i).initialize(to: Unmanaged.passUnretained(strip))
            (stripTapIndex + i).initialize(to: taps[i])
            (stripSource + i).initialize(to: -1)
        }

        if let rest = config.slotMap.restTapIndex {
            restStrip = AppStrip(identity: BusParamStore.restIdentity, sampleRate: config.sampleRate, maxFrames: frames,
                                 state: store.app(BusParamStore.restIdentity))
            restTapIndex = rest
        } else {
            restStrip = nil
            restTapIndex = -1
        }
        tapCount = config.slotMap.tapCount

        master = MasterChain(sampleRate: config.sampleRate, maxFrames: frames, state: store.master)

        var laneBuilt: [LaneChain] = []
        var laneIdx: [String: Int] = [:]
        for lane in config.layout.lanes where laneBuilt.count < Self.maxLanes && laneIdx[lane.deviceUID] == nil {
            laneIdx[lane.deviceUID] = laneBuilt.count
            laneBuilt.append(LaneChain(lane: lane, sampleRate: config.sampleRate, state: store.lane(lane.deviceUID),
                                       maxDelayMs: config.maxDelayMs, maxFrames: frames))
        }
        lanes = ContiguousArray(laneBuilt)
        laneIndex = laneIdx
        laneCount = laneBuilt.count
        laneTable = .allocate(capacity: max(1, laneBuilt.count))
        laneRoutes = .allocate(capacity: max(1, laneBuilt.count))
        laneSource = .allocate(capacity: max(1, laneBuilt.count))
        for (i, lane) in laneBuilt.enumerated() {
            (laneTable + i).initialize(to: Unmanaged.passUnretained(lane))
            (laneRoutes + i).initialize(to: lane.route)
            (laneSource + i).initialize(to: -1)
        }

        mix = .allocate(capacity: frames * 2)
        mix.initialize(repeating: 0, count: frames * 2)

        internalSource = config.internalSource
        internalRef = config.internalSource.map { Unmanaged.passUnretained($0) }
        internalScratch = .allocate(capacity: config.internalSource == nil ? 1 : frames)
        internalScratch.initialize(repeating: BusStereoFrame(left: 0, right: 0), count: config.internalSource == nil ? 1 : frames)

        store.attach(self)
    }

    deinit {
        stripTable.deallocate()
        stripTapIndex.deallocate()
        stripSource.deallocate()
        laneTable.deallocate()
        laneRoutes.deallocate()
        laneSource.deallocate()
        mix.deallocate()
        internalScratch.deallocate()
        mailbox.destroy()
    }

    // MARK: - Main thread: parameters

    func applyApp(_ identity: BusAppIdentity, _ state: AppDSPState) {
        if identity == BusParamStore.restIdentity { restStrip?.apply(state); return }
        if let i = stripIndex[identity] { strips[i].apply(state) }
    }

    func applyMaster(_ state: MasterDSPState) { master.apply(state) }

    func applyLane(_ deviceUID: String, _ state: LaneDSPState) {
        if let i = laneIndex[deviceUID] { lanes[i].apply(state) }
    }

    func strip(for identity: BusAppIdentity) -> AppStrip? {
        if identity == BusParamStore.restIdentity { return restStrip }
        return stripIndex[identity].map { strips[$0] }
    }

    func lane(for deviceUID: String) -> LaneChain? { laneIndex[deviceUID].map { lanes[$0] } }

    /// Peak since the last call for an app strip (or the rest strip), linear.
    func consumePeak(for identity: BusAppIdentity) -> Float { strip(for: identity)?.consumePeak() ?? 0 }

    /// Gates one lane to silence (its device is gone) or opens it again. Safe while rendering:
    /// one atomic bit, read once per block.
    func setLaneDead(_ deviceUID: String, _ dead: Bool) {
        guard let i = laneIndex[deviceUID] else { return }
        let bit = UInt32(1) << UInt32(i)
        if dead { deadLanes.bitwiseOr(bit, ordering: .relaxed) } else { deadLanes.bitwiseAnd(~bit, ordering: .relaxed) }
    }

    func isLaneDead(_ deviceUID: String) -> Bool {
        guard let i = laneIndex[deviceUID] else { return false }
        return deadLanes.load(ordering: .relaxed) & (UInt32(1) << UInt32(i)) != 0
    }

    /// Frames of audio the AU chains of this core still need after their input went silent
    /// (plugin tails plus latencies): the longest of the strips, the master and the lanes.
    /// Main thread.
    func auTailFrames() -> Int {
        func total(_ chain: AUChain?) -> Int { chain?.slots.reduce(0) { $0 + $1.tailFrames + $1.latencyFrames } ?? 0 }
        var worst = max(total(master.auChain), total(restStrip?.auChain))
        for strip in strips { worst = max(worst, total(strip.auChain)) }
        for lane in lanes { worst = max(worst, total(lane.processor.auChain)) }
        return worst
    }

    /// Generation gate for the whole bus (0 warm-up silent, 1 live), ramped in the master.
    func setGate(_ gate: Float, snap: Bool = false) { master.setGate(gate, snap: snap) }

    /// The IO stopped (idle suspension): the first block after it fades in from silence.
    func requestResumeFade() { master.requestResumeFade() }

    // MARK: - Main thread: AU chains and PDC

    func setAppChain(_ chain: AUChain?, for identity: BusAppIdentity) { strip(for: identity)?.setAUChain(chain) }
    func setMasterChain(_ chain: AUChain?) { master.setAUChain(chain) }
    func setLaneChain(_ chain: AUChain?, deviceUID: String) { lane(for: deviceUID)?.setAUChain(chain) }

    /// Recomputes plugin delay compensation from the chains' current latencies (design 6.4) and
    /// applies it to the lanes. Call after any chain edit or latency change; callers refresh
    /// the chains' latencies first (`AUChain.refreshLatencies`).
    @discardableResult
    func refreshPDC() -> BusLatencyReport {
        for strip in strips { strip.refreshChainHorizon() }
        restStrip?.refreshChainHorizon()
        let chainFrames = lanes.map(\.auLatencyFrames)
        let compensation = PDCMath.laneCompensation(laneLatencies: chainFrames)
        for (i, lane) in lanes.enumerated() { lane.setPDCFrames(compensation[i]) }
        let total = PDCMath.totalLatency(
            masterLatency: master.latencyFrames, laneLatencies: chainFrames,
            laneUserDelays: lanes.map(\.userDelayFrames))
        return BusLatencyReport(
            masterFrames: master.latencyFrames, laneChainFrames: chainFrames,
            laneCompensationFrames: compensation, totalFrames: total)
    }

    // MARK: - Main thread: relabel (slot-map-only change)

    /// True when `map` only renames which app sits in which existing tap position: same tap
    /// count, same rest tap, same tap positions, unique identities. Then `relabel` replaces a
    /// rebuild.
    func canRelabel(to map: SlotMap) -> Bool {
        guard map.tapCount == tapCount, map.restTapIndex == config.slotMap.restTapIndex,
              map.entries.count == stripCount, Set(map.entries.map(\.identity)).count == map.entries.count else { return false }
        return Set(map.entries.map(\.tapIndex)) == Set((0..<stripCount).map { stripTapIndex[$0] })
    }

    /// Rebinds the strips to the identities of `map` and publishes each identity's stored
    /// parameters (ramped on the audio thread). Call only when `canRelabel(to:)` held.
    @MainActor
    func relabel(to map: SlotMap, store: BusParamStore) {
        guard canRelabel(to: map) else { return }
        var index: [BusAppIdentity: Int] = [:]
        for entry in map.entries {
            guard let i = (0..<stripCount).first(where: { stripTapIndex[$0] == entry.tapIndex }) else { continue }
            if strips[i].identity != entry.identity {
                strips[i].setIdentity(entry.identity)
                strips[i].apply(store.app(entry.identity))
            }
            index[entry.identity] = i
        }
        stripIndex = index
    }

    // MARK: - Main thread: state transplant (design 7.4)

    /// Pairs this core's strips and lanes with those of `old` by identity. After this the
    /// state copy can run on the old core's audio thread (`requestTransplant`) or, when
    /// neither core renders, directly (`transplant(from:)`).
    func planTransplant(from old: BusCore) {
        for (i, strip) in strips.enumerated() { stripSource[i] = old.stripIndex[strip.identity] ?? -1 }
        for (i, lane) in lanes.enumerated() { laneSource[i] = old.laneIndex[lane.deviceUID] ?? -1 }
        restPaired = restStrip != nil && old.restStrip != nil
        plannedOld = ObjectIdentifier(old)
        transplantState.store(0, ordering: .releasing)
    }

    /// Main thread: gives up a requested transplant so a late command on the old audio thread
    /// becomes a no-op. False when the copy already started: keep waiting for its done event.
    func cancelTransplant() -> Bool {
        transplantState.compareExchange(expected: 0, desired: 1, ordering: .acquiringAndReleasing).exchanged
    }

    /// Asks `old`'s audio thread (one mailbox command, handled inside its callback) to copy its
    /// state into this core. `planTransplant(from: old)` must have run. The completion event
    /// (`BusCoreMailbox.transplantDoneEvent`, tag = `token`) appears in `old.mailbox`.
    /// This core must not render until then, and must stay alive until the event arrives.
    @discardableResult
    func requestTransplant(from old: BusCore, token: UInt32) -> Bool {
        planTransplant(from: old)
        let bits = UInt64(UInt(bitPattern: Unmanaged.passUnretained(self).toOpaque()))
        return old.mailbox.postCommand(MailboxRecord(kind: BusCoreMailbox.transplantCommand, tag: token, a: bits))
    }

    /// Direct copy for tests and for the case where `old` is not rendering.
    func transplant(from old: BusCore) {
        planTransplant(from: old)
        executeTransplant(from: old)
    }

    /// Runs the planned copy. Called on `old`'s audio thread (mailbox command) or directly.
    fileprivate func executeTransplant(from old: BusCore) {
        guard plannedOld == ObjectIdentifier(old) else { return }
        guard transplantState.compareExchange(expected: 0, desired: 2, ordering: .acquiringAndReleasing).exchanged else { return }
        var i = 0
        while i < stripCount {
            let source = stripSource[i]
            if source >= 0 { strips[i].transplant(from: old.strips[source]) }
            i += 1
        }
        if restPaired, let mine = restStrip, let theirs = old.restStrip { mine.transplant(from: theirs) }
        master.transplant(from: old.master)
        var l = 0
        while l < laneCount {
            let source = laneSource[l]
            if source >= 0 { lanes[l].processor.transplant(from: old.lanes[source].processor) }
            l += 1
        }
    }

    // MARK: - Audio thread

    /// Renders `frames` frames. Any frame count is accepted; work is split into sub-blocks of at
    /// most `maxFrames`.
    ///
    /// - Parameters:
    ///   - input: The aggregate's input buffer list; the bus taps are its trailing buffers
    ///     (hardware input buffers come first, design 3.4). Nil renders silence.
    ///   - output: The aggregate's output buffer list. Every buffer is zeroed, then each lane
    ///     writes its stereo pair; buffers no lane routes to stay silent.
    func render(
        input: UnsafePointer<AudioBufferList>?,
        output: UnsafeMutablePointer<AudioBufferList>?,
        frames: Int
    ) {
        let startNanos = RTClock.nowNanos()
        if !RTFloatEnvironment.isFlushToZeroEnabled { RTFloatEnvironment.enableFlushToZero() }
        drainMailbox()

        let outList = output.map { UnsafeMutableAudioBufferListPointer($0) }
        if let outList {
            var b = 0
            while b < outList.count {
                if let data = outList[b].mData { memset(data, 0, Int(outList[b].mDataByteSize)) }
                b += 1
            }
        }
        guard frames > 0 else { return }

        let inList = input.map { UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: $0)) }
        let inputBufferCount = inList?.count ?? 0

        var s = 0
        while s < stripCount {
            stripTable[s]._withUnsafeGuaranteedRef { $0.pollParameters() }
            s += 1
        }
        restStrip?.pollParameters()
        master.pollParameters()

        var offset = 0
        while offset < frames {
            let n = min(maxFrames, frames - offset)
            memset(mix, 0, n * 2 * MemoryLayout<Float>.size)

            // Internal source: BetterTune's own sounds, before the master chain.
            if let internalRef {
                let got = internalRef._withUnsafeGuaranteedRef { $0.pull(token: internalToken, into: internalScratch, frames: n) }
                if got >= 0 {
                    internalScratch.withMemoryRebound(to: Float.self, capacity: n * 2) { scratch in
                        vDSP_vadd(mix, 1, scratch, 1, mix, 1, vDSP_Length(n * 2))
                    }
                }
            }

            var k = 0
            while k < stripCount {
                let tap = stripTapIndex[k]
                stripTable[k]._withUnsafeGuaranteedRef { strip in
                    mixTap(strip, tapIndex: tap, inList: inList, inputBufferCount: inputBufferCount, offset: offset, frames: n)
                }
                k += 1
            }
            if let restStrip {
                mixTap(restStrip, tapIndex: restTapIndex, inList: inList, inputBufferCount: inputBufferCount, offset: offset, frames: n)
            }

            master.process(mix, frames: n)

            if let outList {
                var l = 0
                let dead = deadLanes.load(ordering: .relaxed)
                while l < laneCount {
                    let route = laneRoutes[l]
                    if dead & (UInt32(1) << UInt32(l)) == 0 && route.bufferIndex >= 0 && route.bufferIndex < outList.count {
                        let buffer = outList[route.bufferIndex]
                        let channels = Int(buffer.mNumberChannels)
                        if let data = buffer.mData, channels > 0,
                           Int(buffer.mDataByteSize) >= (offset + n) * channels * MemoryLayout<Float>.size {
                            let base = data.assumingMemoryBound(to: Float.self) + offset * channels
                            laneTable[l]._withUnsafeGuaranteedRef { lane in
                                lane.processor.process(
                                    source: mix, frameCount: n, output: base, outputChannels: channels,
                                    left: route.leftChannel, right: route.rightChannel)
                            }
                        }
                    }
                    l += 1
                }
            }
            offset += n
        }

        let busy = RTClock.nowNanos() &- startNanos
        let cycle = UInt64(Double(frames) / sampleRate * 1_000_000_000)
        loadMeter.record(busyNanos: busy, cycleNanos: cycle)
    }

    @inline(__always)
    private func mixTap(
        _ strip: AppStrip, tapIndex: Int, inList: UnsafeMutableAudioBufferListPointer?,
        inputBufferCount: Int, offset: Int, frames n: Int
    ) {
        var pointer: UnsafePointer<Float>?
        var channels = 0
        var available = 0
        if let inList, let bufferIndex = SlotMap.inputBufferIndex(
            tapIndex: tapIndex, tapCount: tapCount, inputBufferCount: inputBufferCount) {
            let buffer = inList[bufferIndex]
            channels = Int(buffer.mNumberChannels)
            if let data = buffer.mData, channels > 0 {
                let total = Int(buffer.mDataByteSize) / (channels * MemoryLayout<Float>.size)
                available = min(n, max(0, total - offset))
                pointer = UnsafePointer(data.assumingMemoryBound(to: Float.self) + offset * channels)
            }
        }
        strip.process(input: pointer, channels: channels, availableFrames: available, frames: n, mix: mix)
    }

    private func drainMailbox() {
        mailbox.drainCommands(limit: 8) { record in
            guard record.kind == BusCoreMailbox.transplantCommand,
                  let raw = UnsafeRawPointer(bitPattern: UInt(truncatingIfNeeded: record.a)) else { return }
            Unmanaged<BusCore>.fromOpaque(raw)._withUnsafeGuaranteedRef { $0.executeTransplant(from: self) }
            mailbox.postEvent(MailboxRecord(kind: BusCoreMailbox.transplantDoneEvent, tag: record.tag))
        }
    }
}

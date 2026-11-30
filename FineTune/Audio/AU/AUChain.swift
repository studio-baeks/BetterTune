// FineTune/Audio/AU/AUChain.swift
// BetterTune: an ordered chain of up to 8 Audio Unit slots (design 9, 9.3, 6.4).
import AudioToolbox
import Foundation
import Synchronization

enum AUChainError: Error, Equatable {
    case chainFull
    case duplicateSlot
    case slotNotFound
    case formatMismatch
}

/// Ordered Audio Unit slots rendered in place on interleaved stereo audio.
///
/// Threads: every method except `render`, `renderPlanar` and `latencyFrames` is for one
/// control thread (design: `bus-hal`). `render` runs on the audio thread and does not
/// allocate, lock, log or touch Objective-C objects. The chain converts interleaved ->
/// planar once per block and back once, and only when at least one slot has work (a plugin
/// running, fading, or a latency-matched dry delay); a chain of inert slots returns
/// immediately without touching the buffer.
///
/// Structure edits (append, remove, move) publish an immutable slot table to the audio
/// thread through a three-table scheme: the writer never touches the table the reader has
/// published or is reading. Removed slots are released only after the audio thread has left
/// the render that could still see them (`quiesce`).
final class AUChain: @unchecked Sendable {
    static let maxSlots = AUChainState.maxSlots

    let sampleRate: Double
    let maxFrames: Int

    // MARK: Control-thread state

    private var order: [AUChainSlot] = []
    private var retired: [AUChainSlot] = []

    // MARK: Published table

    private let tables: UnsafeMutablePointer<UnsafeMutableRawPointer?>
    private let tableCounts: UnsafeMutablePointer<Int>
    private let published = Atomic<Int>(0)
    private let inUse = Atomic<Int>(-1)
    /// Odd while a render is in progress.
    private let renderSequence = Atomic<UInt64>(0)
    private let latencyMirror = Atomic<Int>(0)

    // MARK: Scratch (audio thread)

    private let scratch: UnsafeMutablePointer<Float>
    private let planeA: (UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>)
    private let planeB: (UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>)
    private let planeDry: (UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>)
    private var sampleTime: Double = 0

    init(sampleRate: Double, maxFrames: Int = 4096) {
        precondition(sampleRate > 0 && maxFrames > 0)
        self.sampleRate = sampleRate
        self.maxFrames = maxFrames
        tables = .allocate(capacity: 3 * Self.maxSlots)
        tables.initialize(repeating: nil, count: 3 * Self.maxSlots)
        tableCounts = .allocate(capacity: 3)
        tableCounts.initialize(repeating: 0, count: 3)
        scratch = .allocate(capacity: 6 * maxFrames)
        scratch.initialize(repeating: 0, count: 6 * maxFrames)
        planeA = (scratch, scratch + maxFrames)
        planeB = (scratch + 2 * maxFrames, scratch + 3 * maxFrames)
        planeDry = (scratch + 4 * maxFrames, scratch + 5 * maxFrames)
    }

    deinit {
        for slot in order { slot.host?.endRenderTracking() }
        tables.deallocate()
        tableCounts.deallocate()
        scratch.deallocate()
    }

    // MARK: Control thread: structure

    var slots: [AUChainSlot] { order }
    var count: Int { order.count }

    func slot(id: UUID) -> AUChainSlot? { order.first { $0.id == id } }

    func append(_ slot: AUChainSlot) throws {
        try insert(slot, at: order.count)
    }

    /// Inserts at `index` (clamped). The new slot fades in over 10 ms unless it was built
    /// with `startSettled`.
    func insert(_ slot: AUChainSlot, at index: Int) throws {
        guard order.count < Self.maxSlots else { throw AUChainError.chainFull }
        guard !order.contains(where: { $0.id == slot.id }) else { throw AUChainError.duplicateSlot }
        guard slot.sampleRate == sampleRate, slot.maxFrames >= maxFrames else { throw AUChainError.formatMismatch }
        // Hosts created with a quarantine record the render phase in au-inflight.json before
        // the first render can see the plugin (design 9.6 item 2). Apple units are untracked.
        _ = slot.host?.beginRenderTracking()
        order.insert(slot, at: min(max(0, index), order.count))
        publish()
    }

    /// Removes a slot. The audio thread stops seeing it with the next block; the slot is
    /// returned (and its render context freed) only after the audio thread has left it.
    @discardableResult
    func remove(id: UUID) -> AUChainSlot? {
        guard let index = order.firstIndex(where: { $0.id == id }) else { return nil }
        let slot = order.remove(at: index)
        slot.host?.endRenderTracking()
        publish()
        retired.append(slot)
        purgeRetired()
        return slot
    }

    /// Moves a slot to `index` (clamped to the valid range).
    func move(id: UUID, to index: Int) throws {
        guard let from = order.firstIndex(where: { $0.id == id }) else { throw AUChainError.slotNotFound }
        let slot = order.remove(at: from)
        order.insert(slot, at: min(max(0, index), order.count))
        publish()
    }

    func setBypass(id: UUID, _ bypass: Bool) throws {
        guard let slot = slot(id: id) else { throw AUChainError.slotNotFound }
        slot.setBypass(bypass)
        // No table change: the audio thread reads the atomic and crossfades.
    }

    /// Total latency of the chain in frames: the sum over every slot, bypassed or not
    /// (design 6.4: a bypassed plugin keeps its latency in the budget). Safe from any thread.
    var latencyFrames: Int { latencyMirror.load(ordering: .relaxed) }

    /// Re-reads each plugin's latency and tail and updates the chain total.
    func refreshLatencies() {
        for slot in order { slot.refreshLatency() }
        updateLatencyMirror()
    }

    /// Persisted form of the chain, with `fullState` refreshed from the live plugins.
    func captureStates() -> AUChainState {
        AUChainState(slots: order.map { $0.captureState() })
    }

    /// Call when the owning generation has been rendering cleanly: clears the in-flight
    /// records after `delay` (design: 3 s).
    func confirmCleanRendering(after delay: TimeInterval = 3) {
        for slot in order { slot.host?.endRenderTracking(after: delay) }
    }

    private func updateLatencyMirror() {
        latencyMirror.store(order.reduce(0) { $0 + $1.latencyFrames }, ordering: .relaxed)
    }

    // MARK: Publication

    private func publish() {
        updateLatencyMirror()
        let current = published.load(ordering: .acquiring)
        let reading = inUse.load(ordering: .sequentiallyConsistent)
        var target = 0
        while target == current || target == reading { target += 1 }
        let base = tables + target * Self.maxSlots
        for (index, slot) in order.enumerated() {
            base[index] = Unmanaged.passUnretained(slot).toOpaque()
        }
        tableCounts[target] = order.count
        // Sequentially consistent, not just releasing: `quiesce` reads `renderSequence` right
        // after this store, and `enter` does the reverse (bump the sequence, then read
        // `published`). Only a total order on both sides rules out a reader that saw the old
        // table while `quiesce` saw no render in progress (store-load reordering on x86).
        published.store(target, ordering: .sequentiallyConsistent)
    }

    /// Waits (bounded) until no render that started before the last `publish` is running,
    /// then drops retired slots. If the audio thread is stuck inside a plugin the slots stay
    /// retired and the next call retries.
    @discardableResult
    func purgeRetired(timeout: TimeInterval = 0.05) -> Bool {
        guard !retired.isEmpty else { return true }
        if !quiesce(timeout: timeout) { return false }
        retired.removeAll()
        return true
    }

    var retiredCount: Int { retired.count }

    /// True once any render that was in progress at the time of the call has finished.
    func quiesce(timeout: TimeInterval) -> Bool {
        let observed = renderSequence.load(ordering: .sequentiallyConsistent)
        if observed & 1 == 0 { return true }
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(timeout * 1e9)
        while renderSequence.load(ordering: .sequentiallyConsistent) == observed {
            if DispatchTime.now().uptimeNanoseconds >= deadline { return false }
            usleep(100)
        }
        return true
    }

    // MARK: Audio thread

    /// Renders the chain in place on interleaved stereo float audio. Any `frames` count is
    /// accepted; blocks above `maxFrames` are split.
    func render(interleaved buffer: UnsafeMutablePointer<Float>, frames: Int) {
        var done = 0
        while done < frames {
            let n = min(maxFrames, frames - done)
            renderChunk(interleaved: buffer + 2 * done, frames: n)
            done += n
        }
    }

    /// Planar variant, in place.
    func renderPlanar(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) {
        var done = 0
        while done < frames {
            let n = min(maxFrames, frames - done)
            renderChunk(left: left + done, right: right + done, frames: n)
            done += n
        }
    }

    private func renderChunk(interleaved buffer: UnsafeMutablePointer<Float>, frames: Int) {
        guard let table = enter() else { return }
        defer { leave() }
        let slotCount = table.count
        if slotCount == 0 || allInert(table) {
            sampleTime += Double(frames)
            return
        }
        let (aL, aR) = planeA
        AUPlanarBuffers.deinterleave(buffer, left: aL, right: aR, frames: frames)
        let result = run(table, frames: frames)
        AUPlanarBuffers.interleave(left: result.0, right: result.1, into: buffer, frames: frames)
    }

    private func renderChunk(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) {
        guard let table = enter() else { return }
        defer { leave() }
        if table.count == 0 || allInert(table) {
            sampleTime += Double(frames)
            return
        }
        let (aL, aR) = planeA
        aL.update(from: left, count: frames)
        aR.update(from: right, count: frames)
        let result = run(table, frames: frames)
        left.update(from: result.0, count: frames)
        right.update(from: result.1, count: frames)
    }

    private struct TableView {
        let base: UnsafeMutablePointer<UnsafeMutableRawPointer?>
        let count: Int
    }

    /// Marks the render as started and claims the published table.
    @inline(__always)
    private func enter() -> TableView? {
        renderSequence.wrappingAdd(1, ordering: .sequentiallyConsistent)
        var index = published.load(ordering: .acquiring)
        while true {
            inUse.store(index, ordering: .sequentiallyConsistent)
            let again = published.load(ordering: .sequentiallyConsistent)
            if again == index { break }
            index = again
        }
        return TableView(base: tables + index * Self.maxSlots, count: tableCounts[index])
    }

    @inline(__always)
    private func leave() {
        inUse.store(-1, ordering: .releasing)
        renderSequence.wrappingAdd(1, ordering: .sequentiallyConsistent)
    }

    @inline(__always)
    private func allInert(_ table: TableView) -> Bool {
        var i = 0
        while i < table.count {
            if let raw = table.base[i] {
                let inert = Unmanaged<AUChainSlot>.fromOpaque(raw)._withUnsafeGuaranteedRef { $0.isInert }
                if !inert { return false }
            }
            i += 1
        }
        return true
    }

    /// Runs every slot; the input is in plane A. Returns the planes holding the result.
    private func run(_ table: TableView, frames: Int) -> (UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>) {
        var current = planeA
        let time = sampleTime
        var i = 0
        while i < table.count {
            if let raw = table.base[i] {
                let out = current.0 == planeA.0 ? planeB : planeA
                let inPlace = Unmanaged<AUChainSlot>.fromOpaque(raw)._withUnsafeGuaranteedRef { slot in
                    slot.process(inL: current.0, inR: current.1, outL: out.0, outR: out.1,
                                 dryL: planeDry.0, dryR: planeDry.1, frames: frames, sampleTime: time)
                }
                if inPlace { current = out }
            }
            i += 1
        }
        sampleTime += Double(frames)
        return current
    }
}

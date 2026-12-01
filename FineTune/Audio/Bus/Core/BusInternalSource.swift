// FineTune/Audio/Bus/Core/BusInternalSource.swift
// BetterTune: input of the bus mix for the app's own sounds (metronome, alignment test signal).
import Foundation
import Synchronization

/// One stereo frame of the internal source. Same layout as two interleaved Floats.
nonisolated struct BusStereoFrame: BitwiseCopyable, Sendable, Equatable {
    var left: Float
    var right: Float
}

/// SPSC stream of stereo frames that the bus core sums into the master mix, before the master
/// chain and the lanes, so BetterTune's own sounds follow the same master and device
/// processing as app audio. BetterTune's process is excluded from every tap (feedback), so
/// without this input its own sounds could only play on the clock device, outside groups.
///
/// ```
/// producer thread (metronome / test signal)  -- write -->  [ring]  -- pull -->  BusCore.render
///                                                                              mix += frames
/// ```
///
/// - The stream is continuous: position in the ring is position in time, so a click written
///   at frame N plays exactly N frames after the first frame (sample-accurate; silence is
///   written as zeros). Latency is the queued fill, `queuedFrames`, which the producer keeps
///   small (about two IO cycles).
/// - Exactly one thread writes. Exactly one core reads at a time: the one whose token is the
///   current `owner`. The controller moves ownership at generation switches, so the warming
///   generation never steals frames from the live one.
/// - A pull never blocks and never allocates. When the ring has fewer frames than a block
///   needs, the missing frames are silence, and an underrun is counted while the producer says
///   it is `isStreaming`.
nonisolated final class BusInternalSource: @unchecked Sendable {
    static let defaultCapacityFrames = 16_384

    private let ring: SPSCRing<BusStereoFrame>
    private let owner = Atomic<UInt64>(0)
    /// Held while a thread is the ring's consumer (a pull or a drain). Keeps two cores of
    /// different generations from popping the single-consumer ring at the same time.
    private let consuming = Atomic<Bool>(false)
    private let streaming = Atomic<Bool>(false)
    private let underrunBlocks = Atomic<UInt64>(0)
    private let pulledFrames = Atomic<UInt64>(0)
    /// Set once by the controller before any producer exists; never changed while streaming.
    nonisolated(unsafe) private var wakeHook: (@Sendable () -> Void)?

    /// `capacityFrames` must be a power of two (2...2^30); nil otherwise.
    init?(capacityFrames: Int = BusInternalSource.defaultCapacityFrames) {
        guard let ring = SPSCRing<BusStereoFrame>(capacity: capacityFrames) else { return nil }
        self.ring = ring
    }

    deinit { ring.destroy() }

    // MARK: Producer (one thread)

    /// Appends `frames` interleaved stereo frames. Returns how many were stored; the rest are
    /// dropped and counted (`droppedFrames`).
    @discardableResult
    func writeInterleaved(_ samples: UnsafePointer<Float>, frames: Int) -> Int {
        let typed = UnsafeRawPointer(samples).assumingMemoryBound(to: BusStereoFrame.self)
        return ring.pushBulk(typed, count: frames)
    }

    /// Frames the ring can take right now.
    var freeFrames: Int { ring.capacity - ring.count }
    /// Frames waiting to be played (the source latency).
    var queuedFrames: Int { ring.count }
    var droppedFrames: UInt64 { ring.droppedCount }

    /// The producer declares whether it is feeding a continuous stream. Underruns only count
    /// while it is.
    func setStreaming(_ on: Bool) {
        let was = streaming.exchange(on, ordering: .relaxed)
        if on, !was, let hook = wakeHook { hook() }
    }

    /// Called (on the producer's thread) when the producer starts streaming, so a suspended bus
    /// resumes its IO before the first frames are due. The controller owns it.
    func setWakeHook(_ hook: (@Sendable () -> Void)?) { wakeHook = hook }
    var isStreaming: Bool { streaming.load(ordering: .relaxed) }

    // MARK: Ownership (main thread)

    /// Makes the core with this token the only reader. 0 means nobody reads.
    /// Returns after a pull that began under the previous owner has finished (bounded wait), so
    /// the previous reader and the new one never pop the ring together.
    func setOwner(_ token: UInt64) {
        owner.store(token, ordering: .sequentiallyConsistent)
        var spins = 0
        while consuming.load(ordering: .sequentiallyConsistent), spins < 20_000 { spins += 1; sched_yield() }
    }

    /// Drops every queued frame. Call after the producer has stopped. Excludes readers while it
    /// runs (a pull in that instant outputs silence for one block).
    func discardQueued() {
        var spins = 0
        while !consuming.compareExchange(expected: false, desired: true, ordering: .sequentiallyConsistent).exchanged {
            spins += 1
            if spins > 20_000 { return }
            sched_yield()
        }
        withUnsafeTemporaryAllocation(of: BusStereoFrame.self, capacity: 256) { buf in
            while ring.popBulk(into: buf.baseAddress!, maxCount: 256) > 0 {}
        }
        consuming.store(false, ordering: .sequentiallyConsistent)
    }

    #if DEBUG
    /// Test hook, runs inside a pull after it took the consumer role and before it pops.
    nonisolated(unsafe) var testHookInPull: (() -> Void)?
    #endif
    var currentOwner: UInt64 { owner.load(ordering: .acquiring) }
    var hasConsumer: Bool { currentOwner != 0 }

    // MARK: Telemetry

    var underruns: UInt64 { underrunBlocks.load(ordering: .relaxed) }
    var totalPulledFrames: UInt64 { pulledFrames.load(ordering: .relaxed) }

    // MARK: Consumer (audio thread of the owning core)

    /// When `token` owns the source: fills `scratch` with `frames` frames (real frames first,
    /// zeros after) and returns how many were real. Returns -1 and writes nothing otherwise.
    @inline(__always)
    func pull(token: UInt64, into scratch: UnsafeMutablePointer<BusStereoFrame>, frames: Int) -> Int {
        guard owner.load(ordering: .acquiring) == token else { return -1 }
        // Wait-free exclusion: the loser of a handover race outputs silence for this block.
        guard consuming.compareExchange(expected: false, desired: true, ordering: .sequentiallyConsistent).exchanged else { return -1 }
        guard owner.load(ordering: .sequentiallyConsistent) == token else {
            consuming.store(false, ordering: .sequentiallyConsistent)
            return -1
        }
        #if DEBUG
        testHookInPull?()
        #endif
        let got = ring.popBulk(into: scratch, maxCount: frames)
        defer { consuming.store(false, ordering: .sequentiallyConsistent) }
        if got < frames {
            var i = got
            while i < frames { scratch[i] = BusStereoFrame(left: 0, right: 0); i += 1 }
            if streaming.load(ordering: .relaxed) { underrunBlocks.wrappingAdd(1, ordering: .relaxed) }
        }
        pulledFrames.wrappingAdd(UInt64(got), ordering: .relaxed)
        return got
    }
}

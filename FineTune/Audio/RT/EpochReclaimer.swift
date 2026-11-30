// FineTune/Audio/RT/EpochReclaimer.swift
// BetterTune: epoch-based RCU reclamation for objects the IO thread reads (mix-bus design section 5).
import Foundation
import Synchronization

/// Atomic pointer cell the IO thread loads from. Plain handle (no ARC); `destroy()` once.
nonisolated struct EpochPointer: @unchecked Sendable {
    private let cell: UnsafeMutablePointer<Atomic<UnsafeMutableRawPointer?>>

    init(initial: UnsafeMutableRawPointer? = nil) {
        cell = UnsafeMutablePointer<Atomic<UnsafeMutableRawPointer?>>.allocate(capacity: 1)
        cell.initialize(to: Atomic(initial))
    }

    func destroy() { cell.deallocate() }

    /// RT side. Call only between `EpochReader.enter()` and the end of the callback, and do not use
    /// the result after the next `enter()`.
    @inline(__always)
    func load() -> UnsafeMutableRawPointer? { cell.pointee.load(ordering: .sequentiallyConsistent) }

    /// Writer side; prefer `EpochReclaimer.publish`, which also retires the old value.
    func exchange(_ new: UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer? {
        cell.pointee.exchange(new, ordering: .sequentiallyConsistent)
    }
}

/// RT-side registration handle for one reader (one IO thread / generation).
nonisolated struct EpochReader: @unchecked Sendable {
    fileprivate let global: UnsafeMutablePointer<Atomic<UInt64>>
    fileprivate let slot: UnsafeMutableRawPointer
    let index: Int

    // Slot line: state @0 (UInt32), epochSeen @8, lastEnter @16.
    fileprivate static var seenOff: Int { 8 }
    fileprivate static var lastOff: Int { 16 }

    /// Announces "I am about to read published pointers". Call at the top of every callback,
    /// before any `EpochPointer.load()`. Wait-free; no allocation.
    @inline(__always)
    func enter() { enter(nowNanos: RTClock.nowNanos()) }

    @inline(__always)
    func enter(nowNanos: UInt64) {
        let epoch = global.pointee.load(ordering: .sequentiallyConsistent)
        slot.atomic64(at: Self.lastOff).pointee.store(nowNanos, ordering: .releasing)
        slot.atomic64(at: Self.seenOff).pointee.store(epoch, ordering: .sequentiallyConsistent)
    }

    /// Optional: marks the reader quiescent (holds no pointers) so the writer need not wait for it.
    /// Without it, an idle reader blocks reclamation only until it has been silent for 1 s.
    @inline(__always)
    func leave() {
        slot.atomic64(at: Self.seenOff).pointee.store(0, ordering: .sequentiallyConsistent)
    }
}

/// Epoch RCU. Writers publish new objects with a sequentially consistent exchange and `retire` the
/// old one; each IO thread calls `EpochReader.enter()` per callback; main frees a retired object
/// once every active reader has entered at an epoch greater than the retire epoch. Readers silent
/// for more than `silenceThresholdNanos` (1 s) are ignored so a stopped generation cannot pin memory.
///
/// Main-thread side (`retire`, `publish`, `reclaim`, registration) is serialised by an internal
/// mutex and is never called from the IO thread. The IO thread only touches `EpochReader`.
///
/// Known limit, by design: a reader stalled inside one callback for longer than the silence
/// threshold is treated as gone; the sentinel (design 10.2) destroys such generations anyway.
nonisolated final class EpochReclaimer: @unchecked Sendable {
    static let silenceThresholdNanos: UInt64 = 1_000_000_000

    private struct Retired: @unchecked Sendable {
        var pointer: UnsafeMutableRawPointer
        var epoch: UInt64
        var free: (UnsafeMutableRawPointer) -> Void
    }

    private let base: UnsafeMutableRawPointer
    let maxReaders: Int
    private let retired = Mutex<[Retired]>([])

    init(maxReaders: Int = 16) {
        precondition(maxReaders > 0)
        self.maxReaders = maxReaders
        base = RTCacheLine.allocate(lines: 1 + maxReaders)
        base.initializeAtomic64(at: 0, to: 1)
        for i in 0..<maxReaders {
            base.initializeAtomic32(at: Self.slotOffset(i), to: 0)
            base.initializeAtomic64(at: Self.slotOffset(i) + EpochReader.seenOff, to: 0)
            base.initializeAtomic64(at: Self.slotOffset(i) + EpochReader.lastOff, to: 0)
        }
    }

    deinit {
        // Owner is done: nothing can read anymore, free whatever is still queued.
        let rest = retired.withLock { r -> [Retired] in
            let copy = r
            r.removeAll()
            return copy
        }
        for item in rest { item.free(item.pointer) }
        RTCacheLine.free(base)
    }

    private static func slotOffset(_ i: Int) -> Int { (1 + i) * RTCacheLine.size }

    private var global: UnsafeMutablePointer<Atomic<UInt64>> { base.atomic64(at: 0) }

    /// Current global epoch (starts at 1; 0 is reserved for "quiescent").
    var currentEpoch: UInt64 { global.pointee.load(ordering: .sequentiallyConsistent) }

    var pendingCount: Int { retired.withLock { $0.count } }

    // MARK: Readers

    /// Claims a reader slot, or nil when all `maxReaders` are in use.
    func registerReader() -> EpochReader? {
        for i in 0..<maxReaders {
            let state = base.atomic32(at: Self.slotOffset(i))
            let (won, _) = state.pointee.compareExchange(expected: 0, desired: 1, ordering: .acquiringAndReleasing)
            if won {
                let slot = base + Self.slotOffset(i)
                slot.atomic64(at: EpochReader.seenOff).pointee.store(0, ordering: .sequentiallyConsistent)
                return EpochReader(global: global, slot: slot, index: i)
            }
        }
        return nil
    }

    /// Releases a slot. The reader must not use the handle afterwards.
    func unregister(_ reader: EpochReader) {
        reader.slot.atomic64(at: EpochReader.seenOff).pointee.store(0, ordering: .sequentiallyConsistent)
        reader.slot.atomic32(at: 0).pointee.store(0, ordering: .releasing)
    }

    // MARK: Writer (main thread)

    /// Schedules `pointer` for `free` once no active reader can still hold it. The pointer must
    /// already have been unpublished (swapped out of every `EpochPointer`).
    func retire(_ pointer: UnsafeMutableRawPointer, free: @escaping (UnsafeMutableRawPointer) -> Void) {
        // Pre-increment value: any reader that could hold the old pointer entered at <= this.
        let epoch = global.pointee.wrappingAdd(1, ordering: .sequentiallyConsistent).oldValue
        retired.withLock { $0.append(Retired(pointer: pointer, epoch: epoch, free: free)) }
    }

    /// Typed convenience: frees with deinitialize + deallocate.
    func retire<T>(_ pointer: UnsafeMutablePointer<T>) {
        retire(UnsafeMutableRawPointer(pointer)) {
            $0.assumingMemoryBound(to: T.self).deinitialize(count: 1)
            $0.deallocate()
        }
    }

    /// Swaps `new` into `cell` and retires the previous value, if any.
    func publish(
        _ new: UnsafeMutableRawPointer?, in cell: EpochPointer,
        free: @escaping (UnsafeMutableRawPointer) -> Void
    ) {
        if let old = cell.exchange(new) { retire(old, free: free) }
    }

    /// Frees every retired object older than all active readers. Returns the number freed.
    @discardableResult
    func reclaim(nowNanos: UInt64 = RTClock.nowNanos()) -> Int {
        let floor = minActiveEpoch(nowNanos: nowNanos)
        let ready = retired.withLock { list -> [Retired] in
            var keep: [Retired] = []
            var out: [Retired] = []
            keep.reserveCapacity(list.count)
            for item in list { if item.epoch < floor { out.append(item) } else { keep.append(item) } }
            list = keep
            return out
        }
        for item in ready { item.free(item.pointer) }   // outside the lock
        return ready.count
    }

    /// Smallest `epochSeen` among active readers; `UInt64.max` when none is active.
    func minActiveEpoch(nowNanos: UInt64 = RTClock.nowNanos()) -> UInt64 {
        var floor = UInt64.max
        for i in 0..<maxReaders {
            let slot = base + Self.slotOffset(i)
            guard slot.atomic32(at: 0).pointee.load(ordering: .acquiring) == 1 else { continue }
            let seen = slot.atomic64(at: EpochReader.seenOff).pointee.load(ordering: .sequentiallyConsistent)
            if seen == 0 { continue }
            let last = slot.atomic64(at: EpochReader.lastOff).pointee.load(ordering: .acquiring)
            if nowNanos > last, nowNanos - last > Self.silenceThresholdNanos { continue }
            floor = min(floor, seen)
        }
        return floor
    }
}

// FineTune/Audio/RT/SPSCRing.swift
// BetterTune: bounded wait-free single-producer single-consumer ring (mix-bus design section 5).
import Foundation
import Synchronization

/// Bounded SPSC ring of fixed-size POD elements.
///
/// - Exactly one thread may call the producer methods (`push`) and exactly one thread
///   (possibly another) the consumer methods (`pop`, `drain`). Roles may be either direction
///   (main -> RT or RT -> main).
/// - Both sides are wait-free: no locks, no loops that depend on the other side, no allocation.
/// - Capacity is a power of two. When full, `push` drops the NEWEST element (the one being
///   pushed) and increments `droppedCount`; queued elements are never overwritten.
/// - This is a plain value handle (raw pointers only): copying it costs no ARC traffic, which is
///   what makes it usable from the IO thread. The owner calls `destroy()` exactly once, after both
///   threads have stopped using it.
///
/// Layout: three cache lines. Line 0 is written by the producer (write index, its cached copy of
/// the read index, drop counter); line 1 by the consumer (read index, its cached copy of the write
/// index). The cached copies avoid touching the other side's line on the fast path.
nonisolated struct SPSCRing<T: BitwiseCopyable>: @unchecked Sendable {
    private let ctl: UnsafeMutableRawPointer
    private let buffer: UnsafeMutablePointer<T>
    private let mask: UInt64

    let capacity: Int

    // Line 0 (producer): write index @0, cached read index @8, dropped @16.
    // Line 1 (consumer): read index @128, cached write index @136.
    private static var writeOff: Int { 0 }
    private static var cachedReadOff: Int { 8 }
    private static var droppedOff: Int { 16 }
    private static var readOff: Int { 128 }
    private static var cachedWriteOff: Int { 136 }

    static func isValidCapacity(_ n: Int) -> Bool {
        n >= 2 && n <= (1 << 30) && (n & (n - 1)) == 0
    }

    /// Returns nil unless `capacity` is a power of two in 2...2^30.
    init?(capacity: Int) {
        guard Self.isValidCapacity(capacity) else { return nil }
        self.capacity = capacity
        self.mask = UInt64(capacity - 1)
        let ctl = RTCacheLine.allocate(lines: 3)
        ctl.initializeAtomic64(at: Self.writeOff, to: 0)
        ctl.initializeAtomic64(at: Self.droppedOff, to: 0)
        ctl.initializeAtomic64(at: Self.readOff, to: 0)
        self.ctl = ctl
        // Line-aligned storage so the first and last elements do not share lines with neighbours.
        let bytes = capacity * MemoryLayout<T>.stride
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: max(bytes, 1),
            alignment: max(RTCacheLine.size, MemoryLayout<T>.alignment))
        self.buffer = raw.bindMemory(to: T.self, capacity: capacity)
    }

    /// Frees the storage. Call once, after producer and consumer are quiescent.
    func destroy() {
        RTCacheLine.free(ctl)
        UnsafeMutableRawPointer(buffer).deallocate()
    }

    // MARK: Producer

    /// Appends `value`. Returns false (and counts a drop) when the ring is full.
    @inline(__always)
    @discardableResult
    func push(_ value: T) -> Bool {
        let write = ctl.atomic64(at: Self.writeOff)
        let w = write.pointee.load(ordering: .relaxed)
        let cachedRead = ctl.plainUInt64(at: Self.cachedReadOff)
        if w &- cachedRead.pointee >= UInt64(capacity) {
            cachedRead.pointee = ctl.atomic64(at: Self.readOff).pointee.load(ordering: .acquiring)
            if w &- cachedRead.pointee >= UInt64(capacity) {
                let dropped = ctl.atomic64(at: Self.droppedOff)
                dropped.pointee.store(dropped.pointee.load(ordering: .relaxed) &+ 1, ordering: .relaxed)
                return false
            }
        }
        (buffer + Int(w & mask)).initialize(to: value)
        write.pointee.store(w &+ 1, ordering: .releasing)
        return true
    }

    /// Appends up to `count` elements and returns how many were stored. The elements that do
    /// not fit are rejected (newest dropped) and counted in `droppedCount`. Producer only.
    @inline(__always)
    @discardableResult
    func pushBulk(_ source: UnsafePointer<T>, count: Int) -> Int {
        guard count > 0 else { return 0 }
        let write = ctl.atomic64(at: Self.writeOff)
        let w = write.pointee.load(ordering: .relaxed)
        let cachedRead = ctl.plainUInt64(at: Self.cachedReadOff)
        var free = capacity - Int(w &- cachedRead.pointee)
        if free < count {
            cachedRead.pointee = ctl.atomic64(at: Self.readOff).pointee.load(ordering: .acquiring)
            free = capacity - Int(w &- cachedRead.pointee)
        }
        let n = min(count, free)
        if n < count {
            let dropped = ctl.atomic64(at: Self.droppedOff)
            dropped.pointee.store(dropped.pointee.load(ordering: .relaxed) &+ UInt64(count - n), ordering: .relaxed)
        }
        guard n > 0 else { return 0 }
        let start = Int(w & mask)
        let first = min(n, capacity - start)
        (buffer + start).initialize(from: source, count: first)
        if n > first { buffer.initialize(from: source + first, count: n - first) }
        write.pointee.store(w &+ UInt64(n), ordering: .releasing)
        return n
    }

    /// Number of elements rejected because the ring was full. Readable from any thread.
    var droppedCount: UInt64 {
        ctl.atomic64(at: Self.droppedOff).pointee.load(ordering: .relaxed)
    }

    // MARK: Consumer

    /// Removes and returns the oldest element, or nil when empty.
    @inline(__always)
    func pop() -> T? {
        let read = ctl.atomic64(at: Self.readOff)
        let r = read.pointee.load(ordering: .relaxed)
        let cachedWrite = ctl.plainUInt64(at: Self.cachedWriteOff)
        if r == cachedWrite.pointee {
            cachedWrite.pointee = ctl.atomic64(at: Self.writeOff).pointee.load(ordering: .acquiring)
            if r == cachedWrite.pointee { return nil }
        }
        let value = (buffer + Int(r & mask)).pointee
        read.pointee.store(r &+ 1, ordering: .releasing)
        return value
    }

    /// Moves up to `maxCount` elements into `destination` and returns how many. Consumer only.
    @inline(__always)
    func popBulk(into destination: UnsafeMutablePointer<T>, maxCount: Int) -> Int {
        guard maxCount > 0 else { return 0 }
        let read = ctl.atomic64(at: Self.readOff)
        let r = read.pointee.load(ordering: .relaxed)
        let cachedWrite = ctl.plainUInt64(at: Self.cachedWriteOff)
        var available = Int(cachedWrite.pointee &- r)
        if available < maxCount {
            cachedWrite.pointee = ctl.atomic64(at: Self.writeOff).pointee.load(ordering: .acquiring)
            available = Int(cachedWrite.pointee &- r)
        }
        let n = min(maxCount, available)
        guard n > 0 else { return 0 }
        let start = Int(r & mask)
        let first = min(n, capacity - start)
        destination.update(from: buffer + start, count: first)
        if n > first { (destination + first).update(from: buffer, count: n - first) }
        read.pointee.store(r &+ UInt64(n), ordering: .releasing)
        return n
    }

    /// Pops up to `limit` elements, passing each to `body`. Returns how many were handled.
    @inline(__always)
    @discardableResult
    func drain(limit: Int = Int.max, _ body: (T) -> Void) -> Int {
        var n = 0
        while n < limit, let v = pop() {
            body(v)
            n += 1
        }
        return n
    }

    // MARK: Observers (any thread, approximate while the other side is running)

    var count: Int {
        let r = ctl.atomic64(at: Self.readOff).pointee.load(ordering: .acquiring)
        let w = ctl.atomic64(at: Self.writeOff).pointee.load(ordering: .acquiring)
        return Int(min(w &- r, UInt64(capacity)))
    }

    var isEmpty: Bool { count == 0 }
}

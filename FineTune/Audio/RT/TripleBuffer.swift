// FineTune/Audio/RT/TripleBuffer.swift
// BetterTune: wait-free latest-value snapshot hand-off (mix-bus design section 5).
import Foundation
import Synchronization

/// Triple buffer for fixed-size POD snapshots: one writer (main), one reader (RT).
///
/// The writer fills its private slot and `publish`es it; the reader calls `update()` and, if a
/// newer snapshot exists, owns it until the next `update()`. Intermediate snapshots are
/// overwritten (latest wins), which is what parameter snapshots want. Both sides are wait-free:
/// one atomic exchange, no loops, no allocation. The reader never sees a torn snapshot.
///
/// A plain value handle of raw pointers (no ARC on the IO thread). The owner calls `destroy()`
/// once after both threads stopped.
nonisolated struct TripleBuffer<T: BitwiseCopyable>: @unchecked Sendable {
    private let ctl: UnsafeMutableRawPointer
    private let slots: UnsafeMutableRawPointer
    private let slotStride: Int

    // Line 0: shared state (middle slot index in bits 0-1, dirty flag in bit 2).
    // Line 1: writer-private back slot index. Line 2: reader-private front slot index.
    private static var stateOff: Int { 0 }
    private static var backOff: Int { 128 }
    private static var frontOff: Int { 256 }
    private static var dirty: UInt32 { 4 }

    init(initial: T) {
        let stride = max(MemoryLayout<T>.stride, 1)
        let rounded = (stride + RTCacheLine.size - 1) / RTCacheLine.size * RTCacheLine.size
        self.slotStride = rounded
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: rounded * 3,
            alignment: max(RTCacheLine.size, MemoryLayout<T>.alignment))
        for i in 0..<3 {
            (raw + i * rounded).bindMemory(to: T.self, capacity: 1).initialize(to: initial)
        }
        self.slots = raw
        let ctl = RTCacheLine.allocate(lines: 3)
        // front = 0, middle = 1 (clean), back = 2.
        ctl.initializeAtomic32(at: Self.stateOff, to: 1)
        ctl.plainUInt64(at: Self.backOff).pointee = 2
        ctl.plainUInt64(at: Self.frontOff).pointee = 0
        self.ctl = ctl
    }

    func destroy() {
        RTCacheLine.free(ctl)
        slots.deallocate()
    }

    @inline(__always)
    private func slot(_ i: Int) -> UnsafeMutablePointer<T> {
        (slots + i * slotStride).assumingMemoryBound(to: T.self)
    }

    // MARK: Writer

    /// Publishes `value` as the newest snapshot. Writer thread only.
    @inline(__always)
    func publish(_ value: T) {
        let back = ctl.plainUInt64(at: Self.backOff)
        slot(Int(back.pointee)).pointee = value
        commit()
    }

    /// Fills the writer's private slot in place (avoids copying large snapshots), then publishes.
    /// The slot holds an older snapshot's contents when `body` starts. Writer thread only.
    @inline(__always)
    func publish(in body: (UnsafeMutablePointer<T>) -> Void) {
        let back = ctl.plainUInt64(at: Self.backOff)
        body(slot(Int(back.pointee)))
        commit()
    }

    @inline(__always)
    private func commit() {
        let back = ctl.plainUInt64(at: Self.backOff)
        let state = ctl.atomic32(at: Self.stateOff)
        let old = state.pointee.exchange(UInt32(back.pointee) | Self.dirty, ordering: .acquiringAndReleasing)
        back.pointee = UInt64(old & 3)
    }

    // MARK: Reader

    /// Adopts the newest published snapshot if there is one. Returns true when `current` changed.
    /// Reader thread only.
    @inline(__always)
    @discardableResult
    func update() -> Bool {
        let state = ctl.atomic32(at: Self.stateOff)
        if state.pointee.load(ordering: .relaxed) & Self.dirty == 0 { return false }
        let front = ctl.plainUInt64(at: Self.frontOff)
        let old = state.pointee.exchange(UInt32(front.pointee), ordering: .acquiringAndReleasing)
        front.pointee = UInt64(old & 3)
        return true
    }

    /// The snapshot the reader currently owns. Valid until the next `update()`. Reader thread only.
    @inline(__always)
    var current: UnsafePointer<T> {
        UnsafePointer(slot(Int(ctl.plainUInt64(at: Self.frontOff).pointee)))
    }

    /// `update()` then a copy of the current snapshot.
    @inline(__always)
    func readLatest() -> T {
        update()
        return current.pointee
    }
}

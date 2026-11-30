// FineTune/Audio/RT/RTHeartbeat.swift
// BetterTune: per-generation IO heartbeat read by the sentinel (mix-bus design sections 5 and 10.2).
import Foundation
import Synchronization

/// One heartbeat cell. The IO thread calls `beat()` once per callback; the sentinel pthread reads
/// `lastBeatNanos` / `counter` from any thread. Plain handle (no ARC); `destroy()` once, after the
/// IO thread and the sentinel stopped using it.
nonisolated struct RTHeartbeat: @unchecked Sendable {
    private let cell: UnsafeMutableRawPointer

    private static var timeOff: Int { 0 }
    private static var counterOff: Int { 8 }

    init() {
        cell = RTCacheLine.allocate(lines: 1)
        cell.initializeAtomic64(at: Self.timeOff, to: 0)
        cell.initializeAtomic64(at: Self.counterOff, to: 0)
    }

    func destroy() { RTCacheLine.free(cell) }

    /// IO thread. Wait-free, no allocation.
    @inline(__always)
    func beat() { beat(nowNanos: RTClock.nowNanos()) }

    @inline(__always)
    func beat(nowNanos: UInt64) {
        cell.atomic64(at: Self.timeOff).pointee.store(nowNanos, ordering: .relaxed)
        cell.atomic64(at: Self.counterOff).pointee.wrappingAdd(1, ordering: .releasing)
    }

    /// Time of the last beat, 0 before the first one.
    var lastBeatNanos: UInt64 { cell.atomic64(at: Self.timeOff).pointee.load(ordering: .relaxed) }

    /// Number of beats so far (wraps).
    var counter: UInt64 { cell.atomic64(at: Self.counterOff).pointee.load(ordering: .acquiring) }

    /// True when no beat arrived for more than `thresholdNanos`. A cell that never beat counts as
    /// stale only once `thresholdNanos` passed since `since` (the moment the generation went live).
    func isStale(nowNanos: UInt64, thresholdNanos: UInt64, since: UInt64) -> Bool {
        let last = max(lastBeatNanos, since)
        return nowNanos > last && nowNanos - last > thresholdNanos
    }
}

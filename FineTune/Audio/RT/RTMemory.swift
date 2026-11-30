// FineTune/Audio/RT/RTMemory.swift
// BetterTune: shared helpers for the real-time primitives (mix-bus design section 5).
import Foundation
import Synchronization

/// Cache-line geometry used to keep producer and consumer state apart.
/// Apple silicon uses 128-byte lines (L2); 128 also covers 64-byte parts.
nonisolated enum RTCacheLine {
    static let size = 128

    /// Allocates `lines` zeroed cache lines, line-aligned. Free with `free(_:)`.
    static func allocate(lines: Int) -> UnsafeMutableRawPointer {
        let bytes = lines * size
        let p = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: size)
        p.initializeMemory(as: UInt8.self, repeating: 0, count: bytes)
        return p
    }

    static func free(_ p: UnsafeMutableRawPointer) { p.deallocate() }
}

/// Monotonic clock safe to call on the IO thread (a commpage read, no syscall, no allocation).
nonisolated enum RTClock {
    @inline(__always)
    static func nowNanos() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
}

extension UnsafeMutableRawPointer {
    /// Typed atomic living at `byteOffset`. The memory must have been set up with `initializeAtomic*`.
    @inline(__always)
    nonisolated func atomic64(at byteOffset: Int) -> UnsafeMutablePointer<Atomic<UInt64>> {
        (self + byteOffset).assumingMemoryBound(to: Atomic<UInt64>.self)
    }

    @inline(__always)
    nonisolated func atomic32(at byteOffset: Int) -> UnsafeMutablePointer<Atomic<UInt32>> {
        (self + byteOffset).assumingMemoryBound(to: Atomic<UInt32>.self)
    }

    nonisolated func initializeAtomic64(at byteOffset: Int, to value: UInt64) {
        (self + byteOffset).bindMemory(to: Atomic<UInt64>.self, capacity: 1).initialize(to: Atomic(value))
    }

    nonisolated func initializeAtomic32(at byteOffset: Int, to value: UInt32) {
        (self + byteOffset).bindMemory(to: Atomic<UInt32>.self, capacity: 1).initialize(to: Atomic(value))
    }

    @inline(__always)
    nonisolated func plainUInt64(at byteOffset: Int) -> UnsafeMutablePointer<UInt64> {
        (self + byteOffset).assumingMemoryBound(to: UInt64.self)
    }
}

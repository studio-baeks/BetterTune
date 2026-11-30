// FineTune/Audio/Bus/Core/BusLoadMeter.swift
// BetterTune: callback load meter of a bus (design 4.5).
import Foundation
import Synchronization

/// Busy time over cycle time of the IO callback, as an exponential moving average over 64
/// blocks. The audio thread calls `record` once per callback; the main thread reads `load`
/// and `status`.
///
/// - EMA above 0.45 for 2 s of audio: ask for a larger aggregate buffer (`.enlargeBuffer`).
/// - EMA above 0.85: ask for the heaviest AU chain to be bypassed (`.bypassHeaviest`).
///
/// Time is passed in, never read here, so the thresholds are testable without a clock.
nonisolated final class BusLoadMeter: @unchecked Sendable {
    nonisolated enum Status: UInt32, Sendable {
        case normal = 0
        case enlargeBuffer = 1
        case bypassHeaviest = 2
    }

    static let averagingBlocks = 64.0
    static let enlargeThreshold = 0.45
    static let enlargeAfterNanos: UInt64 = 2_000_000_000
    static let bypassThreshold = 0.85

    private let loadBits = Atomic<UInt64>(Double(0).bitPattern)
    private let statusRaw = Atomic<UInt32>(Status.normal.rawValue)
    private let recordedBlocks = Atomic<UInt64>(0)

    // Audio-thread state.
    private var ema = 0.0
    private var overNanos: UInt64 = 0

    /// Smoothed load, 0 (idle) ... 1 (the callback uses its whole cycle).
    var load: Double { Double(bitPattern: loadBits.load(ordering: .relaxed)) }
    var status: Status { Status(rawValue: statusRaw.load(ordering: .relaxed)) ?? .normal }
    var blocks: UInt64 { recordedBlocks.load(ordering: .relaxed) }

    /// Audio thread.
    func record(busyNanos: UInt64, cycleNanos: UInt64) {
        guard cycleNanos > 0 else { return }
        let sample = min(Double(busyNanos) / Double(cycleNanos), 4)
        ema += (sample - ema) / Self.averagingBlocks
        loadBits.store(ema.bitPattern, ordering: .relaxed)
        recordedBlocks.wrappingAdd(1, ordering: .relaxed)

        if ema > Self.enlargeThreshold { overNanos &+= cycleNanos } else { overNanos = 0 }
        let status: Status
        if ema > Self.bypassThreshold {
            status = .bypassHeaviest
        } else if overNanos >= Self.enlargeAfterNanos {
            status = .enlargeBuffer
        } else {
            status = .normal
        }
        statusRaw.store(status.rawValue, ordering: .relaxed)
    }

    /// Main thread, between generations only (the audio thread owns the averages).
    func reset() {
        ema = 0
        overNanos = 0
        loadBits.store(0, ordering: .relaxed)
        statusRaw.store(Status.normal.rawValue, ordering: .relaxed)
    }
}

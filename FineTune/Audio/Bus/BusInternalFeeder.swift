// FineTune/Audio/Bus/BusInternalFeeder.swift
// BetterTune: producer side of `BusInternalSource` (metronome, alignment test signal).
//
// One thread renders mono blocks at the target bus's sample rate and writes them as stereo
// into the ring, keeping about two IO cycles queued. The stream is continuous (zeros between
// clicks), so ring position is time and clicks stay sample-accurate through the bus.
import Foundation
import Synchronization

nonisolated final class BusInternalFeeder: @unchecked Sendable {
    /// Renders `frames` mono frames at `sampleRate` into `mono`. Runs on the feeder thread only.
    typealias Render = @Sendable (_ mono: UnsafeMutablePointer<Float>, _ frames: Int, _ sampleRate: Double) -> Void

    static let chunkFrames = 512
    static let minTargetFrames = 256
    static let maxTargetFrames = 4096
    static let period: DispatchTimeInterval = .milliseconds(4)

    private let source: BusInternalSource
    private let mono: UnsafeMutablePointer<Float>
    private let stereo: UnsafeMutablePointer<Float>
    private let rateBits = Atomic<UInt64>(48_000.0.bitPattern)
    private let cycle = Atomic<Int>(512)
    private var render: Render?
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "bus-internal-feeder", qos: .userInteractive)

    init(source: BusInternalSource) {
        self.source = source
        mono = .allocate(capacity: Self.chunkFrames)
        mono.initialize(repeating: 0, count: Self.chunkFrames)
        stereo = .allocate(capacity: Self.chunkFrames * 2)
        stereo.initialize(repeating: 0, count: Self.chunkFrames * 2)
    }

    deinit {
        stop()
        mono.deallocate()
        stereo.deallocate()
    }

    var isRunning: Bool { timer != nil }
    var sampleRate: Double { Double(bitPattern: rateBits.load(ordering: .relaxed)) }

    /// Rate and IO cycle length of the bus that reads the source. Safe from any thread.
    func setRouting(sampleRate: Double, cycleFrames: Int) {
        if sampleRate.isFinite, sampleRate > 0 { rateBits.store(sampleRate.bitPattern, ordering: .relaxed) }
        cycle.store(max(1, cycleFrames), ordering: .relaxed)
    }

    /// Starts the feeder thread. `render` is called only from that thread.
    func start(render: @escaping Render, runsOnTimer: Bool = true) {
        stop()
        self.render = render
        source.setStreaming(true)
        guard runsOnTimer else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: Self.period, leeway: .microseconds(500))
        t.setEventHandler { [weak self] in self?.step() }
        timer = t
        t.resume()
    }

    /// Runs `block` in order with the feeder's own fill passes: on the feeder queue while the timer
    /// runs, inline otherwise (tests step the feeder by hand). Safe from the main thread.
    func perform(_ block: @escaping @Sendable () -> Void) {
        if timer != nil { queue.async(execute: block) } else { block() }
    }

    func stop() {
        if let t = timer {
            timer = nil
            t.cancel()
            queue.sync {}  // a step in flight finishes before the render closure is dropped
        }
        render = nil
        source.setStreaming(false)
        // Frames queued before the stop would play, stale, at the next start.
        source.discardQueued()
    }

    /// One fill pass: tops the ring up to about two IO cycles. Tests call this directly.
    func step() {
        // `render` is nil after stop(); a block queued before the stop then does nothing.
        guard let render else { return }
        let target = min(max(2 * cycle.load(ordering: .relaxed), Self.minTargetFrames), Self.maxTargetFrames)
        let rate = sampleRate
        var queued = source.queuedFrames
        while queued < target {
            let n = min(Self.chunkFrames, target - queued, source.freeFrames)
            guard n > 0 else { break }
            render(mono, n, rate)
            var i = 0
            while i < n {
                let v = mono[i]
                stereo[2 * i] = v
                stereo[2 * i + 1] = v
                i += 1
            }
            let written = source.writeInterleaved(stereo, frames: n)
            queued += written
            if written < n { break }
        }
    }
}

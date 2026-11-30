// FineTune/Audio/Bus/BusSentinel.swift
// BetterTune: fail-open watchdog for bus generations (design 10.2).
import Foundation
import os

/// Watches the heartbeat of every started generation. A generation whose callback counter
/// has not moved for `deadAfter` seconds is failed open: its taps are destroyed (Mach IPC,
/// safe from any thread), which un-mutes the processes they captured, and the generation is
/// marked failed so the controller can rebuild it. The sentinel never waits for the main
/// actor and never stops a possibly stuck aggregate.
///
/// `poll(now:)` holds all the logic and takes the time as an argument, so tests drive it
/// with the simulated clock. `BusSentinelThread` calls it every 100 ms in production.
nonisolated final class BusSentinel: @unchecked Sendable {
    struct Config: Sendable {
        var pollInterval = 0.1
        /// No callback for this long: fail open (design: 300 ms).
        var deadAfter = 0.3
    }

    struct Watch: Sendable {
        var heartbeat: @Sendable () -> Int
        var taps: [TapHandle]
        var destroyTap: @Sendable (TapHandle) -> Void
        var lastCount: Int
        var lastProgress: TimeInterval
        var failed = false
    }

    let config: Config
    private let lock = OSAllocatedUnfairLock(initialState: [Int: Watch]())
    /// Called from `poll` after taps were destroyed; the controller may use it to wake up.
    var onFail: (@Sendable (Int) -> Void)?

    init(config: Config = Config()) { self.config = config }

    /// Starts watching generation `id` from `now`. `heartbeat` returns a counter that grows
    /// with every callback.
    func watch(id: Int, now: TimeInterval, taps: [TapHandle], heartbeat: @escaping @Sendable () -> Int,
               destroyTap: @escaping @Sendable (TapHandle) -> Void) {
        let count = heartbeat()
        lock.withLock {
            $0[id] = Watch(heartbeat: heartbeat, taps: taps, destroyTap: destroyTap, lastCount: count, lastProgress: now)
        }
    }

    func unwatch(id: Int) { lock.withLock { _ = $0.removeValue(forKey: id) } }

    func isFailed(_ id: Int) -> Bool { lock.withLock { $0[id]?.failed ?? false } }
    var watchedCount: Int { lock.withLock { $0.count } }

    /// One sentinel tick.
    func poll(now: TimeInterval) {
        let newlyFailed = lock.withLock { watches -> [(Int, [TapHandle], @Sendable (TapHandle) -> Void)] in
            var failed: [(Int, [TapHandle], @Sendable (TapHandle) -> Void)] = []
            for (id, var w) in watches where !w.failed {
                let count = w.heartbeat()
                if count != w.lastCount {
                    w.lastCount = count
                    w.lastProgress = now
                } else if now - w.lastProgress >= config.deadAfter {
                    w.failed = true
                    failed.append((id, w.taps, w.destroyTap))
                }
                watches[id] = w
            }
            return failed
        }
        for (id, taps, destroy) in newlyFailed {
            for tap in taps { destroy(tap) }
            onFail?(id)
        }
    }
}

/// Runs `BusSentinel.poll` on a dedicated thread (not GCD, no main-actor dependency).
nonisolated final class BusSentinelThread: @unchecked Sendable {
    private let sentinel: BusSentinel
    private let wake = DispatchSemaphore(value: 0)
    private let exited = DispatchSemaphore(value: 0)
    private let running = OSAllocatedUnfairLock(initialState: false)

    init(sentinel: BusSentinel) { self.sentinel = sentinel }

    func start() {
        let already = running.withLock { r -> Bool in defer { r = true }; return r }
        guard !already else { return }
        let thread = Thread { [self] in
            while running.withLock({ $0 }) {
                sentinel.poll(now: ProcessInfo.processInfo.systemUptime)
                _ = wake.wait(timeout: .now() + sentinel.config.pollInterval)
            }
            exited.signal()
        }
        thread.name = "bus-sentinel"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// Stops the thread and waits for it to leave its loop.
    func stop() {
        let was = running.withLock { r -> Bool in defer { r = false }; return r }
        guard was else { return }
        wake.signal()
        exited.wait()
    }
}

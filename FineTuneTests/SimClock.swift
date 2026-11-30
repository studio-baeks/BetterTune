// FineTuneTests/SimClock.swift
// Deterministic logical clock: scheduled work, periodic callback tickers, no wall-clock sleeps.
import Foundation
@testable import FineTune

nonisolated final class SimClock: @unchecked Sendable {
    final class Item {
        let id: Int
        let due: TimeInterval
        var work: (() -> Void)?
        init(id: Int, due: TimeInterval, work: @escaping () -> Void) { self.id = id; self.due = due; self.work = work }
    }

    /// A periodic callback source (an aggregate's IO cycle). `fire` receives its own due time.
    final class Ticker {
        let id: Int
        var due: TimeInterval
        let period: TimeInterval
        var active = true
        let fire: (TimeInterval) -> Void
        init(id: Int, due: TimeInterval, period: TimeInterval, fire: @escaping (TimeInterval) -> Void) {
            self.id = id; self.due = due; self.period = period; self.fire = fire
        }
    }

    private(set) var now: TimeInterval = 0
    private var items: [Item] = []
    private var tickers: [Ticker] = []
    private var counter = 0

    @discardableResult
    func schedule(after seconds: TimeInterval, _ work: @escaping () -> Void) -> Item {
        counter += 1
        let item = Item(id: counter, due: now + max(0, seconds), work: work)
        items.append(item)
        return item
    }

    func cancel(_ item: Item) { item.work = nil }

    func addTicker(firstDue: TimeInterval, period: TimeInterval, _ fire: @escaping (TimeInterval) -> Void) -> Ticker {
        counter += 1
        let t = Ticker(id: counter, due: firstDue, period: period, fire: fire)
        tickers.append(t)
        return t
    }

    func remove(_ ticker: Ticker) {
        ticker.active = false
        tickers.removeAll { $0 === ticker }
    }

    /// Time that passes while the caller blocks inside a HAL call: callbacks keep running,
    /// scheduled work does not.
    func consume(_ seconds: TimeInterval) { advance(to: now + max(0, seconds), runScheduled: false) }

    func run(for seconds: TimeInterval) { advance(to: now + seconds, runScheduled: true) }

    func advance(to target: TimeInterval, runScheduled: Bool) {
        while true {
            items.removeAll { $0.work == nil }
            let nextTicker = tickers.filter { $0.active && $0.due <= target }.min { ($0.due, $0.id) < ($1.due, $1.id) }
            let nextItem = runScheduled ? items.filter { $0.due <= target }.min { ($0.due, $0.id) < ($1.due, $1.id) } : nil
            if let t = nextTicker, nextItem == nil || (t.due, 0) <= (nextItem!.due, 1) {
                let due = t.due
                t.due += t.period
                now = max(now, due)
                t.fire(due)
            } else if let item = nextItem {
                now = max(now, item.due)
                let work = item.work
                item.work = nil
                work?()
            } else {
                break
            }
        }
        now = max(now, target)
    }
}

/// `EngineScheduling` over the logical clock.
@MainActor
final class SimScheduler: EngineScheduling {
    let clock: SimClock
    init(clock: SimClock) { self.clock = clock }

    func schedule(after seconds: TimeInterval, _ work: @escaping @MainActor () -> Void) -> EngineScheduledWork {
        let item = clock.schedule(after: seconds) { MainActor.assumeIsolated { work() } }
        return EngineScheduledWork { [clock] in clock.cancel(item) }
    }
}

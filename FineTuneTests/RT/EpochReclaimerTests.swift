// FineTuneTests/RT/EpochReclaimerTests.swift
// BetterTune: EpochReclaimer, EpochPointer and EpochReader tests, including a poisoned-free stress.
import Testing
import Foundation
import Synchronization
@testable import FineTune

nonisolated private let kMagic: UInt64 = 0xC0FF_EE00_1234_5678
nonisolated private let kPoison: UInt64 = 0xDEAD_DEAD_DEAD_DEAD

/// Test object: 4 words that all equal `kMagic` while alive and all `kPoison` after free.
nonisolated private func makeObject(_ tag: UInt64) -> UnsafeMutableRawPointer {
    let p = UnsafeMutablePointer<UInt64>.allocate(capacity: 4)
    p[0] = kMagic; p[1] = kMagic; p[2] = kMagic; p[3] = tag
    return UnsafeMutableRawPointer(p)
}

nonisolated private func poisonAndFree(_ raw: UnsafeMutableRawPointer) {
    let p = raw.assumingMemoryBound(to: UInt64.self)
    p[0] = kPoison; p[1] = kPoison; p[2] = kPoison
    p.deallocate()
}

nonisolated private final class FreeLog: @unchecked Sendable {
    let freed = Atomic<Int>(0)
    var free: @Sendable (UnsafeMutableRawPointer) -> Void {
        { [self] p in
            freed.add(1, ordering: .relaxed)
            poisonAndFree(p)
        }
    }
    var count: Int { freed.load(ordering: .sequentiallyConsistent) }
}

@Suite("EpochReclaimer")
nonisolated struct EpochReclaimerTests {

    private static let s: UInt64 = 1_000_000_000

    @Test("Atomic pointer cells are representable and round-trip")
    func atomicPointerRepresentable() {
        let cell = EpochPointer()
        defer { cell.destroy() }
        #expect(cell.load() == nil)
        let a = makeObject(1)
        #expect(cell.exchange(a) == nil)
        #expect(cell.load() == a)
        let b = makeObject(2)
        #expect(cell.exchange(b) == a)
        poisonAndFree(a)
        poisonAndFree(b)
    }

    @Test("with no readers a retired object is freed at the next reclaim")
    func noReaders() {
        let r = EpochReclaimer()
        let log = FreeLog()
        r.retire(makeObject(1), free: log.free)
        #expect(r.pendingCount == 1)
        #expect(r.reclaim() == 1)
        #expect(log.count == 1)
        #expect(r.pendingCount == 0)
        #expect(r.reclaim() == 0)
    }

    @Test("a reader that entered before the retire blocks the free until it re-enters or leaves")
    func readerBlocks() throws {
        let r = EpochReclaimer()
        let log = FreeLog()
        let reader = try #require(r.registerReader())
        reader.enter(nowNanos: 100)
        r.retire(makeObject(1), free: log.free)
        #expect(r.reclaim(nowNanos: 200) == 0)
        #expect(log.count == 0)
        reader.enter(nowNanos: 300)             // next callback: it now sees the new pointer
        #expect(r.reclaim(nowNanos: 400) == 1)
        #expect(log.count == 1)

        reader.enter(nowNanos: 500)
        r.retire(makeObject(2), free: log.free)
        #expect(r.reclaim(nowNanos: 600) == 0)
        reader.leave()
        #expect(r.reclaim(nowNanos: 700) == 1)
    }

    @Test("objects retired in different epochs are freed as the slowest reader advances")
    func staggeredEpochs() throws {
        let r = EpochReclaimer()
        let log = FreeLog()
        let fast = try #require(r.registerReader())
        let slow = try #require(r.registerReader())
        fast.enter(nowNanos: 10); slow.enter(nowNanos: 10)
        r.retire(makeObject(1), free: log.free)          // epoch e0
        fast.enter(nowNanos: 20)
        r.retire(makeObject(2), free: log.free)          // epoch e0+1
        fast.enter(nowNanos: 30)
        #expect(r.reclaim(nowNanos: 40) == 0)            // slow still at e0
        slow.enter(nowNanos: 50)                          // slow catches up to the current epoch
        #expect(r.reclaim(nowNanos: 60) == 2)
        #expect(log.count == 2)
    }

    @Test("a reader silent for more than 1 s is ignored; exactly 1 s still counts")
    func silentReaderIgnored() throws {
        let r = EpochReclaimer()
        let log = FreeLog()
        let reader = try #require(r.registerReader())
        reader.enter(nowNanos: 5 * Self.s)
        r.retire(makeObject(1), free: log.free)
        #expect(r.reclaim(nowNanos: 6 * Self.s) == 0)                   // exactly 1 s: still live
        #expect(r.reclaim(nowNanos: 6 * Self.s + 1) == 1)               // beyond: ignored
        // The ignored reader wakes up and reads again: it is live at the current epoch.
        reader.enter(nowNanos: 10 * Self.s)
        r.retire(makeObject(2), free: log.free)
        #expect(r.reclaim(nowNanos: 10 * Self.s + 1) == 0)
        reader.enter(nowNanos: 10 * Self.s + 2)
        #expect(r.reclaim(nowNanos: 10 * Self.s + 3) == 1)
    }

    @Test("a stalled reader does not pin memory forever, other readers keep working")
    func stalledReaderWithActivePeer() throws {
        let r = EpochReclaimer()
        let log = FreeLog()
        let stalled = try #require(r.registerReader())
        let live = try #require(r.registerReader())
        stalled.enter(nowNanos: 0)
        var now: UInt64 = 1
        for i in 0..<50 {
            live.enter(nowNanos: now)
            r.retire(makeObject(UInt64(i)), free: log.free)
            now += Self.s / 10                   // 100 ms per round
            live.enter(nowNanos: now)
            r.reclaim(nowNanos: now)
        }
        // After more than 1 s the stalled reader stopped counting; nearly everything is freed.
        #expect(log.count >= 40)
        #expect(r.pendingCount <= 10)
        _ = r.reclaim(nowNanos: now + 1)
    }

    @Test("a reader that never entered does not block")
    func neverEntered() throws {
        let r = EpochReclaimer()
        let log = FreeLog()
        _ = try #require(r.registerReader())
        r.retire(makeObject(1), free: log.free)
        #expect(r.reclaim() == 1)
    }

    @Test("reader slots are bounded, released slots are reusable and start quiescent")
    func slots() throws {
        let r = EpochReclaimer(maxReaders: 3)
        let a = try #require(r.registerReader())
        let b = try #require(r.registerReader())
        let c = try #require(r.registerReader())
        #expect(Set([a.index, b.index, c.index]).count == 3)
        #expect(r.registerReader() == nil)
        a.enter(nowNanos: 1)
        r.unregister(a)
        #expect(r.minActiveEpoch(nowNanos: 2) == .max)       // unregistered slot no longer counts
        let d = try #require(r.registerReader())
        #expect(d.index == a.index)
        #expect(r.minActiveEpoch(nowNanos: 2) == .max)       // fresh slot has not entered yet
        _ = (b, c)
    }

    @Test("publish swaps the cell and retires the old object; first publish retires nothing")
    func publishAndRetire() throws {
        let r = EpochReclaimer()
        let log = FreeLog()
        let cell = EpochPointer()
        defer { cell.destroy() }
        r.publish(makeObject(1), in: cell, free: log.free)
        #expect(r.pendingCount == 0)
        r.publish(makeObject(2), in: cell, free: log.free)
        #expect(r.pendingCount == 1)
        #expect(r.reclaim() == 1)
        r.publish(nil, in: cell, free: log.free)
        #expect(r.reclaim() == 1)
        #expect(log.count == 2)
        #expect(cell.load() == nil)
    }

    @Test("epoch advances once per retire and starts above zero")
    func epochCounter() {
        let r = EpochReclaimer()
        let start = r.currentEpoch
        #expect(start >= 1)
        let log = FreeLog()
        r.retire(makeObject(1), free: log.free)
        r.retire(makeObject(2), free: log.free)
        #expect(r.currentEpoch == start + 2)
        r.reclaim()
    }

    @Test("typed retire deinitializes and frees")
    func typedRetire() {
        nonisolated final class Canary { static let deinits = Atomic<Int>(0); deinit { Self.deinits.add(1, ordering: .relaxed) } }
        let before = Canary.deinits.load(ordering: .relaxed)
        let r = EpochReclaimer()
        let p = UnsafeMutablePointer<Canary>.allocate(capacity: 1)
        p.initialize(to: Canary())
        r.retire(p)
        r.reclaim()
        #expect(Canary.deinits.load(ordering: .relaxed) == before + 1)
    }

    @Test("dropping the reclaimer frees whatever is still queued")
    func deinitFrees() throws {
        let log = FreeLog()
        do {
            let r = EpochReclaimer()
            let reader = try #require(r.registerReader())
            reader.enter(nowNanos: 1)
            r.retire(makeObject(1), free: log.free)
            #expect(r.reclaim(nowNanos: 2) == 0)
        }
        #expect(log.count == 1)
    }

    @Test("stress: readers never observe freed memory while a writer republishes continuously")
    func stressPoisonedFree() throws {
        let r = EpochReclaimer(maxReaders: 8)
        let cell = EpochPointer(initial: makeObject(0))
        let log = FreeLog()
        let publishes = 100_000
        let stop = AtomicBox()
        let corrupt = AtomicBox()
        let observations = AtomicBox()
        let readerCount = 3
        let readers = try (0..<readerCount).map { _ in try #require(r.registerReader()) }

        var bodies: [@Sendable () -> Void] = []
        for reader in readers {
            bodies.append {
                var n = 0
                while stop.current == 0 {
                    reader.enter()
                    // Hold the pointer across several reads to widen the race window.
                    if let p = cell.load()?.assumingMemoryBound(to: UInt64.self) {
                        for _ in 0..<4 {
                            if p[0] != kMagic || p[1] != kMagic || p[2] != kMagic { corrupt.add(1) }
                        }
                    } else {
                        corrupt.add(1)
                    }
                    n += 1
                }
                observations.add(n)
            }
        }
        bodies.append {
            for i in 1...publishes {
                r.publish(makeObject(UInt64(i)), in: cell, free: log.free)
                if i % 16 == 0 { r.reclaim() }
            }
            // Let readers drain past the last retire, then stop them.
            while r.pendingCount > 1 {
                r.reclaim()
                sched_yield()
            }
            stop.set(1)
        }
        runConcurrently(bodies)

        #expect(corrupt.current == 0)
        #expect(observations.current > 0)
        for reader in readers { r.unregister(reader) }
        r.reclaim()
        #expect(log.count == publishes)             // every replaced object (0..publishes-1) was freed exactly once
        if let last = cell.exchange(nil) { poisonAndFree(last) }
        cell.destroy()
    }
}

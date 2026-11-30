// FineTuneTests/RT/SPSCRingTests.swift
// BetterTune: SPSCRing functional and stress tests.
import Testing
import Foundation
@testable import FineTune

@Suite("SPSCRing")
nonisolated struct SPSCRingTests {

    @Test("capacity must be a power of two between 2 and 2^30")
    func capacityValidation() {
        for bad in [-8, -1, 0, 1, 3, 5, 6, 7, 12, 100, 1000, (1 << 30) + 1, 1 << 31] {
            #expect(SPSCRing<UInt32>(capacity: bad) == nil, "capacity \(bad)")
        }
        for good in [2, 4, 8, 64, 1024] {
            let ring = SPSCRing<UInt32>(capacity: good)
            #expect(ring?.capacity == good)
            ring?.destroy()
        }
    }

    @Test("empty ring pops nil")
    func emptyPop() throws {
        let ring = try #require(SPSCRing<UInt64>(capacity: 4))
        defer { ring.destroy() }
        #expect(ring.pop() == nil)
        #expect(ring.isEmpty)
        #expect(ring.count == 0)
    }

    @Test("FIFO order across many wraparounds")
    func fifoWrap() throws {
        let ring = try #require(SPSCRing<UInt64>(capacity: 8))
        defer { ring.destroy() }
        var next: UInt64 = 0
        var expect: UInt64 = 0
        for round in 0..<1000 {
            let burst = 1 + round % 8
            for _ in 0..<burst { #expect(ring.push(next)); next += 1 }
            for _ in 0..<burst { #expect(ring.pop() == expect); expect += 1 }
        }
        #expect(ring.pop() == nil)
        #expect(ring.droppedCount == 0)
    }

    @Test("full ring drops the newest element and counts it")
    func dropNewest() throws {
        let ring = try #require(SPSCRing<UInt32>(capacity: 4))
        defer { ring.destroy() }
        for i in 0..<4 { #expect(ring.push(UInt32(i))) }
        #expect(ring.count == 4)
        #expect(!ring.push(100))
        #expect(!ring.push(101))
        #expect(ring.droppedCount == 2)
        // Queued items are intact and in order; the dropped ones never appear.
        #expect((0..<4).compactMap { _ in ring.pop() } == [0, 1, 2, 3])
        #expect(ring.pop() == nil)
        // Space is usable again after draining.
        #expect(ring.push(7))
        #expect(ring.pop() == 7)
        #expect(ring.droppedCount == 2)
    }

    @Test("drain honours its limit")
    func drainLimit() throws {
        let ring = try #require(SPSCRing<UInt32>(capacity: 16))
        defer { ring.destroy() }
        for i in 0..<10 { ring.push(UInt32(i)) }
        var seen: [UInt32] = []
        #expect(ring.drain(limit: 4) { seen.append($0) } == 4)
        #expect(seen == [0, 1, 2, 3])
        #expect(ring.drain { seen.append($0) } == 6)
        #expect(seen.count == 10)
        #expect(ring.drain(limit: 0) { _ in Issue.record("must not be called") } == 0)
    }

    @Test("indices survive a very long run (wrap of the masked position, not the counter)")
    func longRun() throws {
        let ring = try #require(SPSCRing<UInt64>(capacity: 2))
        defer { ring.destroy() }
        for i in 0..<200_000 as Range<UInt64> {
            #expect(ring.push(i))
            #expect(ring.pop() == i)
        }
    }

    @Test("large elements are copied whole")
    func wideElement() throws {
        struct Wide: BitwiseCopyable, Equatable { var a: UInt64, b: UInt64, c: UInt64, d: UInt64, e: UInt64 }
        let ring = try #require(SPSCRing<Wide>(capacity: 4))
        defer { ring.destroy() }
        let w = Wide(a: 1, b: .max, c: 3, d: 0, e: 0xDEADBEEF)
        ring.push(w)
        #expect(ring.pop() == w)
    }

    @Test("stress: 2M elements arrive in order, none lost, producer retries when full")
    func stressLossless() throws {
        let ring = try #require(SPSCRing<UInt64>(capacity: 1024))
        defer { ring.destroy() }
        let total: UInt64 = 2_000_000
        let bad = AtomicBox()
        let received = AtomicBox()
        runConcurrently([
            {
                var i: UInt64 = 0
                while i < total {
                    if ring.push(i) { i += 1 }
                }
            },
            {
                var expect: UInt64 = 0
                while expect < total {
                    if let v = ring.pop() {
                        if v != expect { bad.add(1) }
                        expect += 1
                    }
                }
                received.set(Int(expect))
            },
        ])
        #expect(bad.current == 0)
        #expect(received.current == Int(total))
        #expect(ring.pop() == nil)
    }

    @Test("stress: overflowing producer never corrupts order; received plus dropped equals pushed")
    func stressDropping() throws {
        let ring = try #require(SPSCRing<UInt64>(capacity: 64))
        defer { ring.destroy() }
        let total: UInt64 = 2_000_000
        let producerDone = AtomicBox()
        let bad = AtomicBox()
        let received = AtomicBox()
        runConcurrently([
            {
                for i in 0..<total { ring.push(i) }
                producerDone.set(1)
            },
            {
                var last: UInt64? = nil
                var n = 0
                while true {
                    let finished = producerDone.current == 1
                    if let v = ring.pop() {
                        if let l = last, v <= l { bad.add(1) }
                        last = v
                        n += 1
                    } else if finished {
                        break
                    }
                }
                received.set(n)
            },
        ])
        #expect(bad.current == 0)
        #expect(UInt64(received.current) + ring.droppedCount == total)
    }

    @Test("stress: consumer on one thread, producer on another, both directions of use")
    func stressBothDirections() throws {
        let ab = try #require(SPSCRing<UInt64>(capacity: 256))
        let ba = try #require(SPSCRing<UInt64>(capacity: 256))
        defer { ab.destroy(); ba.destroy() }
        let rounds: UInt64 = 300_000
        let bad = AtomicBox()
        runConcurrently([
            {   // ping: sends i, expects i + 1 back
                for i in 0..<rounds {
                    while !ab.push(i) {}
                    while true {
                        if let v = ba.pop() { if v != i &+ 1 { bad.add(1) }; break }
                    }
                }
            },
            {   // pong
                for _ in 0..<rounds {
                    while true {
                        if let v = ab.pop() { while !ba.push(v &+ 1) {}; break }
                    }
                }
            },
        ])
        #expect(bad.current == 0)
    }
}

// FineTuneTests/RT/TripleBufferTests.swift
// BetterTune: TripleBuffer functional and stress tests.
import Testing
import Foundation
@testable import FineTune

/// A wide snapshot whose words must always agree; a torn read shows as a mismatch.
nonisolated struct WideSnapshot: BitwiseCopyable, Equatable {
    var seq: UInt64
    var w1: UInt64, w2: UInt64, w3: UInt64, w4: UInt64, w5: UInt64, w6: UInt64, w7: UInt64
    var w8: UInt64, w9: UInt64, w10: UInt64, w11: UInt64, w12: UInt64, w13: UInt64, w14: UInt64

    init(_ v: UInt64) {
        seq = v
        w1 = v; w2 = v; w3 = v; w4 = v; w5 = v; w6 = v; w7 = v
        w8 = v; w9 = v; w10 = v; w11 = v; w12 = v; w13 = v; w14 = v
    }

    var isConsistent: Bool {
        w1 == seq && w2 == seq && w3 == seq && w4 == seq && w5 == seq && w6 == seq && w7 == seq
            && w8 == seq && w9 == seq && w10 == seq && w11 == seq && w12 == seq && w13 == seq && w14 == seq
    }
}

@Suite("TripleBuffer")
nonisolated struct TripleBufferTests {

    @Test("reader sees the initial value before any publish")
    func initialValue() {
        let tb = TripleBuffer<UInt64>(initial: 42)
        defer { tb.destroy() }
        #expect(tb.current.pointee == 42)
        #expect(tb.update() == false)
        #expect(tb.readLatest() == 42)
    }

    @Test("update reports whether something new arrived")
    func updateFlag() {
        let tb = TripleBuffer<UInt64>(initial: 0)
        defer { tb.destroy() }
        tb.publish(1)
        #expect(tb.update())
        #expect(tb.current.pointee == 1)
        #expect(!tb.update())
        #expect(tb.current.pointee == 1)
    }

    @Test("latest wins: intermediate snapshots are overwritten, never reordered")
    func latestWins() {
        let tb = TripleBuffer<UInt64>(initial: 0)
        defer { tb.destroy() }
        for v in 1...50 as ClosedRange<UInt64> { tb.publish(v) }
        #expect(tb.readLatest() == 50)
        #expect(!tb.update())
        tb.publish(51)
        tb.publish(52)
        #expect(tb.readLatest() == 52)
    }

    @Test("alternating publish and read walks every slot permutation")
    func permutations() {
        let tb = TripleBuffer<UInt64>(initial: 0)
        defer { tb.destroy() }
        var v: UInt64 = 0
        for pattern in 0..<600 {
            let pubs = pattern % 4          // 0...3 publishes between reads
            for _ in 0..<pubs { v += 1; tb.publish(v) }
            let got = tb.readLatest()
            #expect(got == v)
        }
    }

    @Test("current stays stable until the next update even while the writer keeps publishing")
    func readerSnapshotStable() {
        let tb = TripleBuffer<WideSnapshot>(initial: WideSnapshot(0))
        defer { tb.destroy() }
        tb.publish(WideSnapshot(1))
        tb.update()
        let held = tb.current
        for v in 2...20 as ClosedRange<UInt64> { tb.publish(WideSnapshot(v)) }
        #expect(held.pointee == WideSnapshot(1))
        #expect(held.pointee.isConsistent)
    }

    @Test("in-place publish fills the writer slot")
    func inPlacePublish() {
        let tb = TripleBuffer<WideSnapshot>(initial: WideSnapshot(0))
        defer { tb.destroy() }
        tb.publish(in: { $0.pointee = WideSnapshot(9) })
        #expect(tb.readLatest() == WideSnapshot(9))
        tb.publish(in: { p in p.pointee.seq = 0; p.pointee = WideSnapshot(10) })
        #expect(tb.readLatest() == WideSnapshot(10))
    }

    @Test("zero-sized snapshot type does not break the slot math")
    func emptyType() {
        struct Empty: BitwiseCopyable {}
        let tb = TripleBuffer<Empty>(initial: Empty())
        defer { tb.destroy() }
        tb.publish(Empty())
        #expect(tb.update())
    }

    @Test("stress: no torn snapshots, sequence never goes backwards, final value arrives")
    func stressTearing() {
        let tb = TripleBuffer<WideSnapshot>(initial: WideSnapshot(0))
        defer { tb.destroy() }
        let total: UInt64 = 1_000_000
        let torn = AtomicBox()
        let backwards = AtomicBox()
        let reads = AtomicBox()
        let finalSeen = AtomicBox()
        runConcurrently([
            {
                for v in 1...total { tb.publish(WideSnapshot(v)) }
            },
            {
                var last: UInt64 = 0
                var n = 0
                while last < total {
                    tb.update()
                    let snap = tb.current.pointee
                    if !snap.isConsistent { torn.add(1) }
                    if snap.seq < last { backwards.add(1) }
                    last = snap.seq
                    n += 1
                }
                reads.set(n)
                finalSeen.set(Int(last))
            },
        ])
        #expect(torn.current == 0)
        #expect(backwards.current == 0)
        #expect(finalSeen.current == Int(total))
        #expect(reads.current > 0)
    }

    @Test("stress: slow writer, fast reader sees every change in order")
    func stressSlowWriter() {
        let tb = TripleBuffer<UInt64>(initial: 0)
        defer { tb.destroy() }
        let total: UInt64 = 20_000
        let bad = AtomicBox()
        runConcurrently([
            {
                for v in 1...total {
                    tb.publish(v)
                    // Give the reader time to observe each value so none are overwritten.
                    var spin = 0
                    while spin < 200 { spin += 1 }
                }
            },
            {
                var last: UInt64 = 0
                while last < total {
                    if tb.update() {
                        let v = tb.current.pointee
                        if v <= last { bad.add(1) }
                        last = v
                    }
                }
            },
        ])
        #expect(bad.current == 0)
    }
}

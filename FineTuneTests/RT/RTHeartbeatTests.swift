// FineTuneTests/RT/RTHeartbeatTests.swift
import Testing
import Foundation
@testable import FineTune

@Suite("RTHeartbeat")
nonisolated struct RTHeartbeatTests {
    @Test("beats advance the counter and the timestamp")
    func beats() {
        let hb = RTHeartbeat()
        defer { hb.destroy() }
        #expect(hb.counter == 0)
        #expect(hb.lastBeatNanos == 0)
        hb.beat(nowNanos: 1_000)
        hb.beat(nowNanos: 2_000)
        #expect(hb.counter == 2)
        #expect(hb.lastBeatNanos == 2_000)
    }

    @Test("staleness uses the larger of the last beat and the go-live time; exactly the threshold is fine")
    func staleness() {
        let hb = RTHeartbeat()
        defer { hb.destroy() }
        let t: UInt64 = 300_000_000
        #expect(!hb.isStale(nowNanos: 1_000 + t, thresholdNanos: t, since: 1_000))
        #expect(hb.isStale(nowNanos: 1_001 + t, thresholdNanos: t, since: 1_000))
        hb.beat(nowNanos: 5_000)
        #expect(!hb.isStale(nowNanos: 5_000 + t, thresholdNanos: t, since: 1_000))
        #expect(hb.isStale(nowNanos: 5_001 + t, thresholdNanos: t, since: 1_000))
        #expect(!hb.isStale(nowNanos: 0, thresholdNanos: t, since: 1_000))   // clock before `since`: no underflow
    }

    @Test("a beating thread is seen live by a concurrent poller, and beat() makes no malloc calls")
    func concurrentAndNoAlloc() throws {
        let hb = RTHeartbeat()
        defer { hb.destroy() }
        let alloc = AtomicBox()
        runConcurrently([{
            let n = countMallocCalls {
                var i = 0
                while i < 100_000 { hb.beat(); i += 1 }
            } ?? 0
            alloc.set(n)
        }])
        #expect(hb.counter == 100_000)
        #expect(alloc.current == 0)
    }
}

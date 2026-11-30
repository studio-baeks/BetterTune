// FineTuneTests/RT/RTFloatAndAllocationTests.swift
// BetterTune: FTZ helper tests and the "no allocation on the RT path" probe.
import Testing
import Foundation
import Synchronization
@testable import FineTune

@Suite("RTFloatEnvironment")
nonisolated struct RTFloatEnvironmentTests {

    /// Multiplies through memory so the compiler cannot constant-fold the denormal arithmetic.
    @inline(never)
    private static func halve(_ p: UnsafeMutablePointer<Float>) -> Float { p.pointee * 0.5 }

    /// FPCR is per thread, so each check runs on a fresh thread and restores nothing it did not set.
    @Test("flush-to-zero turns denormal results into zero on that thread only, and restores")
    func ftzEffect() {
        let result = Mutex<(before: Bool, enabled: Bool, flushed: Float, restored: Float, after: Bool)?>(nil)
        runConcurrently([{
            let p = UnsafeMutablePointer<Float>.allocate(capacity: 1)
            defer { p.deallocate() }
            p.pointee = Float.leastNormalMagnitude          // halving gives a denormal
            let before = RTFloatEnvironment.isFlushToZeroEnabled
            let saved = RTFloatEnvironment.enableFlushToZero()
            let enabled = RTFloatEnvironment.isFlushToZeroEnabled
            let flushed = Self.halve(p)
            RTFloatEnvironment.restore(saved)
            let restored = Self.halve(p)
            result.withLock { $0 = (before, enabled, flushed, restored, RTFloatEnvironment.isFlushToZeroEnabled) }
        }])
        let r = result.withLock { $0 }
        #expect(r?.before == false)
        #expect(r?.enabled == true)
        #expect(r?.flushed == 0)
        #expect((r?.restored ?? 0) > 0)
        #expect(r?.after == false)
    }

    @Test("enabling twice is idempotent and the returned state restores the original")
    func idempotent() {
        let ok = Mutex(false)
        runConcurrently([{
            let first = RTFloatEnvironment.enableFlushToZero()
            let second = RTFloatEnvironment.enableFlushToZero()
            let still = RTFloatEnvironment.isFlushToZeroEnabled
            RTFloatEnvironment.restore(second)          // restores to "enabled"
            let afterSecond = RTFloatEnvironment.isFlushToZeroEnabled
            RTFloatEnvironment.restore(first)           // restores to "disabled"
            let afterFirst = RTFloatEnvironment.isFlushToZeroEnabled
            ok.withLock { $0 = still && afterSecond && !afterFirst }
        }])
        #expect(ok.withLock { $0 })
    }

    @Test("other threads are unaffected")
    func perThread() {
        let mainThreadFlag = Mutex(true)
        runConcurrently([{
            let saved = RTFloatEnvironment.enableFlushToZero()
            runConcurrently([{ mainThreadFlag.withLock { $0 = RTFloatEnvironment.isFlushToZeroEnabled } }])
            RTFloatEnvironment.restore(saved)
        }])
        #expect(mainThreadFlag.withLock { $0 } == false)
    }
}

@Suite("RT allocation freedom")
nonisolated struct RTAllocationTests {

    @inline(never)
    private static func controlAllocation() -> Int {
        let a = [UInt8](repeating: 1, count: 4096)
        return a.count
    }

    /// Runs the IO-thread entry points of every primitive 200k times on one thread and counts
    /// malloc-family calls through libmalloc's hook. The control allocation proves the probe works;
    /// under AddressSanitizer the hook is bypassed, the control reads 0 and the check is skipped
    /// (the other sanitizer-free run is authoritative).
    @Test("reader and producer paths of every primitive make zero malloc calls")
    func noAllocationOnRTPaths() throws {
        let ring = try #require(SPSCRing<UInt64>(capacity: 64))
        let triple = TripleBuffer<WideSnapshot>(initial: WideSnapshot(0))
        let box = try #require(ParamMailbox())
        let reclaimer = EpochReclaimer()
        let cell = EpochPointer(initial: UnsafeMutableRawPointer.allocate(byteCount: 64, alignment: 16))
        let reader = try #require(reclaimer.registerReader())
        defer {
            ring.destroy(); triple.destroy(); box.destroy()
            if let p = cell.exchange(nil) { p.deallocate() }
            cell.destroy()
        }
        // Pre-fill outside the measured region so the RT-side calls have work to do.
        for i in 0..<32 { ring.push(UInt64(i)) }
        for i in 0..<32 { box.postCommand(MailboxRecord(kind: UInt32(i))) }
        triple.publish(WideSnapshot(1))

        let allocations = Mutex<(control: Int, rt: Int)?>(nil)
        runConcurrently([{
            let control = countMallocCalls { _ = Self.controlAllocation() } ?? -1
            var checksum: UInt64 = 0
            // One pass outside the measured region lets the Swift runtime finish lazy one-time
            // metadata setup (generic closures), which is not RT-path allocation.
            @inline(never) func pass(_ i: Int) {
                reader.enter()
                if let p = cell.load() { checksum &+= UInt64(UInt(bitPattern: p) & 1) }
                if triple.update() { checksum &+= triple.current.pointee.seq }
                if let v = ring.pop() { checksum &+= v }
                ring.push(UInt64(i))
                box.drainCommands(limit: 4) { checksum &+= UInt64($0.kind) }
                box.postCommand(MailboxRecord(kind: UInt32(truncatingIfNeeded: i)))
                box.postEvent(MailboxRecord(kind: 7, a: checksum))
                box.events.drain(limit: 2) { _ in }
                reader.leave()
            }
            pass(0)
            // A `while` loop: iterating a Range in this debug build allocates by itself.
            let rt = countMallocCalls {
                var i = 0
                while i < 200_000 { pass(i); i += 1 }
            } ?? -1
            _ = RTFloatEnvironment.enableFlushToZero()
            allocations.withLock { $0 = (control, rt) }
        }])
        let got = try #require(allocations.withLock { $0 })
        guard got.control > 0 else {
            // Probe unavailable (sanitizer malloc interposition): nothing meaningful to assert.
            return
        }
        #expect(got.rt == 0)
    }
}

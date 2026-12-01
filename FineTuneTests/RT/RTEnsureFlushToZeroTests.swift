// FineTuneTests/RT/RTEnsureFlushToZeroTests.swift
// The idempotent IO-callback entry that the legacy engine calls on every callback.
import Testing
import Foundation
import Synchronization
@testable import FineTune

@Suite("RTFloatEnvironment.ensureFlushToZero")
nonisolated struct RTEnsureFlushToZeroTests {
    @Test("a fresh thread starts with denormals on, ensure enables flush-to-zero and stays idempotent")
    func ensure() {
        let r = Mutex<(before: Bool, once: Bool, twice: Bool)?>(nil)
        runConcurrently([{
            let before = RTFloatEnvironment.isFlushToZeroEnabled
            RTFloatEnvironment.ensureFlushToZero()
            let once = RTFloatEnvironment.isFlushToZeroEnabled
            RTFloatEnvironment.ensureFlushToZero()
            r.withLock { $0 = (before, once, RTFloatEnvironment.isFlushToZeroEnabled) }
        }])
        let v = r.withLock { $0 }
        #expect(v?.before == false)
        #expect(v?.once == true)
        #expect(v?.twice == true)
    }
}

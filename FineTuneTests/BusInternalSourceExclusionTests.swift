// FineTuneTests/BusInternalSourceExclusionTests.swift
// Two cores of different generations must never consume the SPSC ring at the same time.
import Foundation
import Testing
@testable import FineTune

@Suite("Bus internal source: single consumer")
struct BusInternalSourceExclusionTests {
    private func fill(_ source: BusInternalSource, _ n: Int) {
        let flat = (0..<n).flatMap { [Float($0), Float($0)] }
        flat.withUnsafeBufferPointer { _ = source.writeInterleaved($0.baseAddress!, frames: n) }
    }

    #if DEBUG
    @Test("a pull that starts while another consumer is inside the ring outputs silence")
    func overlappingPull() throws {
        let source = try #require(BusInternalSource(capacityFrames: 1024))
        fill(source, 100)
        source.setOwner(1)
        let outer = UnsafeMutablePointer<BusStereoFrame>.allocate(capacity: 16)
        let inner = UnsafeMutablePointer<BusStereoFrame>.allocate(capacity: 16)
        defer { outer.deallocate(); inner.deallocate() }
        var innerResult = -2
        // The handover happens exactly between the owner check and the pop.
        source.testHookInPull = {
            source.testHookInPull = nil
            innerResult = source.pull(token: 1, into: inner, frames: 16)
        }
        let got = source.pull(token: 1, into: outer, frames: 16)
        #expect(innerResult == -1)
        #expect(got == 16)
        #expect((0..<16).allSatisfy { outer[$0].left == Float($0) })
        #expect(source.queuedFrames == 84)
    }
    #endif

    @Test("discardQueued empties the ring")
    func discard() throws {
        let source = try #require(BusInternalSource(capacityFrames: 1024))
        fill(source, 700)
        source.discardQueued()
        #expect(source.queuedFrames == 0)
    }
}

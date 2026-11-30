// FineTuneTests/BusInternalSourceTests.swift
// The internal source (BetterTune's own sounds) as an input of the bus mix, bulk SPSC ring
// operations, and lane gating for lost devices.
import AudioToolbox
import Foundation
import Testing
@testable import FineTune

@Suite("SPSC ring bulk operations")
struct SPSCBulkTests {
    @Test("bulk push and pop keep order across the wrap point")
    func wrap() throws {
        let ring = try #require(SPSCRing<Int32>(capacity: 8))
        defer { ring.destroy() }
        var input = (0..<6).map { Int32($0) }
        #expect(ring.pushBulk(&input, count: 6) == 6)
        var out = [Int32](repeating: -1, count: 4)
        #expect(ring.popBulk(into: &out, maxCount: 4) == 4)
        #expect(out == [0, 1, 2, 3])
        var more = (6..<11).map { Int32($0) }
        #expect(ring.pushBulk(&more, count: 5) == 5)
        var rest = [Int32](repeating: -1, count: 16)
        #expect(ring.popBulk(into: &rest, maxCount: 16) == 7)
        #expect(Array(rest[0..<7]) == [4, 5, 6, 7, 8, 9, 10])
        #expect(ring.popBulk(into: &rest, maxCount: 4) == 0)
    }

    @Test("what does not fit is dropped and counted, queued elements are untouched")
    func overflow() throws {
        let ring = try #require(SPSCRing<Int32>(capacity: 4))
        defer { ring.destroy() }
        var input = (0..<6).map { Int32($0) }
        #expect(ring.pushBulk(&input, count: 6) == 4)
        #expect(ring.droppedCount == 2)
        var out = [Int32](repeating: -1, count: 8)
        #expect(ring.popBulk(into: &out, maxCount: 8) == 4)
        #expect(Array(out[0..<4]) == [0, 1, 2, 3])
        #expect(ring.pushBulk(&input, count: 0) == 0)
    }
}

@Suite("Bus internal source")
@MainActor
struct BusInternalSourceTests {
    private typealias T = BusTest
    private static let maxFrames = 64

    private func core(_ store: BusParamStore, source: BusInternalSource?, apps: [String] = [], lanes: [String] = ["dev"]) -> BusCore {
        BusCore(
            config: BusCore.Config(
                sampleRate: T.rate, maxFrames: Self.maxFrames, slotMap: T.slotMap(apps: apps, rest: false),
                layout: T.layout(lanes), maxDelayMs: 50, internalSource: source),
            store: store)
    }

    private func write(_ source: BusInternalSource, _ frames: [(Float, Float)]) {
        let flat = frames.flatMap { [$0.0, $0.1] }
        flat.withUnsafeBufferPointer { _ = source.writeInterleaved($0.baseAddress!, frames: frames.count) }
    }

    private func ramp(_ range: Range<Int>) -> [(Float, Float)] {
        range.map { (Float($0) * 1e-4, -Float($0) * 1e-4) }
    }

    @Test("frames come out in order and at the exact position, for any callback size", arguments: [7, 64, 100, 331])
    func sampleAccurate(block: Int) throws {
        let source = try #require(BusInternalSource(capacityFrames: 1024))
        let store = BusParamStore()
        let c = core(store, source: source)
        source.setOwner(c.internalToken)
        let total = 700
        write(source, ramp(0..<total))
        let out = T.run(c, tapChannels: [], total: total, block: block) { _, _ in }
        let expectedL = ramp(0..<total).map(\.0), expectedR = ramp(0..<total).map(\.1)
        #expect(T.maxAbsDifference(out.left[0], expectedL) < 1e-6)
        #expect(T.maxAbsDifference(out.right[0], expectedR) < 1e-6)
        #expect(source.queuedFrames == 0)
        #expect(source.totalPulledFrames == UInt64(total))
    }

    @Test("a click written between silent frames lands on its exact output frame")
    func clickPosition() throws {
        let source = try #require(BusInternalSource(capacityFrames: 1024))
        let c = core(BusParamStore(), source: source)
        source.setOwner(c.internalToken)
        var frames = [(Float, Float)](repeating: (0, 0), count: 300)
        frames[173] = (0.5, 0.25)
        write(source, frames)
        let out = T.run(c, tapChannels: [], total: 300, block: 50) { _, _ in }
        #expect(out.left[0].firstIndex { $0 != 0 } == 173)
        #expect(out.left[0][173] == 0.5 && out.right[0][173] == 0.25)
        #expect(out.left[0].filter { $0 != 0 }.count == 1)
    }

    @Test("it is summed with the taps and runs through the master chain")
    func sumsBeforeMaster() throws {
        let source = try #require(BusInternalSource(capacityFrames: 1024))
        let store = BusParamStore()
        let c = core(store, source: source, apps: ["a"])
        source.setOwner(c.internalToken)
        func render() -> [Float] {
            write(source, [(Float, Float)](repeating: (0.2, 0.2), count: 128))
            return T.run(c, tapChannels: [2], total: 128, block: 128) { _, abl in
                T.setTap(abl, tap: 0, left: [Float](repeating: 0.1, count: 128))
            }.left[0]
        }
        #expect(T.maxAbsDifference(render(), [Float](repeating: 0.3, count: 128)) < 1e-6)
        store.updateMaster { $0.volume = 0.5 }
        // The master gain ramps; look at the settled end of the block after a few blocks.
        var last = render()
        for _ in 0..<40 { last = render() }
        #expect(abs(last[127] - 0.15) < 1e-3, "\(last[127])")
        store.updateMaster { $0.isMuted = true }
        for _ in 0..<40 { last = render() }
        #expect(abs(last[127]) < 1e-4, "muting the master silences the internal source too")
    }

    @Test("only the owner reads; a handover continues the stream without a gap or a repeat")
    func ownership() throws {
        let source = try #require(BusInternalSource(capacityFrames: 1024))
        let store = BusParamStore()
        let a = core(store, source: source)
        let b = core(store, source: source)
        #expect(a.internalToken != b.internalToken && a.internalToken != 0)
        write(source, ramp(0..<200))
        // Nobody owns it: nobody plays it.
        let none = T.run(a, tapChannels: [], total: 64, block: 64) { _, _ in }
        #expect(none.left[0].allSatisfy { $0 == 0 })
        #expect(source.queuedFrames == 200)

        source.setOwner(a.internalToken)
        let first = T.run(a, tapChannels: [], total: 100, block: 50) { _, _ in }
        let ignored = T.run(b, tapChannels: [], total: 64, block: 64) { _, _ in }
        #expect(ignored.left[0].allSatisfy { $0 == 0 }, "a non-owner never consumes")
        source.setOwner(b.internalToken)
        let second = T.run(b, tapChannels: [], total: 100, block: 50) { _, _ in }
        let late = T.run(a, tapChannels: [], total: 64, block: 64) { _, _ in }
        #expect(late.left[0].allSatisfy { $0 == 0 })
        #expect(T.maxAbsDifference(first.left[0] + second.left[0], ramp(0..<200).map(\.0)) < 1e-6)
    }

    @Test("an empty ring plays silence and counts an underrun only while the producer is streaming")
    func underrun() throws {
        let source = try #require(BusInternalSource(capacityFrames: 1024))
        let c = core(BusParamStore(), source: source)
        source.setOwner(c.internalToken)
        _ = T.run(c, tapChannels: [], total: 128, block: 64) { _, _ in }
        #expect(source.underruns == 0)
        source.setStreaming(true)
        write(source, ramp(0..<40))
        let out = T.run(c, tapChannels: [], total: 128, block: 64) { _, _ in }
        #expect(T.maxAbsDifference(Array(out.left[0][0..<40]), ramp(0..<40).map(\.0)) < 1e-6)
        #expect(out.left[0][40...].allSatisfy { $0 == 0 })
        #expect(source.underruns == 2, "one partial block and one empty block")
    }

    @Test("a core without a source and an unset source cost nothing and stay silent")
    func absent() {
        let c = core(BusParamStore(), source: nil)
        let out = T.run(c, tapChannels: [], total: 128, block: 64) { _, _ in }
        #expect(out.left[0].allSatisfy { $0 == 0 })
        #expect(BusInternalSource(capacityFrames: 100) == nil, "capacity must be a power of two")
    }

    @Test("a lane gated for a lost device is silent while the others keep playing, and it can reopen")
    func deadLane() {
        let store = BusParamStore()
        let c = T.makeCore(store: store, apps: ["a"], lanes: ["x", "y"])
        func run() -> (left: [[Float]], right: [[Float]]) {
            T.run(c, tapChannels: [2], total: 256, block: 128, outputBuffers: [2, 2]) { _, abl in
                T.setTap(abl, tap: 0, left: [Float](repeating: 0.2, count: 128))
            }
        }
        var out = run()
        #expect(out.left[0].last == 0.2 && out.left[1].last == 0.2)
        c.setLaneDead("y", true)
        #expect(c.isLaneDead("y") && !c.isLaneDead("x") && !c.isLaneDead("nope"))
        out = run()
        #expect(out.left[0].last == 0.2)
        #expect(out.left[1].allSatisfy { $0 == 0 } && out.right[1].allSatisfy { $0 == 0 })
        c.setLaneDead("y", false)
        out = run()
        #expect(out.left[1].last == 0.2)
    }
}

@Suite("Bus internal source in a live bus")
@MainActor
struct BusInternalSourceControllerTests {
    @Test("the target bus plays the source, ownership follows generation switches")
    func followsSwitches() throws {
        let rig = BusRig()
        let key = BusKey(members: ["spk"])
        let source = try #require(rig.controller.internalSource)
        rig.setApp("music", pids: [10]) { $0.amplitude = 0 }
        rig.settle()
        #expect(!source.hasConsumer)
        rig.controller.setInternalTarget(key)
        let first = try #require(rig.controller.core(for: key))
        #expect(source.currentOwner == first.internalToken)

        // The click track is audible on the device, through the bus.
        var peaks: Float = 0
        for _ in 0..<20 {
            let frames = [Float](repeating: 0.3, count: 160)
            frames.withUnsafeBufferPointer { _ = source.writeInterleaved($0.baseAddress!, frames: 80) }
            rig.run(0.01, check: false)
            peaks = max(peaks, rig.hal.liveAggregates[0].lastPeak["spk"]?.peak ?? 0)
        }
        #expect(abs(peaks - 0.3) < 0.02, "\(peaks)")

        // A rebuild moves ownership to the new live core exactly once, never through nobody.
        rig.setApp("music") { $0.configured = true; $0.amplitude = 0.2 }
        var owners: [UInt64] = []
        for _ in 0..<800 {
            rig.run(0.005, check: false)
            let owner = source.currentOwner
            if owners.last != owner { owners.append(owner) }
        }
        let second = try #require(rig.controller.core(for: key))
        #expect(second !== first)
        #expect(owners == [first.internalToken, second.internalToken], "\(owners)")

        rig.controller.setInternalTarget(nil)
        #expect(!source.hasConsumer)
        rig.controller.shutdown()
        rig.settle()
        #expect(!source.hasConsumer)
    }
}

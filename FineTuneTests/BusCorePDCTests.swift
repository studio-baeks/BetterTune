// FineTuneTests/BusCorePDCTests.swift
// BetterTune: plugin delay compensation (design 6.4) and AU chains inside the bus graph.
import AudioToolbox
import Foundation
import Testing
@testable import FineTune

@Suite("PDC math")
struct PDCMathTests {
    @Test("faster lanes are delayed by the difference to the slowest")
    func compensation() {
        #expect(PDCMath.laneCompensation(laneLatencies: [0, 100, 40]) == [100, 0, 60])
        #expect(PDCMath.laneCompensation(laneLatencies: [50, 50]) == [0, 0])
        #expect(PDCMath.laneCompensation(laneLatencies: [7]) == [0])
        #expect(PDCMath.laneCompensation(laneLatencies: []).isEmpty)
    }

    @Test("negative latencies are treated as zero")
    func negative() {
        #expect(PDCMath.laneCompensation(laneLatencies: [-5, 10]) == [10, 0])
    }

    @Test("the sum of chain latency and compensation is equal for every lane")
    func alignment() {
        let latencies = [0, 96, 33, 1024, 96]
        let comp = PDCMath.laneCompensation(laneLatencies: latencies)
        let totals = zip(latencies, comp).map { $0 + $1 }
        #expect(Set(totals) == [1024])
        #expect(comp.allSatisfy { $0 >= 0 })
    }

    @Test("total latency is master + slowest lane chain + that lane's user delay")
    func total() {
        #expect(PDCMath.totalLatency(masterLatency: 50, laneLatencies: [100, 20], laneUserDelays: [10, 500]) == 160)
        #expect(PDCMath.totalLatency(masterLatency: 0, laneLatencies: [], laneUserDelays: []) == 0)
        // Ties: the larger user delay among the slowest lanes counts.
        #expect(PDCMath.totalLatency(masterLatency: 0, laneLatencies: [10, 10], laneUserDelays: [5, 9]) == 19)
    }
}

@Suite("BusCore PDC and AU chains")
@MainActor
struct BusCorePDCTests {
    private typealias T = BusTest

    private func chain(_ slots: [AUChainSlot]) throws -> AUChain {
        let chain = AUChain(sampleRate: T.rate, maxFrames: 4096)
        for slot in slots { try chain.append(slot) }
        return chain
    }

    private func placeholder(latency: Int, bypassed: Bool = false) -> AUChainSlot {
        var state = AUSlotState(component: AUTest.delayID, name: "fake")
        state.latencyFrames = latency
        state.isBypassed = bypassed
        return AUChainSlot(placeholder: state, sampleRate: T.rate, maxFrames: 4096)
    }

    private func firstNonZero(_ x: [Float]) -> Int? { x.firstIndex { abs($0) > 1e-6 } }

    private func impulseOut(_ core: BusCore, lanes: Int) -> (left: [[Float]], right: [[Float]]) {
        // Silent pre-roll: delay changes run through a 20 ms crossfade, which must be over before the impulse.
        _ = T.run(core, tapChannels: [2], total: 2048, block: 128, outputBuffers: Array(repeating: 2, count: lanes)) { _, _ in }
        return T.run(core, tapChannels: [2], total: 2048, block: 128, outputBuffers: Array(repeating: 2, count: lanes)) { start, abl in
            if start == 0 { T.setTap(abl, tap: 0, left: T.impulse(abl.frames, at: 3, amplitude: 0.1)) }
        }
    }

    @Test("a fake latency-reporting chain on one lane delays the faster lane to match")
    func fakeChainAlignment() throws {
        let store = BusParamStore()
        let core = T.makeCore(store: store, apps: ["x"], lanes: ["a", "b"])
        let chainA = try chain([placeholder(latency: 100)])
        core.setLaneChain(chainA, deviceUID: "a")
        let report = core.refreshPDC()
        #expect(report.laneChainFrames == [100, 0])
        #expect(report.laneCompensationFrames == [0, 100])
        #expect(report.totalFrames == 100)

        let out = impulseOut(core, lanes: 2)
        #expect(firstNonZero(out.left[0]) == 103)
        #expect(firstNonZero(out.left[1]) == 103, "lane b is held back by 100 frames")
    }

    @Test("without PDC the lanes would differ; refreshing after removal re-aligns through the delay crossfade")
    func removalRealigns() throws {
        let store = BusParamStore()
        let core = T.makeCore(store: store, apps: ["x"], lanes: ["a", "b"])
        core.setLaneChain(try chain([placeholder(latency: 64)]), deviceUID: "a")
        core.refreshPDC()
        core.setLaneChain(nil, deviceUID: "a")
        let report = core.refreshPDC()
        #expect(report.laneCompensationFrames == [0, 0])
        // Let the 20 ms crossfade of lane b finish, then both lanes agree again.
        _ = impulseOut(core, lanes: 2)
        let out = impulseOut(core, lanes: 2)
        #expect(firstNonZero(out.left[0]) == 3)
        #expect(firstNonZero(out.left[1]) == 3)
    }

    @Test("a user-bypassed unit keeps its latency in the lane budget")
    func bypassedKeepsLatency() throws {
        let store = BusParamStore()
        let core = T.makeCore(store: store, apps: ["x"], lanes: ["a", "b"])
        core.setLaneChain(try chain([placeholder(latency: 80, bypassed: true)]), deviceUID: "a")
        let report = core.refreshPDC()
        #expect(report.laneChainFrames == [80, 0])
        #expect(report.laneCompensationFrames == [0, 80])
        let out = impulseOut(core, lanes: 2)
        #expect(firstNonZero(out.left[0]) == 83)
        #expect(firstNonZero(out.left[1]) == 83)
    }

    @Test("the master chain latency is common to every lane and adds no compensation")
    func masterLatencyCommon() throws {
        let store = BusParamStore()
        let core = T.makeCore(store: store, apps: ["x"], lanes: ["a", "b"])
        core.setMasterChain(try chain([placeholder(latency: 50)]))
        let report = core.refreshPDC()
        #expect(report.masterFrames == 50)
        #expect(report.laneCompensationFrames == [0, 0])
        #expect(report.totalFrames == 50)
        let out = impulseOut(core, lanes: 2)
        #expect(firstNonZero(out.left[0]) == 53)
        #expect(firstNonZero(out.left[1]) == 53)
    }

    @Test("app chain latency delays that app only; there is no cross-app alignment")
    func noCrossAppPDC() throws {
        let store = BusParamStore()
        let core = T.makeCore(store: store, apps: ["slow", "fast"])
        core.setAppChain(try chain([placeholder(latency: 200)]), for: BusAppIdentity("slow"))
        core.refreshPDC()
        let out = T.run(core, tapChannels: [2, 2], total: 2048, block: 128) { start, abl in
            if start == 0 {
                T.setTap(abl, tap: 0, left: T.impulse(abl.frames, at: 0, amplitude: 0.1))
                T.setTap(abl, tap: 1, left: T.impulse(abl.frames, at: 0, amplitude: 0.2))
            }
        }
        let hits = out.left[0].enumerated().filter { abs($0.element) > 1e-6 }
        #expect(hits.map(\.offset) == [0, 200])
        #expect(abs(hits[0].element - 0.2) < 1e-6 && abs(hits[1].element - 0.1) < 1e-6)
    }

    @Test("user delay and PDC add up on the faster lane")
    func userDelayPlusPDC() throws {
        let store = BusParamStore()
        store.updateLane("b") { $0.settings.delayMs = 5 }          // 240 frames
        let core = T.makeCore(store: store, apps: ["x"], lanes: ["a", "b"])
        core.setLaneChain(try chain([placeholder(latency: 100)]), deviceUID: "a")
        let report = core.refreshPDC()
        #expect(report.laneCompensationFrames == [0, 100])
        #expect(report.totalFrames == 100, "slowest lane chain 100 + its user delay 0")
        let out = impulseOut(core, lanes: 2)
        #expect(firstNonZero(out.left[0]) == 103)
        #expect(firstNonZero(out.left[1]) == 3 + 240 + 100)
    }

    @Test("Apple's AUPeakLimiter on one lane: both lanes line up on its lookahead")
    func peakLimiterAlignment() async throws {
        let host = try await AUTest.host(AUTest.limiterID)
        let slot = try AUTest.slot(host)
        let store = BusParamStore()
        let core = T.makeCore(store: store, apps: ["x"], lanes: ["a", "b"])
        let chainA = try chain([slot])
        core.setLaneChain(chainA, deviceUID: "a")
        let report = core.refreshPDC()
        #expect(report.laneChainFrames[0] == 96)
        #expect(report.laneCompensationFrames == [0, 96])
        let out = impulseOut(core, lanes: 2)
        #expect(firstNonZero(out.left[0]) == 99)
        #expect(firstNonZero(out.left[1]) == 99)
    }

    @Test("Apple's AUDelay in a lane chain renders its echo and reports no latency")
    func appleDelayInLane() async throws {
        let host = try await AUTest.host(AUTest.delayID)
        AUTest.setParameter(host, address: 0, 100)       // wet/dry: fully wet
        AUTest.setParameter(host, address: 1, 0.010)     // 10 ms
        AUTest.setParameter(host, address: 2, 0)         // no feedback
        let store = BusParamStore()
        let core = T.makeCore(store: store, apps: ["x"], lanes: ["a", "b"])
        core.setLaneChain(try chain([try AUTest.slot(host)]), deviceUID: "a")
        let report = core.refreshPDC()
        #expect(report.laneCompensationFrames == [0, 0])

        let out = T.run(core, tapChannels: [2], total: 4096, block: 128, outputBuffers: [2, 2]) { start, abl in
            if start == 0 { T.setTap(abl, tap: 0, left: T.impulse(abl.frames, at: 0, amplitude: 0.2)) }
        }
        // Lane b is dry, lane a carries the echo 10 ms (480 frames) later.
        #expect(firstNonZero(out.left[1]) == 0)
        let echo = AUTest.peakIndex(out.left[0])
        #expect(abs(echo - 480) <= 2, "echo at \(echo)")
    }

    @Test("an app strip with an AU chain is not skipped until the tail has passed")
    func chainTailDelaysSkip() throws {
        let store = BusParamStore()
        let core = T.makeCore(store: store, apps: ["a"])
        let slot = AUTest.slot(block: AUTest.gainBlock(1), latency: 0, tail: 24_000)
        core.setAppChain(try chain([slot]), for: BusAppIdentity("a"))
        core.refreshPDC()
        _ = T.run(core, tapChannels: [2], total: 20_480, block: 256) { start, abl in
            if start == 0 { T.setTap(abl, tap: 0, left: T.impulse(abl.frames, at: 0)) }
        }
        let strip = core.strip(for: BusAppIdentity("a"))!
        #expect(strip.blocksSkipped == 0, "the 0.5 s tail keeps the strip rendering")
        _ = T.run(core, tapChannels: [2], total: 20_480, block: 256) { _, _ in }
        #expect(strip.blocksSkipped > 0)
    }
}

// FineTuneTests/AUOffloadTests.swift
// S11: AU offload pipeline, dry substitution, hang and fault handling, crash-loop quarantine,
// one re-instantiation, warm spares. Fake and Apple plugins only; the worker is driven by hand
// (`runPending`) where timing matters, so nothing depends on the wall clock.
import AudioToolbox
import Foundation
import Synchronization
import Testing
@testable import FineTune

private let block = 256

/// A chain with one offloaded fake plugin and a hand-driven worker.
@MainActor
private final class OffloadRig {
    let chain = AUChain(sampleRate: AUTest.rate, maxFrames: AUTest.maxFrames)
    let slot: AUChainSlot
    var pipeline: AUOffloadPipeline { slot.offloadPipeline! }

    init(_ renderBlock: @escaping AURenderBlock, latency: Int = 0, startsWorker: Bool = false) throws {
        var state = AUSlotState(component: AUTest.delayID, name: "fake")
        state.latencyFrames = latency
        slot = AUChainSlot(renderBlock: renderBlock, state: state, latencyFrames: latency, tailFrames: 0,
                           sampleRate: AUTest.rate, maxFrames: AUTest.maxFrames, startSettled: true,
                           offloadFrames: block, startsWorker: startsWorker)
        try chain.append(slot)
    }

    /// Renders `blocks` blocks of a sine; `worker(i)` says whether the worker ran after block i.
    func run(blocks: Int, frequency: Double = 440, amplitude: Float = 0.5, worker: (Int) -> Bool = { _ in true }) -> [Float] {
        var out: [Float] = []
        for i in 0..<blocks {
            var interleaved = [Float](repeating: 0, count: block * 2)
            for n in 0..<block {
                let v = amplitude * Float(sin(2 * Double.pi * frequency * Double(i * block + n) / AUTest.rate))
                interleaved[2 * n] = v; interleaved[2 * n + 1] = v
            }
            interleaved.withUnsafeMutableBufferPointer { chain.render(interleaved: $0.baseAddress!, frames: block) }
            out += (0..<block).map { interleaved[2 * $0] }
            if worker(i) { pipeline.runPending() }
        }
        return out
    }
}

@Suite("AU offload pipeline")
@MainActor
struct AUOffloadPipelineTests {
    @Test("an offloaded plugin renders on the worker and its result arrives one block late")
    func oneBlockLatency() throws {
        let rig = try OffloadRig(AUTest.gainBlock(0.5))
        #expect(rig.slot.isOffloaded)
        #expect(rig.chain.latencyFrames == block, "the pipeline adds exactly one IO block")
        let out = rig.run(blocks: 12)
        // Block 0 is the priming block (dry, delayed); from then on the output is 0.5 x the input
        // delayed by one block.
        for i in (3 * block)..<(10 * block) {
            let input = 0.5 * Float(sin(2 * Double.pi * 440 * Double(i - block) / AUTest.rate))
            #expect(abs(out[i] - 0.5 * input) < 1e-5, "sample \(i)")
        }
        #expect(rig.slot.health.offloadMisses == 0)
        #expect(!rig.slot.isFaulted)
    }

    @Test("sequence numbers: a result whose slot was reused is gone, the newest is there")
    func sequenceDiscard() throws {
        let rig = try OffloadRig(AUTest.gainBlock(1))
        let p = rig.pipeline
        let plane = [Float](repeating: 0.25, count: block)
        var outL = [Float](repeating: 0, count: block), outR = outL
        plane.withUnsafeBufferPointer { src in
            for seq in 1...6 { #expect(p.submit(left: src.baseAddress!, right: src.baseAddress!, frames: block, seq: UInt64(seq))) }
        }
        p.runPending()
        #expect(p.fetch(seq: 1, frames: block, left: &outL, right: &outR) == .miss, "slot 1 now belongs to 5")
        #expect(p.fetch(seq: 6, frames: block, left: &outL, right: &outR) == .result)
        #expect(p.fetch(seq: 6, frames: block + 1, left: &outL, right: &outR) == .miss, "wrong size is a miss")
    }

    @Test("a worker that never answers: dry audio, no step, the slot is bypassed after three misses")
    func hangSubstitutesDry() throws {
        let rig = try OffloadRig(AUTest.gainBlock(0.25))
        // Worker runs for 20 blocks, then hangs for good.
        let out = rig.run(blocks: 40) { $0 < 20 }
        #expect(rig.slot.isFaulted)
        #expect(rig.slot.faultCause == .timedOut)
        #expect(rig.slot.health.offloadMisses >= 3)
        // The signal never jumps: the largest sample-to-sample step stays at the sine's own slope.
        let sineStep = Float(2 * Double.pi * 440 / AUTest.rate) * 0.5 * 1.05
        #expect(AUTest.maxStep(out[(2 * block)...]) < sineStep * 1.5, "no step at the wet to dry change: \(AUTest.maxStep(out[(2 * block)...])) vs \(sineStep)")
        // At the end the output is the dry input, delayed by the pipeline block.
        let tail = (35 * block)..<(39 * block)
        for i in tail {
            let dry = 0.5 * Float(sin(2 * Double.pi * 440 * Double(i - block) / AUTest.rate))
            #expect(abs(out[i] - dry) < 1e-4)
        }
    }

    @Test("a single late block is bridged without a step and the plugin keeps running")
    func singleMissRecovers() throws {
        let rig = try OffloadRig(AUTest.gainBlock(0.25))
        let out = rig.run(blocks: 30) { $0 != 10 }   // the worker skips one wake-up
        #expect(!rig.slot.isFaulted)
        #expect(rig.slot.health.offloadMisses == 1)
        let sineStep = Float(2 * Double.pi * 440 / AUTest.rate) * 0.5
        #expect(AUTest.maxStep(out[(3 * block)...]) < sineStep * 1.6, "bridged: \(AUTest.maxStep(out[(3 * block)...]))")
    }

    @Test("a plugin error or NaN on the worker is a miss, never played")
    func workerFaults() throws {
        let nan = try OffloadRig(AUTest.fakeBlock { frames, left, _ in
            var i = 0
            while i < frames { left[i] = .nan; i += 1 }
            return noErr
        })
        let out = nan.run(blocks: 12)
        #expect(!out.contains { !$0.isFinite })
        #expect(nan.slot.isFaulted)
        let failing = try OffloadRig(AUTest.fakeBlock { _, _, _ in kAudio_ParamError })
        _ = failing.run(blocks: 12)
        #expect(failing.slot.isFaulted)
    }

    @Test("the IO proc never waits for a plugin stuck inside its render call")
    func stuckWorkerDoesNotDelayIOProc() async throws {
        let entered = AUTest.Flag()
        let rig = try OffloadRig(AUTest.fakeBlock { _, _, _ in
            entered.set()
            Thread.sleep(forTimeInterval: 1.0)
            return noErr
        }, startsWorker: true)
        var worst: UInt64 = 0
        let clock = ContinuousClock()
        _ = rig.run(blocks: 60) { _ in false }
        var interleaved = [Float](repeating: 0.1, count: block * 2)
        for _ in 0..<50 {
            let start = clock.now
            interleaved.withUnsafeMutableBufferPointer { rig.chain.render(interleaved: $0.baseAddress!, frames: block) }
            let spent = start.duration(to: clock.now)
            worst = max(worst, UInt64(spent.components.attoseconds / 1_000_000_000_000))   // microseconds
        }
        #expect(entered.isSet, "the worker really is inside the plugin")
        #expect(worst < 5_000, "the slowest block took \(worst) us")
        #expect(rig.slot.isFaulted, "a plugin that never answers is bypassed")
    }

    @Test("a stuck worker leaks its context instead of freeing it under the plugin")
    func stuckWorkerLeaks() throws {
        let release = AUTest.Flag()
        var rig: OffloadRig? = try OffloadRig(AUTest.fakeBlock { _, _, _ in
            while !release.isSet { usleep(1000) }
            return noErr
        }, startsWorker: true)
        _ = rig!.run(blocks: 4) { _ in false }
        Thread.sleep(forTimeInterval: 0.05)
        #expect(rig!.pipeline.isBusy)
        rig = nil               // deinit: the worker does not leave in time, nothing is freed
        release.set()
        Thread.sleep(forTimeInterval: 0.1)
    }

    @Test("a stuck worker keeps the plugin's host alive so its render resources stay allocated")
    func stuckWorkerLeaksHost() async throws {
        let release = AUTest.Flag()
        weak var weakHost: AUHost?
        do {
            let host = try await AUTest.host(AUTest.delayID)
            weakHost = host
            let chain = AUChain(sampleRate: AUTest.rate, maxFrames: AUTest.maxFrames)
            let slot = AUChainSlot(renderBlock: AUTest.fakeBlock { _, _, _ in
                while !release.isSet { usleep(1000) }
                return noErr
            }, state: AUSlotState(component: AUTest.delayID, name: "fake"), sampleRate: AUTest.rate,
                                   maxFrames: AUTest.maxFrames, startSettled: true, offloadFrames: block,
                                   startsWorker: true, host: host)
            try chain.append(slot)
            var interleaved = [Float](repeating: 0.1, count: block * 2)
            for _ in 0..<4 {
                interleaved.withUnsafeMutableBufferPointer { chain.render(interleaved: $0.baseAddress!, frames: block) }
            }
            for _ in 0..<200 where !(slot.offloadPipeline?.isBusy ?? false) { usleep(1000) }
            #expect(slot.offloadPipeline?.isBusy == true)
        }
        // The slot is gone with the worker still parked in the plugin.
        #expect(weakHost != nil, "the host is leaked, not deallocated under the worker")
        release.set()
        try? await Task.sleep(for: .milliseconds(100))
    }

    @Test("an offloaded slot keeps the plugin's own latency on top of the block")
    func latencyBudget() throws {
        let rig = try OffloadRig(AUTest.gainBlock(1), latency: 100)
        #expect(rig.chain.latencyFrames == 100 + block)
        #expect(rig.slot.latencyFrames == 100 + block)
    }
}

// MARK: - Runtime: faults, crash loop, re-instantiation, spares

@MainActor
private final class FaultBuilder: AUSlotBuilding, @unchecked Sendable {
    let built = AUTest.CallCounter()
    let sparesSeen = AUTest.CallCounter()
    let inner = AUHostSlotBuilder(quarantine: nil)
    let faulty: Bool
    nonisolated init(faulty: Bool) { self.faulty = faulty }

    nonisolated func build(state: AUSlotState, sampleRate: Double, maxFrames: Int, cycleFrames: Int, settled: Bool,
                           spare: AUHost?) async -> AUSlotBuildResult {
        built.count.wrappingAdd(1, ordering: .relaxed)
        if spare != nil { sparesSeen.count.wrappingAdd(1, ordering: .relaxed) }
        guard faulty else {
            return await inner.build(state: state, sampleRate: sampleRate, maxFrames: maxFrames, cycleFrames: cycleFrames,
                                     settled: settled, spare: spare)
        }
        let blockFn = AUTest.fakeBlock { _, _, _ in kAudio_ParamError }
        return AUSlotBuildResult(slot: AUChainSlot(renderBlock: blockFn, state: state, sampleRate: sampleRate,
                                                   maxFrames: maxFrames, startSettled: true), failure: nil)
    }

    nonisolated func makeSpare(for state: AUSlotState) async -> AUHost? { await inner.makeSpare(for: state) }
}

@MainActor
private final class RuntimeRig {
    let store = BusParamStore()
    let clock = SimClock()
    let runtime: BusEffectsRuntime
    let builder: FaultBuilder
    var statuses: [(UUID, AUSlotStatus?)] = []
    var quarantined: [(AUComponentID, String)] = []

    init(faulty: Bool, quarantine: AUQuarantine? = nil) {
        builder = FaultBuilder(faulty: faulty)
        let clock = self.clock
        runtime = BusEffectsRuntime(store: store, scheduler: SimScheduler(clock: clock), builder: builder, now: { clock.now })
        runtime.quarantine = quarantine
        runtime.onStatus = { [unowned self] id, status in self.statuses.append((id, status)) }
        runtime.onQuarantined = { [unowned self] id, reason in self.quarantined.append((id, reason)) }
    }

    func makeCore(apps: [String] = ["x"]) async -> BusCore {
        let core = BusTest.makeCore(store: store, apps: apps)
        store.attach(core)
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            runtime.prepare(core: core, key: BusKey(members: ["a"]), workgroup: nil) { c.resume() }
        }
        return core
    }

    func pump(_ core: BusCore, blocks: Int = 12, taps: Int = 1) {
        _ = BusTest.run(core, tapChannels: Array(repeating: 2, count: taps), total: blocks * 256, block: 256) { start, abl in
            for tap in 0..<taps {
                BusTest.setTap(abl, tap: tap, left: BusTest.sine(abl.frames, frequency: 440, amplitude: 0.3, from: start))
            }
        }
    }

    func wait(_ condition: () -> Bool) async {
        for _ in 0..<600 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }
}

@Suite("AU fault handling and spares")
@MainActor
struct AUFaultHandlingTests {
    private func slot(_ id: AUComponentID = AUTest.lowpassID) -> AUSlotState { AUSlotState(component: id, name: "fx") }

    @Test("a faulting slot gets a badge reason, is re-instantiated once after 3 s, then stays failed")
    func badgeAndOneRetry() async throws {
        let rig = RuntimeRig(faulty: true)
        let state = slot()
        rig.store.updateMaster { $0.auChain = AUChainState(slots: [state]) }
        let core = await rig.makeCore()
        rig.pump(core)
        let first = try #require(core.master.auChain?.slots.first)
        #expect(first.isFaulted)
        rig.clock.run(for: 0.6)
        #expect(rig.statuses.last?.1?.failure == AUFaultCause.renderError.reason)

        rig.clock.run(for: BusEffectsRuntime.reinstantiateDelay + 0.6)
        await rig.wait { core.master.auChain?.slots.first !== first && core.master.auChain?.count == 1 }
        let second = try #require(core.master.auChain?.slots.first)
        #expect(second !== first, "a fresh instance replaced the faulted one")
        #expect(rig.builder.built.value == 2)
        rig.pump(core)
        rig.clock.run(for: 10)
        #expect(second.isFaulted)
        #expect(core.master.auChain?.slots.first === second, "only one automatic retry")
        #expect(rig.builder.built.value == 2)
        #expect(rig.statuses.last?.1?.failure != nil)
    }

    @Test("three faults in ten minutes quarantine the plugin")
    func crashLoop() async throws {
        let dir = AUTest.tempDirectory()
        let quarantine = AUQuarantine(directory: dir)
        let rig = RuntimeRig(faulty: true, quarantine: quarantine)
        let thirdParty = AUComponentID(type: "aufx", subType: "tstx", manufacturer: "Test")
        let state = slot(thirdParty)
        rig.store.updateMaster { $0.auChain = AUChainState(slots: [state]) }
        let core = await rig.makeCore()
        for round in 0..<3 {
            let previous = core.master.auChain?.slots.first
            rig.pump(core)
            rig.clock.run(for: 1)            // the health pass sees the fault
            if round < 2 {
                rig.runtime.retry(slotID: state.id)
                await rig.wait { core.master.auChain?.slots.first !== previous && core.master.auChain?.count == 1 }
            }
        }
        rig.pump(core)
        rig.clock.run(for: 1)
        #expect(quarantine.isQuarantined(thirdParty))
        #expect(rig.quarantined.first?.0 == thirdParty)
        #expect(rig.quarantined.first?.1.contains("3 times") == true)
    }

    @Test("one crash latched on three live instances of a plugin counts once")
    func oneCrashManyInstances() async throws {
        let quarantine = AUQuarantine(directory: AUTest.tempDirectory())
        let rig = RuntimeRig(faulty: true, quarantine: quarantine)
        let thirdParty = AUComponentID(type: "aufx", subType: "tstx", manufacturer: "Test")
        rig.store.updateMaster { $0.auChain = AUChainState(slots: [slot(thirdParty)]) }
        rig.store.updateApp(BusAppIdentity("x")) { $0.auChain = AUChainState(slots: [slot(thirdParty)]) }
        rig.store.updateApp(BusAppIdentity("y")) { $0.auChain = AUChainState(slots: [slot(thirdParty)]) }
        let core = await rig.makeCore(apps: ["x", "y"])
        rig.pump(core, taps: 2)
        #expect(core.master.auChain?.slots.first?.isFaulted == true)
        rig.clock.run(for: 1)            // one health pass sees all three latched instances
        #expect(!quarantine.isQuarantined(thirdParty))
        #expect(rig.quarantined.isEmpty)
    }

    @Test("faults older than the window do not count")
    func faultsExpire() async throws {
        let quarantine = AUQuarantine(directory: AUTest.tempDirectory())
        let rig = RuntimeRig(faulty: true, quarantine: quarantine)
        let state = slot()
        rig.store.updateMaster { $0.auChain = AUChainState(slots: [state]) }
        let core = await rig.makeCore()
        for _ in 0..<4 {
            rig.pump(core)
            rig.clock.run(for: BusEffectsRuntime.crashLoopWindow / 2 + 1)
            rig.runtime.retry(slotID: state.id)
            await rig.wait { core.master.auChain?.count == 1 }
        }
        #expect(!quarantine.isQuarantined(AUTest.lowpassID))
    }

    @Test("a warm spare is kept for in-process Apple units and used by the next rebuild")
    func warmSpare() async throws {
        let rig = RuntimeRig(faulty: false)
        let state = slot()
        rig.store.updateMaster { $0.auChain = AUChainState(slots: [state]) }
        _ = await rig.makeCore()
        await rig.wait { rig.runtime.spareCount == 1 }
        #expect(rig.runtime.spareCount == 1)
        #expect(rig.builder.sparesSeen.value == 0)
        let second = await rig.makeCore()
        #expect(rig.builder.sparesSeen.value == 1, "the rebuild took the spare")
        #expect(second.master.auChain?.count == 1)
        await rig.wait { rig.runtime.spareCount == 1 }
        #expect(rig.runtime.spareCount == 1, "and a new one is warming up")
    }

    @Test("a removed slot drops its spare")
    func spareDropped() async throws {
        let rig = RuntimeRig(faulty: false)
        let state = slot()
        rig.store.updateMaster { $0.auChain = AUChainState(slots: [state]) }
        _ = await rig.makeCore()
        await rig.wait { rig.runtime.spareCount == 1 }
        rig.store.updateMaster { $0.auChain = AUChainState() }
        rig.runtime.reconcileAll()
        #expect(rig.runtime.spareCount == 0)
    }

    @Test("spares are capped")
    func spareCap() async throws {
        let rig = RuntimeRig(faulty: false)
        let slots = (0..<8).map { _ in slot() }
        rig.store.updateMaster { $0.auChain = AUChainState(slots: slots) }
        rig.store.updateLane("a") { $0.auChain = AUChainState(slots: (0..<4).map { _ in slot(AUTest.delayID) }) }
        _ = await rig.makeCore()
        for _ in 0..<200 { try? await Task.sleep(for: .milliseconds(5)); if rig.runtime.spareCount >= BusEffectsRuntime.maxSpares { break } }
        try? await Task.sleep(for: .milliseconds(100))
        #expect(rig.runtime.spareCount <= BusEffectsRuntime.maxSpares)
    }
}

// MARK: - Controller: badge, latency, notice

@Suite("Effects controller render status")
@MainActor
struct EffectsStatusTests {
    private func rig() -> (EffectsController, SettingsManager) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BetterTuneStatus-\(UUID().uuidString)")
        let settings = SettingsManager(directory: dir)
        return (EffectsController(settings: settings), settings)
    }

    @Test("a failure reason becomes the slot's badge and clears again")
    func failureBadge() {
        let (controller, settings) = rig()
        let slot = AUSlotState(component: AUTest.delayID, name: "Delay")
        settings.setEffectChain([slot], for: .master)
        controller.applySlotStatus(slotID: slot.id, status: AUSlotStatus(failure: "too slow", latencyFrames: 0))
        #expect(controller.slotFailures[slot.id] == "too slow")
        controller.applySlotStatus(slotID: slot.id, status: AUSlotStatus(failure: nil, latencyFrames: 0))
        #expect(controller.slotFailures[slot.id] == nil)
    }

    @Test("the live instance's latency is saved without a plugin window")
    func liveLatency() {
        let (controller, settings) = rig()
        let slot = AUSlotState(component: AUTest.limiterID, name: "Limiter")
        settings.setEffectChain([slot], for: .device("spk"))
        controller.applySlotStatus(slotID: slot.id, status: AUSlotStatus(failure: nil, latencyFrames: 96))
        #expect(settings.effectChain(for: .device("spk")).first?.latencyFrames == 96)
        #expect(controller.chainLatencyFrames(for: .device("spk")) == 96)
    }

    @Test("a quarantine notice names the plugin and can be dismissed")
    func notice() {
        let (controller, settings) = rig()
        settings.setEffectChain([AUSlotState(component: AUTest.delayID, name: "Delay")], for: .master)
        controller.noteQuarantined([AUTest.delayID])
        #expect(controller.quarantineNotice?.contains("Delay") == true)
        controller.noteQuarantined([AUTest.delayID], reason: "it failed 3 times in 10 minutes")
        #expect(controller.quarantineNotice?.contains("3 times") == true)
        controller.dismissQuarantineNotice()
        #expect(controller.quarantineNotice == nil)
    }
}

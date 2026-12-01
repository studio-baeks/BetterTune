// FineTuneTests/AUWorkgroupTests.swift
// AU offload workers join the bus aggregate's IO workgroup (design 9.6): the controller reads
// it from the HAL for each generation, the runtime hands it to the slots built for that core,
// and the worker joins on its own thread and leaves when it stops. Fake workgroups only.
import AudioToolbox
import Foundation
import Testing
@testable import FineTune

private let block = 256

/// Builds an offloaded fake plugin whose worker joins the workgroup it is given.
private final class WorkgroupBuilder: AUSlotBuilding, @unchecked Sendable {
    nonisolated init() {}

    nonisolated func build(state: AUSlotState, sampleRate: Double, maxFrames: Int, cycleFrames: Int, settled: Bool,
                           spare: AUHost?) async -> AUSlotBuildResult {
        await build(state: state, sampleRate: sampleRate, maxFrames: maxFrames, cycleFrames: cycleFrames,
                    settled: settled, spare: spare, workgroup: nil)
    }

    nonisolated func build(state: AUSlotState, sampleRate: Double, maxFrames: Int, cycleFrames: Int, settled: Bool,
                           spare: AUHost?, workgroup: IOWorkgroup?) async -> AUSlotBuildResult {
        let render = AUTest.fakeBlock { _, _, _ in noErr }
        let slot = AUChainSlot(renderBlock: render, state: state, sampleRate: sampleRate, maxFrames: maxFrames,
                               startSettled: true, offloadFrames: cycleFrames, startsWorker: true, workgroup: workgroup)
        return AUSlotBuildResult(slot: slot, failure: nil)
    }
}

@MainActor
private final class WorkgroupSpy: BusCoreChainProviding {
    private(set) var prepared: [IOWorkgroup?] = []
    private(set) var chainsEnabled: [Bool] = []
    func prepare(core: BusCore, key: BusKey, workgroup: IOWorkgroup?, chainsEnabled: Bool,
                 completion: @escaping @MainActor () -> Void) {
        prepared.append(workgroup)
        self.chainsEnabled.append(chainsEnabled)
        completion()
    }
    func coreDidRelabel(_ core: BusCore) {}
    func release(core: BusCore) {}
}

@Suite("AU offload worker and the IO workgroup")
@MainActor
struct AUWorkgroupTests {
    @Test("the worker joins the workgroup on its own thread and leaves when it stops")
    func joinAndLeave() throws {
        let fake = FakeWorkgroup("bus")
        let slot = AUChainSlot(renderBlock: AUTest.fakeBlock { _, _, _ in noErr }, state: AUSlotState(component: AUTest.delayID, name: "fx"),
                               sampleRate: AUTest.rate, maxFrames: AUTest.maxFrames, startSettled: true,
                               offloadFrames: block, startsWorker: true, workgroup: fake.group)
        #expect(fake.waitForJoin(), "the worker thread joined")
        #expect(fake.joins == 1)
        #expect(fake.leaves == 0)
        let pipeline = try #require(slot.offloadPipeline)
        #expect(pipeline.stop(timeout: 5))
        #expect(fake.waitForLeave())
        #expect(fake.leaves == 1)
    }

    @Test("a rebuild's new core gets slots whose workers join the new workgroup")
    func rejoinAfterRebuild() async throws {
        let store = BusParamStore()
        let clock = SimClock()
        let runtime = BusEffectsRuntime(store: store, scheduler: SimScheduler(clock: clock), builder: WorkgroupBuilder(),
                                        now: { clock.now })
        let state = AUSlotState(component: AUTest.delayID, name: "fx")
        store.updateMaster { $0.auChain = AUChainState(slots: [state]) }

        let first = FakeWorkgroup("first"), second = FakeWorkgroup("second")
        var cores: [BusCore] = []
        for fake in [first, second] {
            let core = BusTest.makeCore(store: store, apps: ["x"])
            store.attach(core)
            cores.append(core)
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                runtime.prepare(core: core, key: BusKey(members: ["a"]), workgroup: fake.group) { c.resume() }
            }
            #expect(fake.waitForJoin(), "\(fake.label) was joined")
        }
        #expect(first.joins == 1)
        #expect(second.joins == 1)

        // Stopping the old generation's worker leaves its workgroup and not the new one.
        let old = try #require(cores[0].master.auChain?.slots.first?.offloadPipeline)
        #expect(old.stop(timeout: 5))
        #expect(first.waitForLeave())
        #expect(first.leaves == 1)
        #expect(second.leaves == 0)
    }
}

@Suite("BusController reads the IO workgroup per generation")
@MainActor
struct BusControllerWorkgroupTests {
    @Test("each rebuild hands the chains the workgroup of its own aggregate")
    func perGenerationWorkgroup() {
        let rig = BusRig(devices: ["spk", "hp"])
        let spy = WorkgroupSpy()
        rig.controller.chains = spy
        rig.setApp("a")
        rig.settle()
        #expect(!spy.prepared.isEmpty)
        let firstCount = spy.prepared.count
        let issued = rig.hal.issuedWorkgroups
        #expect(issued.count == firstCount, "one workgroup read per generation")
        for (workgroup, fake) in zip(spy.prepared, issued) {
            #expect(workgroup === fake.group)
        }

        // A different default output builds a new aggregate and with it a new workgroup.
        rig.setDefault("hp")
        rig.settle()
        #expect(spy.prepared.count > firstCount)
        #expect(spy.prepared.last! === rig.hal.issuedWorkgroups.last!.group)
        #expect(spy.prepared.last! !== spy.prepared.first!)
    }
}

@Suite("Ladder level L3 and the AU chains")
@MainActor
struct BusLadderAUTests {
    @Test("at L3 the generation is built without chains, lower levels build them")
    func withoutAUBuildsNoChains() {
        let rig = BusRig()
        let spy = WorkgroupSpy()
        rig.controller.chains = spy
        rig.hal.failAlways("start")
        rig.setApp("music", pids: [10])
        rig.run(40)
        #expect(spy.chainsEnabled.count >= 4, "\(spy.chainsEnabled)")
        let firstOff = spy.chainsEnabled.firstIndex(of: false)
        #expect(firstOff != nil, "L3 passes chainsEnabled = false")
        if let firstOff {
            #expect(spy.chainsEnabled[..<firstOff].allSatisfy { $0 })
            #expect(firstOff >= 3, "L0 to L2 attempts still build the chains: \(spy.chainsEnabled)")
        }
    }
}

// FineTuneTests/BusEffectsRuntimeTests.swift
// S10/S11: Audio Unit chains in the mix-bus render path (master, device lane, app strip),
// built by `BusEffectsRuntime` from the descriptors in `BusParamStore`. Apple units only, no
// real tap, aggregate or sound.
import AudioToolbox
import Foundation
import Testing
@testable import FineTune

@MainActor
private final class Rig {
    typealias T = BusTest
    let store = BusParamStore()
    let clock = SimClock()
    let runtime: BusEffectsRuntime
    private(set) var cores: [BusCore] = []

    init(builder: (any AUSlotBuilding)? = nil) {
        runtime = BusEffectsRuntime(store: store, scheduler: SimScheduler(clock: clock),
                                    builder: builder ?? AUHostSlotBuilder(quarantine: nil))
    }

    func slot(_ id: AUComponentID, name: String = "fx", bypassed: Bool = false, fullState: Data? = nil) -> AUSlotState {
        var s = AUSlotState(component: id, name: name)
        s.isBypassed = bypassed
        s.fullState = fullState
        return s
    }

    /// A core attached to the store, prepared by the runtime (plugins loaded before it renders).
    func makeCore(apps: [String] = ["x"], lanes: [String] = ["a"]) async -> BusCore {
        let core = T.makeCore(store: store, apps: apps, lanes: lanes)
        store.attach(core)
        cores.append(core)
        await prepare(core)
        return core
    }

    func prepare(_ core: BusCore) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            runtime.prepare(core: core, key: BusKey(members: ["a"]), workgroup: nil) { continuation.resume() }
        }
    }

    /// Lets queued plugin loads finish.
    func settle() async {
        for _ in 0..<400 {
            await Task.yield()
            if runtime.pendingBuildCount == 0 { try? await Task.sleep(for: .milliseconds(2)); if runtime.pendingBuildCount == 0 { return } }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    func render(_ core: BusCore, frames: Int = 9600, lanes: Int = 1,
                _ signal: (Int) -> [Float]) -> (left: [[Float]], right: [[Float]]) {
        T.run(core, tapChannels: [2], total: frames, block: 256, outputBuffers: Array(repeating: 2, count: lanes)) { start, abl in
            T.setTap(abl, tap: 0, left: signal(start).prefix(abl.frames).map { $0 })
        }
    }

    func sine(_ frequency: Double, amplitude: Float = 0.3) -> (Int) -> [Float] {
        { start in T.sine(256, frequency: frequency, amplitude: amplitude, from: start) }
    }
}

private func rms(_ x: [Float], from: Int = 4800) -> Double { BusTest.rms(x[from...]) }
private func firstNonZero(_ x: [Float]) -> Int? { x.firstIndex { abs($0) > 1e-6 } }

@Suite("Bus effects runtime")
@MainActor
struct BusEffectsRuntimeTests {
    typealias T = BusTest

    // MARK: Rendering at the three places

    @Test("a master AU chain processes the mix; without it the mix is untouched")
    func masterChainProcesses() async throws {
        let rig = Rig()
        let dry = await rig.makeCore()
        let dryOut = rig.render(dry, rig.sine(15_000))
        rig.store.updateMaster { $0.auChain = AUChainState(slots: [rig.slot(AUTest.lowpassID)]) }
        let wet = await rig.makeCore()
        #expect(wet.master.auChain?.count == 1)
        let wetOut = rig.render(wet, rig.sine(15_000))
        let low = rig.render(wet, rig.sine(200))
        #expect(rms(wetOut.left[0]) < rms(dryOut.left[0]) * 0.5, "15 kHz must be cut by the lowpass")
        #expect(rms(low.left[0]) > 0.15, "200 Hz passes")
    }

    @Test("a device AU chain processes that lane only, and its latency is compensated on the other lane")
    func laneChainAndPDC() async throws {
        let rig = Rig()
        rig.store.updateLane("a") { $0.auChain = AUChainState(slots: [rig.slot(AUTest.limiterID)]) }
        let core = await rig.makeCore(lanes: ["a", "b"])
        let latency = core.lane(for: "a")?.auLatencyFrames ?? 0
        #expect(latency > 0)
        let report = core.refreshPDC()
        #expect(report.laneCompensationFrames == [0, latency])
        // Let the 20 ms delay crossfade of lane b finish, then an impulse reaches both lanes together.
        _ = rig.render(core, frames: 4096, lanes: 2) { _ in [Float](repeating: 0, count: 256) }
        let out = rig.render(core, frames: 4096, lanes: 2) { start in start == 0 ? T.impulse(256, at: 3, amplitude: 0.1) : [Float](repeating: 0, count: 256) }
        #expect(firstNonZero(out.left[0]) == 3 + latency)
        #expect(firstNonZero(out.left[1]) == 3 + latency)
    }

    @Test("an app AU chain processes that app and not another")
    func appChainProcessesOneApp() async throws {
        let rig = Rig()
        rig.store.updateApp(BusAppIdentity("x")) { $0.auChain = AUChainState(slots: [rig.slot(AUTest.lowpassID)]) }
        let core = await rig.makeCore(apps: ["x", "y"])
        let out = T.run(core, tapChannels: [2, 2], total: 9600, block: 256) { start, abl in
            // Both apps play the same 15 kHz tone; only x has the lowpass, so the sum is mostly y.
            T.setTap(abl, tap: 0, left: T.sine(abl.frames, frequency: 15_000, amplitude: 0.2, from: start))
            T.setTap(abl, tap: 1, left: [Float](repeating: 0, count: abl.frames))
        }
        let xOnly = rms(out.left[0])
        let both = T.run(core, tapChannels: [2, 2], total: 9600, block: 256) { start, abl in
            T.setTap(abl, tap: 0, left: [Float](repeating: 0, count: abl.frames))
            T.setTap(abl, tap: 1, left: T.sine(abl.frames, frequency: 15_000, amplitude: 0.2, from: start))
        }
        #expect(xOnly < rms(both.left[0]) * 0.5, "x is filtered, y is not")
    }

    // MARK: State

    @Test("fullState saved from a plugin comes back in the render instance")
    func fullStateRoundTrip() async throws {
        let source = try await AUTest.host(AUTest.delayID)
        AUTest.setParameter(source, address: 1, 0.123)
        let data = try source.saveState()
        let rig = Rig()
        rig.store.updateMaster { $0.auChain = AUChainState(slots: [rig.slot(AUTest.delayID, fullState: data)]) }
        let core = await rig.makeCore()
        let slot = try #require(core.master.auChain?.slots.first)
        let value = try #require(slot.host?.audioUnit.parameterTree?.parameter(withAddress: 1)?.value)
        #expect(abs(value - 0.123) < 0.001)
    }

    @Test("parameter edits in an open plugin window reach the render instance")
    func editorMirroring() async throws {
        let rig = Rig()
        let state = rig.slot(AUTest.delayID)
        rig.store.updateMaster { $0.auChain = AUChainState(slots: [state]) }
        let core = await rig.makeCore()
        let editor = try await AUTest.host(AUTest.delayID)
        rig.runtime.editorOpened(slotID: state.id, unit: editor.audioUnit)
        editor.audioUnit.parameterTree?.parameter(withAddress: 1)?.setValue(0.7, originator: nil)
        for _ in 0..<100 where rig.runtime.renderSlots(for: state.id).first?.host?.audioUnit.parameterTree?.parameter(withAddress: 1)?.value != 0.7 {
            try await Task.sleep(for: .milliseconds(5))
        }
        let slot = try #require(core.master.auChain?.slots.first)
        #expect(slot.host?.audioUnit.parameterTree?.parameter(withAddress: 1)?.value == 0.7)
        rig.runtime.editorClosed(slotID: state.id)
    }

    // MARK: Editing

    @Test("insert, reorder, bypass and remove change the chain without rebuilding the core")
    func liveEdits() async throws {
        let rig = Rig()
        let core = await rig.makeCore()
        #expect(core.master.auChain == nil)
        let a = rig.slot(AUTest.lowpassID, name: "a")
        let b = rig.slot(AUTest.delayID, name: "b")
        rig.store.updateMaster { $0.auChain = AUChainState(slots: [a, b]) }
        rig.runtime.reconcileAll()
        await rig.settle()
        #expect(core.master.auChain?.slots.map(\.id) == [a.id, b.id])

        rig.store.updateMaster { $0.auChain = AUChainState(slots: [b, a]) }
        rig.runtime.reconcileAll()
        #expect(core.master.auChain?.slots.map(\.id) == [b.id, a.id])

        var bypassed = b
        bypassed.isBypassed = true
        rig.store.updateMaster { $0.auChain = AUChainState(slots: [bypassed, a]) }
        rig.runtime.reconcileAll()
        #expect(core.master.auChain?.slot(id: b.id)?.isBypassed == true)

        rig.store.updateMaster { $0.auChain = AUChainState(slots: [a]) }
        rig.runtime.reconcileAll()
        #expect(core.master.auChain?.slots.map(\.id) == [a.id])
        #expect(rig.runtime.renderSlots(for: b.id).isEmpty)
    }

    @Test("a bypassed slot passes the dry signal and keeps its latency in the budget")
    func userBypass() async throws {
        let rig = Rig()
        var limiter = rig.slot(AUTest.limiterID)
        limiter.isBypassed = true
        rig.store.updateLane("a") { $0.auChain = AUChainState(slots: [limiter]) }
        let core = await rig.makeCore()
        #expect((core.lane(for: "a")?.auLatencyFrames ?? 0) > 0, "latency stays")
        _ = core.refreshPDC()
        _ = rig.render(core, frames: 4096) { _ in [Float](repeating: 0, count: 256) }
        let out = rig.render(core, frames: 4096) { start in start == 0 ? T.impulse(256, at: 3, amplitude: 0.1) : [Float](repeating: 0, count: 256) }
        let latency = core.lane(for: "a")?.auLatencyFrames ?? 0
        #expect(firstNonZero(out.left[0]) == 3 + latency, "the dry path is delayed like the plugin")
    }

    // MARK: Bypass of everything (performance mode, A/B switch)

    @Test("bypass all turns the wet path off and restores it exactly")
    func bypassAllRestores() async throws {
        let rig = Rig()
        rig.store.updateMaster { $0.auChain = AUChainState(slots: [rig.slot(AUTest.lowpassID)]) }
        let core = await rig.makeCore()
        let wet1 = rms(rig.render(core, rig.sine(15_000)).left[0])
        rig.runtime.setBypassAll(true)
        let slot = try #require(core.master.auChain?.slots.first)
        #expect(!slot.isEnabled)
        let dry = rms(rig.render(core, rig.sine(15_000)).left[0])
        #expect(dry > wet1 * 2, "bypassed: the 15 kHz tone passes")
        #expect(core.master.auChain?.count == 1, "the instance stays loaded")
        rig.runtime.setBypassAll(false)
        #expect(slot.isEnabled)
        let wet2 = rms(rig.render(core, rig.sine(15_000)).left[0])
        #expect(abs(wet2 - wet1) / wet1 < 0.02, "restored: \(wet1) vs \(wet2)")
    }

    // MARK: Faults

    @Test("a plugin that cannot load becomes a passthrough placeholder with a reason")
    func quarantinedPluginIsPlaceholder() async throws {
        let dir = AUTest.tempDirectory()
        let quarantine = AUQuarantine(directory: dir)
        let id = AUComponentID(type: "aufx", subType: "xxxx", manufacturer: "Test")
        quarantine.quarantine(id, reason: "test")
        let rig = Rig(builder: AUHostSlotBuilder(quarantine: quarantine))
        let state = rig.slot(id)
        rig.store.updateMaster { $0.auChain = AUChainState(slots: [state]) }
        let core = await rig.makeCore()
        let slot = try #require(core.master.auChain?.slots.first)
        #expect(!slot.hasPlugin)
        #expect(rig.runtime.failures[state.id] != nil)
        let out = rig.render(core, rig.sine(1000))
        #expect(rms(out.left[0]) > 0.15, "audio still passes")
    }

    @Test("a plugin returning an error, NaN or silence-breaking output is bypassed to dry")
    func faultInjectionBypasses() async throws {
        struct FaultyBuilder: AUSlotBuilding {
            func build(state: AUSlotState, sampleRate: Double, maxFrames: Int, cycleFrames: Int, settled: Bool, spare: AUHost?) async -> AUSlotBuildResult {
                let block = AUTest.fakeBlock { frames, left, _ in
                    var i = 0
                    while i < frames { left[i] = .nan; i += 1 }
                    return noErr
                }
                return AUSlotBuildResult(slot: AUChainSlot(renderBlock: block, state: state, sampleRate: sampleRate,
                                                           maxFrames: maxFrames, startSettled: true), failure: nil)
            }
        }
        let rig = Rig(builder: FaultyBuilder())
        rig.store.updateMaster { $0.auChain = AUChainState(slots: [rig.slot(AUTest.delayID)]) }
        let core = await rig.makeCore()
        let out = rig.render(core, rig.sine(1000))
        #expect(!out.left[0].contains { !$0.isFinite }, "no NaN leaves the master")
        #expect(rms(out.left[0]) > 0.15, "dry audio passes")
        let slot = try #require(core.master.auChain?.slots.first)
        #expect(slot.isFaulted)
    }

    // MARK: Rebuilds

    @Test("a rebuilt core gets its own instances of the same slots; the old core keeps playing")
    func chainSurvivesRebuild() async throws {
        let rig = Rig()
        let state = rig.slot(AUTest.lowpassID)
        rig.store.updateMaster { $0.auChain = AUChainState(slots: [state]) }
        let old = await rig.makeCore()
        let new = await rig.makeCore()
        let oldSlot = try #require(old.master.auChain?.slots.first)
        let newSlot = try #require(new.master.auChain?.slots.first)
        #expect(oldSlot !== newSlot && oldSlot.id == newSlot.id)
        #expect(oldSlot.host?.audioUnit !== newSlot.host?.audioUnit)
        rig.runtime.release(core: old)
        #expect(rig.runtime.renderSlots(for: state.id).count == 1)
        let out = rig.render(new, rig.sine(15_000))
        #expect(rms(out.left[0]) < 0.1)
    }

    @Test("a rebuilt core of another sample rate allocates its plugins at that rate")
    func rebuildAtOtherRate() async throws {
        let rig = Rig()
        rig.store.updateMaster { $0.auChain = AUChainState(slots: [rig.slot(AUTest.lowpassID)]) }
        let core = BusCore(
            config: BusCore.Config(sampleRate: 44_100, slotMap: T.slotMap(apps: ["x"], rest: false), layout: T.layout(["a"])),
            store: rig.store)
        await rig.prepare(core)
        let slot = try #require(core.master.auChain?.slots.first)
        #expect(slot.sampleRate == 44_100)
        #expect(slot.host?.sampleRate == 44_100)
    }

    @Test("a core released while its plugins load never gets them and does not hang the generation")
    func releaseDuringBuild() async throws {
        let rig = Rig()
        rig.store.updateMaster { $0.auChain = AUChainState(slots: [rig.slot(AUTest.lowpassID)]) }
        let core = T.makeCore(store: rig.store, apps: ["x"])
        var done = false
        rig.runtime.prepare(core: core, key: BusKey(members: ["a"]), workgroup: nil) { done = true }
        #expect(!done)
        rig.runtime.release(core: core)
        #expect(done, "release completes the generation's wait")
        await rig.settle()
        #expect((core.master.auChain?.count ?? 0) == 0)
    }

    @Test("the prepare wait gives up after the timeout and the generation starts without the plugin")
    func prepareTimeout() async throws {
        struct SlowBuilder: AUSlotBuilding {
            func build(state: AUSlotState, sampleRate: Double, maxFrames: Int, cycleFrames: Int, settled: Bool, spare: AUHost?) async -> AUSlotBuildResult {
                try? await Task.sleep(for: .seconds(30))
                return AUSlotBuildResult(slot: AUChainSlot(placeholder: state, sampleRate: sampleRate, maxFrames: maxFrames), failure: "slow")
            }
        }
        let rig = Rig(builder: SlowBuilder())
        rig.store.updateMaster { $0.auChain = AUChainState(slots: [rig.slot(AUTest.delayID)]) }
        let core = T.makeCore(store: rig.store, apps: ["x"])
        var done = false
        rig.runtime.prepare(core: core, key: BusKey(members: ["a"]), workgroup: nil) { done = true }
        #expect(!done)
        rig.clock.run(for: BusEffectsRuntime.prepareTimeout + 0.1)
        #expect(done)
        rig.runtime.shutdown()
    }

    @Test("a plugin that loads after the prepare timeout fades in instead of appearing at full wet")
    func lateSlotFadesIn() async throws {
        final class GatedBuilder: AUSlotBuilding, @unchecked Sendable {
            let gate = AUTest.Flag()
            func build(state: AUSlotState, sampleRate: Double, maxFrames: Int, cycleFrames: Int, settled: Bool, spare: AUHost?) async -> AUSlotBuildResult {
                for _ in 0..<2000 where !gate.isSet { try? await Task.sleep(for: .milliseconds(2)) }
                let slot = AUChainSlot(renderBlock: AUTest.gainBlock(0.5), state: state, sampleRate: sampleRate,
                                       maxFrames: maxFrames, startSettled: settled)
                return AUSlotBuildResult(slot: slot, failure: nil)
            }
        }
        let builder = GatedBuilder()
        let rig = Rig(builder: builder)
        rig.store.updateMaster { $0.auChain = AUChainState(slots: [rig.slot(AUTest.delayID)]) }
        let core = T.makeCore(store: rig.store, apps: ["x"])
        var done = false
        rig.runtime.prepare(core: core, key: BusKey(members: ["a"]), workgroup: nil) { done = true }
        rig.clock.run(for: BusEffectsRuntime.prepareTimeout + 0.1)
        #expect(done)
        builder.gate.set()
        await rig.settle()
        let slot = try #require(core.master.auChain?.slots.first)
        #expect(slot.wetGain == 0, "the late slot starts dry and ramps up")
        rig.runtime.shutdown()
    }

    @Test("relabelled strips drop the chain of the previous app")
    func relabelRebinds() async throws {
        let rig = Rig()
        rig.store.updateApp(BusAppIdentity("x")) { $0.auChain = AUChainState(slots: [rig.slot(AUTest.lowpassID)]) }
        let core = await rig.makeCore(apps: ["x"])
        #expect(core.strip(for: BusAppIdentity("x"))?.auChain?.count == 1)
        let map = SlotMap(entries: [SlotMap.Entry(identity: BusAppIdentity("z"), tapIndex: 0)], restTapIndex: nil, tapCount: 1)
        core.relabel(to: map, store: rig.store)
        rig.runtime.coreDidRelabel(core)
        #expect(core.strip(for: BusAppIdentity("z"))?.auChain == nil)
    }
}

// MARK: - Engine level

@MainActor
private extension BusEngineFixture {
    /// Runs the simulated clock while real time passes for plugin loads, until `condition` holds
    /// (or 150 s of real time are over: the full suite keeps the main actor busy).
    func settleAsync(until condition: () -> Bool = { true }) async {
        let deadline = Date().addingTimeInterval(150)
        repeat {
            run(0.1)
            try? await Task.sleep(for: .milliseconds(4))
            if (host?.isQuiescent ?? true), (host?.effects.pendingBuildCount ?? 0) == 0, condition() { break }
        } while Date() < deadline
        run(0.5)
    }

    func liveCore(_ members: String...) -> BusCore? { host?.controller.core(for: BusKey(members: members)) }
}

@Suite("Effects in the running engine")
@MainActor
struct BusEffectsEngineTests {
    private func chainSlot(_ id: AUComponentID = AUTest.lowpassID) -> AUSlotState { AUSlotState(component: id, name: "fx") }

    @Test("the effects controls follow the engine that runs")
    func gatingFollowsEngine() async {
        let legacy = BusEngineFixture(mode: .legacy)
        #expect(!EffectsUIModel.shared(for: legacy.settings).controlsEnabled)
        let bus = BusEngineFixture()
        await bus.settleAsync()
        #expect(EffectsUIModel.shared(for: bus.settings).controlsEnabled)
        #expect(BusEngineAvailability.isReady == false, "the bus is not 'ready' yet, but it runs")
        var current = bus.settings.appSettings
        current.engineMode = .legacy
        bus.settings.appSettings = current
        bus.engine.engineModeChanged()
        #expect(!EffectsUIModel.shared(for: bus.settings).controlsEnabled)
    }

    @Test("persisted chains travel in the bus state and make an app configured")
    func stateCarriesChains() {
        let fix = BusEngineFixture()
        fix.settings.setEffectChain([chainSlot()], for: .master)
        fix.settings.setEffectChain([chainSlot()], for: .device("spk"))
        fix.settings.setEffectChain([chainSlot()], for: .app("com.apple.Music"))
        let state = fix.engine.makeBusState()
        #expect(state.master.auChain.slots.count == 1)
        #expect(state.lanes["spk"]?.auChain.slots.count == 1)
        #expect(state.apps[BusAppIdentity("com.apple.Music")]?.auChain.slots.count == 1)
        #expect(!state.auBypass)
    }

    @Test("adding an effect attaches a live chain to master, lane and app of the running bus")
    func addEffectEndToEnd() async throws {
        let fix = BusEngineFixture()
        await fix.settleAsync()
        let controller = EffectsUIModel.shared(for: fix.settings).controller
        let info = AUPluginInfo(id: AUTest.lowpassID, name: "AULowpass", manufacturerName: "Apple", versionString: "1",
                                version: 1, isV3: false, isMusicEffect: false, isSandboxSafe: true,
                                canLoadInProcess: true, canLoadOutOfProcess: false)
        controller.addPlugin(info, to: .master)
        controller.addPlugin(info, to: .device("spk"))
        controller.addPlugin(info, to: .app("com.apple.Music"))
        // The app has a chain now, so it counts as configured and may move to its own slot.
        func attached() -> Bool {
            guard let core = fix.liveCore("spk") else { return false }
            return core.master.auChain?.count == 1 && core.lane(for: "spk")?.processor.auChain?.count == 1
                && core.strip(for: BusAppIdentity("com.apple.Music"))?.auChain?.count == 1
        }
        await fix.settleAsync(until: attached)
        let core = try #require(fix.liveCore("spk"))
        #expect(core.master.auChain?.count == 1)
        #expect(core.lane(for: "spk")?.processor.auChain?.count == 1)
        #expect(core.strip(for: BusAppIdentity("com.apple.Music"))?.auChain?.count == 1)

        controller.setEffectsBypassed(true)
        let slot = try #require(core.master.auChain?.slots.first)
        #expect(!slot.isEnabled)
        controller.setEffectsBypassed(false)
        #expect(slot.isEnabled)
        controller.removeSlot(slot.id, from: .master)
        #expect(core.master.auChain?.count == 0)
    }

    @Test("performance mode bypasses every chain and ending it restores them")
    func performanceModeBypass() async throws {
        let fix = BusEngineFixture()
        fix.settings.setEffectChain([chainSlot()], for: .master)
        fix.engine.busSync()
        await fix.settleAsync { fix.liveCore("spk")?.master.auChain?.count == 1 }
        let core = try #require(fix.liveCore("spk"))
        let slot = try #require(core.master.auChain?.slots.first)
        #expect(slot.isEnabled)
        fix.engine.setPerformanceMode(true)
        await fix.settleAsync { fix.liveCore("spk")?.master.auChain?.slots.first?.isEnabled == false }
        let bypassed = try #require(fix.liveCore("spk")?.master.auChain?.slots.first)
        #expect(!bypassed.isEnabled)
        #expect(fix.settings.effectChain(for: .master).count == 1, "settings are untouched")
        fix.engine.setPerformanceMode(false)
        await fix.settleAsync { fix.liveCore("spk")?.master.auChain?.slots.first?.isEnabled == true }
        let restored = try #require(fix.liveCore("spk")?.master.auChain?.slots.first)
        #expect(restored.isEnabled)
    }

    @Test("switching to legacy and back to the bus re-attaches the persisted chains")
    func engineSwitchKeepsChains() async throws {
        let fix = BusEngineFixture()
        fix.settings.setEffectChain([chainSlot()], for: .master)
        fix.engine.busSync()
        await fix.settleAsync { fix.liveCore("spk")?.master.auChain?.count == 1 }
        #expect(fix.liveCore("spk")?.master.auChain?.count == 1)

        var s = fix.settings.appSettings
        s.engineMode = .legacy
        fix.settings.appSettings = s
        fix.engine.engineModeChanged()
        await fix.settleAsync()
        #expect(fix.engine.busHost == nil)
        #expect(fix.settings.effectChain(for: .master).count == 1)

        s.engineMode = .bus
        fix.settings.appSettings = s
        fix.engine.engineModeChanged()
        await fix.settleAsync { fix.liveCore("spk")?.master.auChain?.count == 1 }
        #expect(fix.liveCore("spk")?.master.auChain?.count == 1)
    }

    @Test("a bus rebuild keeps the chains (new core, new instances)")
    func busRebuildKeepsChains() async throws {
        let fix = BusEngineFixture()
        fix.settings.setEffectChain([chainSlot()], for: .master)
        fix.engine.busSync()
        await fix.settleAsync { fix.liveCore("spk")?.master.auChain?.count == 1 }
        let first = try #require(fix.liveCore("spk"))
        // A second output device in a group changes the plan: a different bus is built.
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")])
        #expect(fix.engine.activateOutputGroup(group.id))
        await fix.settleAsync { fix.liveCore("hp", "spk")?.master.auChain?.count == 1 }
        let rebuilt = try #require(fix.liveCore("hp", "spk"))
        #expect(rebuilt !== first)
        #expect(rebuilt.master.auChain?.count == 1)
    }
}

// FineTuneTests/AUStateAndLevelTests.swift
// Editor state at quit and beyond parameters, one count per crash across cores, ladder L3.
// Fakes and Apple plugins on the simulated clock; no sound, no real taps.
import AudioToolbox
import Foundation
import Synchronization
import Testing
@testable import FineTune

// MARK: - Controller: quit save and state notifications

@MainActor
private final class SlowSession: EffectsEditingSession {
    var latencyFrames = 0
    var audioUnit: AUAudioUnit? { nil }
    var state: Data
    /// How long a blocking save takes (a plugin whose service is slow).
    let takes: TimeInterval
    private(set) var timeouts: [TimeInterval] = []
    init(state: Data, takes: TimeInterval) { self.state = state; self.takes = takes }
    func saveState() async throws -> Data { state }
    func saveStateNow(timeout: TimeInterval) -> Data? {
        timeouts.append(timeout)
        if takes > timeout { Thread.sleep(forTimeInterval: timeout); return nil }
        Thread.sleep(forTimeInterval: takes)
        return state
    }
    func close() {}
}

@MainActor
private final class SessionFactory: EffectsSessionFactory {
    var sessions: [UUID: SlowSession] = [:]
    var takes: TimeInterval = 0
    func open(slot: AUSlotState) async throws -> any EffectsEditingSession {
        let session = SlowSession(state: Data([9]), takes: takes)
        sessions[slot.id] = session
        return session
    }
}

@MainActor
private final class StateRenderer: EffectsRendering {
    var saved: [(UUID, Data)] = []
    func effectsChainDidChange(_ location: EffectsLocation, slots: [AUSlotState]) {}
    func effectsBypassDidChange(_ bypassed: Bool) {}
    func effectsEditorStateSaved(slotID: UUID, state: Data) { saved.append((slotID, state)) }
}

@Suite("Plugin editor state: quit and notifications")
@MainActor
struct EditorStateTests {
    private func rig(takes: TimeInterval) -> (EffectsController, SessionFactory, StateRenderer, SettingsManager) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BetterTuneState-\(UUID().uuidString)")
        let settings = SettingsManager(directory: dir)
        let factory = SessionFactory()
        factory.takes = takes
        let renderer = StateRenderer()
        let controller = EffectsController(settings: settings, factory: factory, renderer: renderer)
        return (controller, factory, renderer, settings)
    }

    private func info(_ sub: String) -> AUPluginInfo {
        AUPluginInfo(id: AUComponentID(type: "aufx", subType: sub, manufacturer: "Test"), name: sub, manufacturerName: "T",
                     versionString: "1", version: 1, isV3: false, isMusicEffect: false, isSandboxSafe: true,
                     canLoadInProcess: true, canLoadOutOfProcess: true)
    }

    @Test("quit saves every open window with one shared time budget")
    func quitBudgetIsShared() async throws {
        let (controller, factory, _, settings) = rig(takes: 0.2)
        var ids: [UUID] = []
        for sub in ["aaaa", "bbbb", "cccc"] {
            let id = try #require(controller.addPlugin(info(sub), to: .master))
            await controller.openEditor(slotID: id, in: .master, ownerName: "Master")
            ids.append(id)
        }
        let start = Date()
        controller.saveAllOpenEditorsNow(timeout: 0.3)
        let spent = Date().timeIntervalSince(start)
        #expect(spent < 0.5, "bounded at the budget, not 3 x 0.2 s: \(spent)")
        let timeouts = ids.compactMap { factory.sessions[$0]?.timeouts.first }
        #expect(timeouts.allSatisfy { $0 <= 0.3 })
        #expect(timeouts.count >= 2 && timeouts.count <= 3)
        // The first window made it (0.2 s fits); later ones get only what is left.
        #expect(settings.effectChain(for: .master).contains { $0.fullState == Data([9]) })
    }

    @Test("a window whose state call hangs does not hold the quit")
    func hangingWindow() async throws {
        let (controller, _, _, _) = rig(takes: 5)
        let id = try #require(controller.addPlugin(info("aaaa"), to: .master))
        await controller.openEditor(slotID: id, in: .master, ownerName: "Master")
        let start = Date()
        controller.saveAllOpenEditorsNow(timeout: 0.2)
        #expect(Date().timeIntervalSince(start) < 0.5)
        #expect(controller.slot(id, in: .master)?.fullState == nil)
    }

    @Test("edits in the last interval before a window closes are saved on close")
    func closeSaves() async throws {
        let (controller, factory, _, _) = rig(takes: 0)
        let id = try #require(controller.addPlugin(info("aaaa"), to: .master))
        await controller.openEditor(slotID: id, in: .master, ownerName: "Master")
        factory.sessions[id]?.state = Data([1, 2, 3])
        controller.closeEditor(slotID: id)
        await controller.waitForPendingSaves()
        #expect(controller.slot(id, in: .master)?.fullState == Data([1, 2, 3]))
    }

    @Test("the renderer hears about a saved state only when it changed")
    func rendererNotified() async throws {
        let (controller, factory, renderer, _) = rig(takes: 0)
        let id = try #require(controller.addPlugin(info("aaaa"), to: .master))
        await controller.openEditor(slotID: id, in: .master, ownerName: "Master")
        await controller.saveAllOpenEditors()
        #expect(renderer.saved.count == 1)
        await controller.saveAllOpenEditors()
        #expect(renderer.saved.count == 1, "unchanged state is not reported again")
        factory.sessions[id]?.state = Data([4])
        await controller.saveAllOpenEditors()
        #expect(renderer.saved.count == 2)
    }
}

// MARK: - Runtime

@MainActor
private final class Builder: AUSlotBuilding, @unchecked Sendable {
    let log = Mutex<[Data?]>([])
    let faulty: Bool
    let inner = AUHostSlotBuilder(quarantine: nil)
    nonisolated init(faulty: Bool = false) { self.faulty = faulty }

    nonisolated func build(state: AUSlotState, sampleRate: Double, maxFrames: Int, cycleFrames: Int, settled: Bool,
                           spare: AUHost?) async -> AUSlotBuildResult {
        log.withLock { $0.append(state.fullState) }
        if faulty {
            let block = AUTest.fakeBlock { _, _, _ in kAudio_ParamError }
            return AUSlotBuildResult(slot: AUChainSlot(renderBlock: block, state: state, sampleRate: sampleRate,
                                                       maxFrames: maxFrames, startSettled: true), failure: nil)
        }
        return await inner.build(state: state, sampleRate: sampleRate, maxFrames: maxFrames, cycleFrames: cycleFrames,
                                 settled: settled, spare: spare)
    }
    nonisolated var builds: [Data?] { log.withLock { $0 } }
}

@MainActor
private final class RuntimeRig {
    let store = BusParamStore()
    let clock = SimClock()
    let runtime: BusEffectsRuntime
    let builder: Builder
    var quarantined: [AUComponentID] = []
    var suspended: [String?] = []

    init(faulty: Bool = false, quarantine: AUQuarantine? = nil) {
        builder = Builder(faulty: faulty)
        let clock = self.clock
        runtime = BusEffectsRuntime(store: store, scheduler: SimScheduler(clock: clock), builder: builder, now: { clock.now })
        runtime.quarantine = quarantine
        runtime.onQuarantined = { [unowned self] id, _ in self.quarantined.append(id) }
        runtime.onSuspended = { [unowned self] reason in self.suspended.append(reason) }
    }

    func makeCore(chainsEnabled: Bool = true) async -> BusCore {
        let core = BusTest.makeCore(store: store, apps: ["x"], lanes: ["a"])
        store.attach(core)
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            runtime.prepare(core: core, key: BusKey(members: ["a"]), workgroup: nil, chainsEnabled: chainsEnabled) { c.resume() }
        }
        return core
    }

    func pump(_ core: BusCore, blocks: Int = 12) {
        _ = BusTest.run(core, tapChannels: [2], total: blocks * 256, block: 256) { start, abl in
            BusTest.setTap(abl, tap: 0, left: BusTest.sine(abl.frames, frequency: 440, amplitude: 0.3, from: start))
        }
    }

    func wait(_ condition: () -> Bool) async {
        for _ in 0..<600 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }
}

private func state(_ value: Float) -> Data {
    try! PropertyListSerialization.data(fromPropertyList: ["v": value], format: .binary, options: 0)
}

@Suite("Editor state beyond parameters")
@MainActor
struct StateDivergenceTests {
    private func slot(_ id: AUComponentID = AUTest.limiterID) -> AUSlotState { AUSlotState(component: id, name: "fx") }

    @Test("a render instance that differs from the saved editor state is swapped for a fresh one, PDC intact")
    func divergenceSwaps() async throws {
        let rig = RuntimeRig()
        let s = slot()
        rig.store.updateLane("a") { $0.auChain = AUChainState(slots: [s]) }
        let core = await rig.makeCore()
        let old = try #require(core.lane(for: "a")?.processor.auChain?.slots.first)
        let latency = core.lane(for: "a")?.auLatencyFrames ?? 0
        #expect(latency > 0)

        rig.runtime.readRenderState = { _ in state(1) }
        let saved = state(2)
        rig.runtime.editorStateSaved(slotID: s.id, state: saved)
        await rig.wait { rig.builder.builds.count == 2 }
        #expect(old.isBypassed, "the old instance fades to dry first")
        rig.clock.run(for: 0.1)
        await rig.wait { core.lane(for: "a")?.processor.auChain?.slots.first !== old }
        let fresh = try #require(core.lane(for: "a")?.processor.auChain?.slots.first)
        #expect(fresh !== old)
        #expect(rig.builder.builds.last == saved, "built from the new state")
        #expect(!fresh.isBypassed)
        #expect(core.lane(for: "a")?.processor.auChain?.count == 1)
        #expect(core.lane(for: "a")?.auLatencyFrames == latency, "PDC unchanged")
    }

    @Test("an editor state the render instance already has changes nothing, and is checked once")
    func noDivergence() async throws {
        let rig = RuntimeRig()
        let s = slot()
        rig.store.updateMaster { $0.auChain = AUChainState(slots: [s]) }
        let core = await rig.makeCore()
        let old = try #require(core.master.auChain?.slots.first)
        let reads = Mutex(0)
        rig.runtime.readRenderState = { _ in reads.withLock { $0 += 1 }; return state(5) }
        rig.runtime.editorStateSaved(slotID: s.id, state: state(5))
        rig.runtime.editorStateSaved(slotID: s.id, state: state(5))
        await rig.wait { reads.withLock { $0 } >= 1 }
        rig.clock.run(for: 0.2)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(core.master.auChain?.slots.first === old)
        #expect(!old.isBypassed)
        #expect(reads.withLock { $0 } == 1, "the second identical save is not looked at again")
        #expect(rig.builder.builds.count == 1)
    }

    @Test("a timed-out read compares nothing: the same state is checked again when it comes back")
    func timeoutIsNotRecorded() async throws {
        let rig = RuntimeRig()
        let s = slot()
        rig.store.updateMaster { $0.auChain = AUChainState(slots: [s]) }
        let core = await rig.makeCore()
        let reads = Mutex(0)
        rig.runtime.readRenderState = { _ in reads.withLock { $0 += 1 }; return nil }
        let saved = state(2)
        rig.runtime.editorStateSaved(slotID: s.id, state: saved)
        await rig.wait { reads.withLock { $0 } >= 1 }
        try? await Task.sleep(for: .milliseconds(20))
        rig.runtime.readRenderState = { _ in state(1) }
        rig.runtime.editorStateSaved(slotID: s.id, state: saved)
        await rig.wait { rig.builder.builds.count == 2 }
        #expect(rig.builder.builds.last == saved)
        _ = core
    }

    @Test("a state saved while chains are suspended (L3) is checked when they run again")
    func suspendedStateReplays() async throws {
        let rig = RuntimeRig()
        let s = slot()
        rig.store.updateMaster { $0.auChain = AUChainState(slots: [s]) }
        let core = await rig.makeCore()
        rig.runtime.readRenderState = { _ in state(1) }
        rig.runtime.setChainsEnabled(false, core: core)
        let saved = state(2)
        rig.runtime.editorStateSaved(slotID: s.id, state: saved)
        try? await Task.sleep(for: .milliseconds(20))
        #expect(rig.builder.builds.count == 1, "nothing is compared while suspended")
        rig.runtime.setChainsEnabled(true, core: core)
        await rig.wait { rig.builder.builds.count == 2 }
        #expect(rig.builder.builds.last == saved)
    }

    @Test("states compare as property lists, not as bytes")
    func compare() {
        let a = try! PropertyListSerialization.data(fromPropertyList: ["x": 1, "y": 2], format: .binary, options: 0)
        let b = try! PropertyListSerialization.data(fromPropertyList: ["y": 2, "x": 1], format: .xml, options: 0)
        #expect(BusEffectsRuntime.sameState(a, b))
        #expect(!BusEffectsRuntime.sameState(a, state(1)))
    }
}

@Suite("One crash, one count, one notice")
@MainActor
struct CrashDedupeTests {
    @Test("two cores with the same failing plugin count once and notify once")
    func twoCoresOneCount() async throws {
        let quarantine = AUQuarantine(directory: AUTest.tempDirectory())
        let rig = RuntimeRig(faulty: true, quarantine: quarantine)
        let component = AUComponentID(type: "aufx", subType: "tstx", manufacturer: "Test")
        let s = AUSlotState(component: component, name: "fx")
        rig.store.updateMaster { $0.auChain = AUChainState(slots: [s]) }
        let live = await rig.makeCore()
        let next = await rig.makeCore()          // the successor generation, same plugin
        for round in 0..<3 {
            rig.pump(live)
            rig.clock.run(for: 0.6)              // the live core's instance faults, a pass counts it
            rig.pump(next)
            rig.clock.run(for: 0.6)              // the successor's copy faults in a later pass
            if round < 2 {
                let before = (live.master.auChain?.slots.first, next.master.auChain?.slots.first)
                rig.runtime.retry(slotID: s.id)
                await rig.wait { live.master.auChain?.slots.first !== before.0 && next.master.auChain?.slots.first !== before.1
                    && live.master.auChain?.count == 1 && next.master.auChain?.count == 1 }
            }
        }
        #expect(rig.runtime.recentFaultCount(for: component) == 3, "three crashes, not six")
        #expect(quarantine.isQuarantined(component))
        #expect(rig.quarantined == [component], "one notice")
    }
}

@Suite("Ladder L3 in the runtime")
@MainActor
struct LevelRuntimeTests {
    private func slot() -> AUSlotState { AUSlotState(component: AUTest.lowpassID, name: "fx") }

    @Test("a core prepared at L3 builds no plugins and reports the reason; recovery builds them")
    func withoutAU() async throws {
        let rig = RuntimeRig()
        rig.store.updateMaster { $0.auChain = AUChainState(slots: [slot()]) }
        let core = await rig.makeCore(chainsEnabled: false)
        #expect(rig.builder.builds.isEmpty, "nothing was instantiated")
        #expect((core.master.auChain?.count ?? 0) == 0)
        #expect(rig.suspended.last ?? nil != nil)

        rig.runtime.setChainsEnabled(true, core: core)
        await rig.wait { core.master.auChain?.count == 1 }
        #expect(core.master.auChain?.count == 1)
        #expect(rig.suspended.last == .some(nil), "the reason is cleared")
    }

    @Test("when L3 starts under a live core its chains stop being heard and come back after")
    func liveCoreDisabled() async throws {
        let rig = RuntimeRig()
        rig.store.updateMaster { $0.auChain = AUChainState(slots: [slot()]) }
        let core = await rig.makeCore()
        let live = try #require(core.master.auChain?.slots.first)
        #expect(live.isEnabled)
        rig.runtime.setChainsEnabled(false, core: core)
        #expect(!live.isEnabled)
        #expect(core.master.auChain?.count == 1, "the instance stays loaded")
        rig.runtime.reconcileAll()
        #expect(!live.isEnabled, "a later sync does not turn it on again")
        rig.runtime.setChainsEnabled(true, core: core)
        #expect(live.isEnabled)
    }

    @Test("the controller shows effects as temporarily off with the reason")
    func controllerReason() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BetterTuneL3-\(UUID().uuidString)")
        let controller = EffectsController(settings: SettingsManager(directory: dir))
        controller.setEffectsSuspended(reason: "reduced mode")
        #expect(controller.effectsSuspendedReason == "reduced mode")
        controller.setEffectsSuspended(reason: nil)
        #expect(controller.effectsSuspendedReason == nil)
    }
}

// FineTuneTests/EffectsControllerTests.swift
// BetterTune: slot operations, persistence, editor lifecycle and state saving of
// EffectsController, with fake plugin sessions and a manual clock.
import AudioToolbox
import Foundation
import Testing
@testable import FineTune

@MainActor
private final class FakeSession: EffectsEditingSession {
    var latencyFrames: Int
    var audioUnit: AUAudioUnit? { nil }
    var state: Data
    var failSave = false
    private(set) var closed = false
    private(set) var saveCalls = 0

    init(latency: Int = 0, state: Data = Data([1])) {
        latencyFrames = latency
        self.state = state
    }

    func saveState() async throws -> Data {
        saveCalls += 1
        if failSave { throw AUHostError.stateTimeout }
        return state
    }

    func saveStateNow(timeout: TimeInterval) -> Data? { failSave ? nil : state }

    func close() { closed = true }
}

@MainActor
private final class FakeFactory: EffectsSessionFactory {
    var sessions: [UUID: FakeSession] = [:]
    var latency = 0
    var error: Error?
    private(set) var opened: [UUID] = []
    /// When set, `open` waits for `release()` so a test can act while a plugin is loading.
    var gate = false
    private var waiter: CheckedContinuation<Void, Never>?

    func open(slot: AUSlotState) async throws -> any EffectsEditingSession {
        opened.append(slot.id)
        if gate { await withCheckedContinuation { waiter = $0 } }
        if let error { throw error }
        let session = FakeSession(latency: latency)
        sessions[slot.id] = session
        return session
    }

    func release() { waiter?.resume(); waiter = nil }
    var isWaiting: Bool { waiter != nil }
}

@MainActor
private final class RecordingRenderer: EffectsRendering {
    var chains: [(EffectsLocation, [UUID])] = []
    var bypass: [Bool] = []
    var retries: [UUID] = []
    func effectsRetry(slotID: UUID) { retries.append(slotID) }
    func effectsChainDidChange(_ location: EffectsLocation, slots: [AUSlotState]) {
        chains.append((location, slots.map(\.id)))
    }
    func effectsBypassDidChange(_ bypassed: Bool) { bypass.append(bypassed) }
}

@MainActor
private final class RecordingPresenter: EffectsEditorPresenting {
    var presented: [(slot: UUID, title: String, frame: String)] = []
    var dismissed: [UUID] = []
    func present(session: any EffectsEditingSession, slotID: UUID, title: String, frameName: String) {
        presented.append((slotID, title, frameName))
    }
    func dismiss(slotID: UUID) { dismissed.append(slotID) }
}

@MainActor
private struct Rig {
    let controller: EffectsController
    let settings: SettingsManager
    let dir: URL
    let factory = FakeFactory()
    let renderer = RecordingRenderer()
    let presenter = RecordingPresenter()
    let clock = ManualEngineScheduler()
    let quarantine: AUQuarantine

    init() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("BetterTuneFXC-\(UUID().uuidString)")
        settings = SettingsManager(directory: dir)
        quarantine = AUQuarantine(directory: dir.appendingPathComponent("q"))
        controller = EffectsController(settings: settings, quarantine: quarantine, factory: factory,
                                       scheduler: clock, renderer: renderer)
        controller.presenter = presenter
    }
}

private func plugin(_ sub: String, _ name: String, maker: String = "Zzzz") -> AUPluginInfo {
    var description = AUComponentID(type: "aufx", subType: sub, manufacturer: maker).componentDescription
    description.componentFlags = 2
    let record = AUComponentRecord(description: description, name: name, manufacturerName: "Maker",
                                   versionString: "1.0", version: 1, isSandboxSafe: true)
    return AUComponentCatalog.makeInfo(id: AUComponentID(description), record: record)
}

@Suite("EffectsController chain operations")
@MainActor
struct EffectsControllerChainTests {
    @Test("add appends, inserts at an index and clamps bad indices")
    func add() throws {
        let rig = Rig()
        let a = try #require(rig.controller.addPlugin(plugin("aaaa", "A"), to: .master))
        let b = try #require(rig.controller.addPlugin(plugin("bbbb", "B"), to: .master))
        let front = try #require(rig.controller.addPlugin(plugin("cccc", "C"), to: .master, at: 0))
        let wild = try #require(rig.controller.addPlugin(plugin("dddd", "D"), to: .master, at: 99))
        let negative = try #require(rig.controller.addPlugin(plugin("eeee", "E"), to: .master, at: -4))
        #expect(rig.controller.slots(for: .master).map(\.id) == [negative, front, a, b, wild])
    }

    @Test("a chain stops at the stored limit")
    func chainLimit() {
        let rig = Rig()
        for i in 0..<AUChainState.maxSlots {
            #expect(rig.controller.addPlugin(plugin("a\(i)aa", "P\(i)"), to: .master) != nil)
        }
        #expect(rig.controller.canAddPlugin(to: .master) == false)
        #expect(rig.controller.addPlugin(plugin("zzzz", "Z"), to: .master) == nil)
        #expect(rig.controller.slots(for: .master).count == AUChainState.maxSlots)
        #expect(rig.controller.canAddPlugin(to: .app("x")))
    }

    @Test("windows of slots wiped by a settings reset are closed")
    func resetClosesWindows() async throws {
        let rig = Rig()
        let id = try #require(rig.controller.addPlugin(plugin("aaaa", "A"), to: .master))
        await rig.controller.openEditor(slotID: id, in: .master, ownerName: "Master")
        let session = try #require(rig.factory.sessions[id])
        rig.settings.resetAllSettings()
        rig.controller.closeEditorsWithoutSlots()
        await rig.controller.waitForPendingSaves()
        #expect(rig.presenter.dismissed == [id])
        #expect(session.closed)
        #expect(session.saveCalls == 0)
        #expect(rig.controller.openEditorIDs.isEmpty)
    }

    @Test("the same plugin can sit in a chain twice and chains are independent per location")
    func duplicatesAndLocations() {
        let rig = Rig()
        let p = plugin("aaaa", "A")
        rig.controller.addPlugin(p, to: .app("x"))
        rig.controller.addPlugin(p, to: .app("x"))
        rig.controller.addPlugin(p, to: .device("spk"))
        #expect(rig.controller.slots(for: .app("x")).count == 2)
        #expect(Set(rig.controller.slots(for: .app("x")).map(\.id)).count == 2)
        #expect(rig.controller.slots(for: .device("spk")).count == 1)
        #expect(rig.controller.slots(for: .master).isEmpty)
    }

    @Test("remove deletes only that slot and ignores unknown ids")
    func remove() throws {
        let rig = Rig()
        let a = try #require(rig.controller.addPlugin(plugin("aaaa", "A"), to: .master))
        let b = try #require(rig.controller.addPlugin(plugin("bbbb", "B"), to: .master))
        rig.controller.removeSlot(UUID(), from: .master)
        rig.controller.removeSlot(a, from: .device("elsewhere"))
        #expect(rig.controller.slots(for: .master).count == 2)
        rig.controller.removeSlot(a, from: .master)
        #expect(rig.controller.slots(for: .master).map(\.id) == [b])
        rig.controller.removeSlot(b, from: .master)
        #expect(rig.settings.allEffectChains.isEmpty)
    }

    @Test("move to an index, onto another slot, out of range and onto itself")
    func move() throws {
        let rig = Rig()
        let ids = try ["a", "b", "c", "d"].map { try #require(rig.controller.addPlugin(plugin($0 + $0 + $0 + $0, $0), to: .master)) }
        rig.controller.moveSlot(ids[0], to: 2, in: .master)
        #expect(rig.controller.slots(for: .master).map(\.id) == [ids[1], ids[2], ids[0], ids[3]])
        rig.controller.moveSlot(ids[3], onto: ids[1], in: .master)
        #expect(rig.controller.slots(for: .master).map(\.id) == [ids[3], ids[1], ids[2], ids[0]])
        rig.controller.moveSlot(ids[3], to: 100, in: .master)
        #expect(rig.controller.slots(for: .master).last?.id == ids[3])
        rig.controller.moveSlot(ids[1], to: -9, in: .master)
        #expect(rig.controller.slots(for: .master).first?.id == ids[1])
        let before = rig.controller.slots(for: .master).map(\.id)
        let changes = rig.renderer.chains.count
        rig.controller.moveSlot(ids[1], onto: ids[1], in: .master)
        rig.controller.moveSlot(UUID(), to: 1, in: .master)
        rig.controller.moveSlot(ids[1], onto: UUID(), in: .master)
        #expect(rig.controller.slots(for: .master).map(\.id) == before)
        #expect(rig.renderer.chains.count == changes)
    }

    @Test("bypass and rename edit one slot, rename rejects blank names")
    func bypassRename() throws {
        let rig = Rig()
        let a = try #require(rig.controller.addPlugin(plugin("aaaa", "A"), to: .master))
        let b = try #require(rig.controller.addPlugin(plugin("bbbb", "B"), to: .master))
        rig.controller.setBypassed(true, slotID: a, in: .master)
        #expect(rig.controller.slot(a, in: .master)?.isBypassed == true)
        #expect(rig.controller.slot(b, in: .master)?.isBypassed == false)
        rig.controller.rename(a, to: "  Warm  ", in: .master)
        #expect(rig.controller.slot(a, in: .master)?.name == "Warm")
        rig.controller.rename(a, to: "   ", in: .master)
        rig.controller.rename(a, to: "", in: .master)
        #expect(rig.controller.slot(a, in: .master)?.name == "Warm")
        rig.controller.setBypassed(true, slotID: UUID(), in: .master)
    }

    @Test("unchanged edits do not notify the renderer")
    func noOpEdits() throws {
        let rig = Rig()
        let a = try #require(rig.controller.addPlugin(plugin("aaaa", "A"), to: .master))
        let count = rig.renderer.chains.count
        rig.controller.setBypassed(false, slotID: a, in: .master)
        rig.controller.rename(a, to: "A", in: .master)
        #expect(rig.renderer.chains.count == count)
    }

    @Test("every change reaches the renderer with the new slot order")
    func rendererNotified() throws {
        let rig = Rig()
        let a = try #require(rig.controller.addPlugin(plugin("aaaa", "A"), to: .device("d")))
        let b = try #require(rig.controller.addPlugin(plugin("bbbb", "B"), to: .device("d")))
        rig.controller.moveSlot(b, to: 0, in: .device("d"))
        rig.controller.removeSlot(a, from: .device("d"))
        #expect(rig.renderer.chains.map(\.1) == [[a], [a, b], [b, a], [b]])
        #expect(rig.renderer.chains.allSatisfy { $0.0 == .device("d") })
    }

    @Test("global bypass persists and notifies once per real change")
    func globalBypass() {
        let rig = Rig()
        #expect(!rig.controller.effectsBypassed)
        rig.controller.setEffectsBypassed(true)
        rig.controller.setEffectsBypassed(true)
        rig.controller.setEffectsBypassed(false)
        #expect(rig.renderer.bypass == [true, false])
        #expect(!rig.settings.effectsBypassed)
    }

    @Test("chains are saved to disk and reload in order")
    func persistence() throws {
        let rig = Rig()
        let a = try #require(rig.controller.addPlugin(plugin("aaaa", "A"), to: .app("com.example.app")))
        let b = try #require(rig.controller.addPlugin(plugin("bbbb", "B"), to: .app("com.example.app")))
        rig.controller.setBypassed(true, slotID: a, in: .app("com.example.app"))
        rig.controller.setEffectsBypassed(true)
        rig.settings.flushSync()
        let reloaded = SettingsManager(directory: rig.dir)
        #expect(reloaded.effectChain(for: .app("com.example.app")).map(\.id) == [a, b])
        #expect(reloaded.effectChain(for: .app("com.example.app")).first?.isBypassed == true)
        #expect(reloaded.effectsBypassed)
    }

    @Test("a quarantined plugin cannot be added")
    func quarantinedAdd() {
        let rig = Rig()
        let bad = plugin("bad1", "Bad")
        rig.quarantine.quarantine(bad.id, reason: "crashed")
        #expect(rig.controller.disabledReason(for: bad.id) == "crashed")
        #expect(rig.controller.addPlugin(bad, to: .master) == nil)
        #expect(rig.controller.slots(for: .master).isEmpty)
        #expect(rig.controller.disabledReason(for: plugin("good", "Good").id) == nil)
    }

    @Test("latency adds up over the chain, bypassed slots included")
    func chainLatency() throws {
        let rig = Rig()
        let a = try #require(rig.controller.addPlugin(plugin("aaaa", "A"), to: .master))
        rig.controller.addPlugin(plugin("bbbb", "B"), to: .master)
        #expect(rig.controller.chainLatencyFrames(for: .master) == 0)
        rig.factory.latency = 120
        rig.settings.setEffectChain(rig.controller.slots(for: .master).map { var s = $0; s.latencyFrames = 100; return s }, for: .master)
        rig.controller.setBypassed(true, slotID: a, in: .master)
        #expect(rig.controller.chainLatencyFrames(for: .master) == 200)
    }
}

@Suite("EffectsController plugin editors")
@MainActor
struct EffectsControllerEditorTests {
    @Test("opening shows a window titled with plugin and owner and stores the latency")
    func open() async throws {
        let rig = Rig()
        rig.factory.latency = 256
        let id = try #require(rig.controller.addPlugin(plugin("aaaa", "AUDelay"), to: .app("x")))
        await rig.controller.openEditor(slotID: id, in: .app("x"), ownerName: "Music")
        #expect(rig.presenter.presented.count == 1)
        #expect(rig.presenter.presented.first?.title == "AUDelay \u{2014} Music")
        #expect(rig.presenter.presented.first?.frame == "BetterTune.Plugin.aufx/aaaa/Zzzz")
        #expect(rig.controller.openEditorIDs == [id])
        #expect(rig.controller.slot(id, in: .app("x"))?.latencyFrames == 256)
    }

    @Test("opening twice shows one window")
    func openTwice() async throws {
        let rig = Rig()
        let id = try #require(rig.controller.addPlugin(plugin("aaaa", "A"), to: .master))
        await rig.controller.openEditor(slotID: id, in: .master, ownerName: "Master")
        await rig.controller.openEditor(slotID: id, in: .master, ownerName: "Master")
        #expect(rig.factory.opened.count == 1)
        #expect(rig.presenter.presented.count == 1)
    }

    @Test("Try again on a failed slot is forwarded to the renderer")
    func retryForwarded() throws {
        let rig = Rig()
        let id = try #require(rig.controller.addPlugin(plugin("aaaa", "A"), to: .master))
        rig.controller.applySlotStatus(slotID: id, status: AUSlotStatus(failure: "render error", latencyFrames: 0))
        #expect(rig.controller.slotFailures[id] == "render error")
        rig.controller.retry(slotID: id)
        #expect(rig.renderer.retries == [id])
    }

    @Test("opening an unknown slot does nothing")
    func openUnknown() async {
        let rig = Rig()
        await rig.controller.openEditor(slotID: UUID(), in: .master, ownerName: "Master")
        #expect(rig.factory.opened.isEmpty)
        #expect(rig.presenter.presented.isEmpty)
    }

    @Test("a failed open records the error and leaves the slot in place")
    func openFails() async throws {
        let rig = Rig()
        rig.factory.error = AUHostError.instantiationTimeout
        let id = try #require(rig.controller.addPlugin(plugin("aaaa", "A"), to: .master))
        await rig.controller.openEditor(slotID: id, in: .master, ownerName: "Master")
        #expect(rig.controller.editorErrors[id] == "The plugin did not respond")
        #expect(rig.controller.openEditorIDs.isEmpty)
        #expect(rig.presenter.presented.isEmpty)
        #expect(rig.controller.slots(for: .master).count == 1)
        // A retry clears the error.
        rig.factory.error = nil
        await rig.controller.openEditor(slotID: id, in: .master, ownerName: "Master")
        #expect(rig.controller.editorErrors[id] == nil)
        #expect(rig.controller.openEditorIDs == [id])
    }

    @Test("closing the window saves the plugin state to the slot and releases the plugin")
    func closeSaves() async throws {
        let rig = Rig()
        let id = try #require(rig.controller.addPlugin(plugin("aaaa", "A"), to: .master))
        await rig.controller.openEditor(slotID: id, in: .master, ownerName: "Master")
        let session = try #require(rig.factory.sessions[id])
        session.state = Data([9, 9, 9])
        rig.controller.closeEditor(slotID: id)
        await rig.controller.waitForPendingSaves()
        #expect(rig.controller.slot(id, in: .master)?.fullState == Data([9, 9, 9]))
        #expect(session.closed)
        #expect(rig.controller.openEditorIDs.isEmpty)
        // Closing again is harmless.
        rig.controller.closeEditor(slotID: id)
    }

    @Test("removing the slot closes its window without saving")
    func removeCloses() async throws {
        let rig = Rig()
        let id = try #require(rig.controller.addPlugin(plugin("aaaa", "A"), to: .master))
        await rig.controller.openEditor(slotID: id, in: .master, ownerName: "Master")
        let session = try #require(rig.factory.sessions[id])
        rig.controller.removeSlot(id, from: .master)
        await rig.controller.waitForPendingSaves()
        #expect(rig.presenter.dismissed == [id])
        #expect(session.closed)
        #expect(session.saveCalls == 0)
        #expect(rig.controller.openEditorIDs.isEmpty)
        #expect(rig.controller.slots(for: .master).isEmpty)
    }

    @Test("a slot removed while its plugin is loading never shows a window")
    func removedWhileLoading() async throws {
        let rig = Rig()
        rig.factory.gate = true
        let id = try #require(rig.controller.addPlugin(plugin("aaaa", "A"), to: .master))
        let task = Task { await rig.controller.openEditor(slotID: id, in: .master, ownerName: "Master") }
        while !rig.factory.isWaiting { await Task.yield() }
        rig.controller.removeSlot(id, from: .master)
        rig.factory.release()
        await task.value
        #expect(rig.presenter.presented.isEmpty)
        #expect(rig.factory.sessions[id]?.closed == true)
        #expect(rig.controller.openEditorIDs.isEmpty)
    }

    @Test("a second open while the first is still loading is ignored")
    func openWhileLoading() async throws {
        let rig = Rig()
        rig.factory.gate = true
        let id = try #require(rig.controller.addPlugin(plugin("aaaa", "A"), to: .master))
        let first = Task { await rig.controller.openEditor(slotID: id, in: .master, ownerName: "Master") }
        while !rig.factory.isWaiting { await Task.yield() }
        await rig.controller.openEditor(slotID: id, in: .master, ownerName: "Master")
        rig.factory.release()
        await first.value
        #expect(rig.factory.opened.count == 1)
        #expect(rig.presenter.presented.count == 1)
    }

    @Test("state is saved on the timer while a window is open and the timer stops after close")
    func debouncedSave() async throws {
        let rig = Rig()
        let id = try #require(rig.controller.addPlugin(plugin("aaaa", "A"), to: .master))
        await rig.controller.openEditor(slotID: id, in: .master, ownerName: "Master")
        let session = try #require(rig.factory.sessions[id])

        rig.clock.advance(by: EffectsController.saveInterval - 1)
        await rig.controller.waitForPendingSaves()
        #expect(session.saveCalls == 0)

        session.state = Data([7])
        rig.clock.advance(by: 1)
        await rig.controller.waitForPendingSaves()
        #expect(session.saveCalls == 1)
        #expect(rig.controller.slot(id, in: .master)?.fullState == Data([7]))

        // The timer re-arms while the window stays open.
        session.state = Data([8])
        rig.clock.advance(by: EffectsController.saveInterval)
        await rig.controller.waitForPendingSaves()
        #expect(session.saveCalls == 2)
        #expect(rig.controller.slot(id, in: .master)?.fullState == Data([8]))

        rig.controller.closeEditor(slotID: id)
        await rig.controller.waitForPendingSaves()
        let calls = session.saveCalls
        rig.clock.advance(by: EffectsController.saveInterval * 10)
        await rig.controller.waitForPendingSaves()
        #expect(session.saveCalls == calls)
    }

    @Test("an unchanged state does not touch the renderer")
    func unchangedState() async throws {
        let rig = Rig()
        let id = try #require(rig.controller.addPlugin(plugin("aaaa", "A"), to: .master))
        await rig.controller.openEditor(slotID: id, in: .master, ownerName: "Master")
        rig.clock.advance(by: EffectsController.saveInterval)
        await rig.controller.waitForPendingSaves()
        let count = rig.renderer.chains.count
        rig.clock.advance(by: EffectsController.saveInterval)
        await rig.controller.waitForPendingSaves()
        #expect(rig.renderer.chains.count == count)
    }

    @Test("a failing plugin state call keeps the old state and does not crash")
    func saveFails() async throws {
        let rig = Rig()
        let id = try #require(rig.controller.addPlugin(plugin("aaaa", "A"), to: .master))
        await rig.controller.openEditor(slotID: id, in: .master, ownerName: "Master")
        let session = try #require(rig.factory.sessions[id])
        session.failSave = true
        rig.controller.closeEditor(slotID: id)
        await rig.controller.waitForPendingSaves()
        #expect(rig.controller.slot(id, in: .master)?.fullState == nil)
        #expect(session.closed)
    }

    @Test("saveAllOpenEditors writes every open plugin")
    func saveAll() async throws {
        let rig = Rig()
        let a = try #require(rig.controller.addPlugin(plugin("aaaa", "A"), to: .master))
        let b = try #require(rig.controller.addPlugin(plugin("bbbb", "B"), to: .device("d")))
        await rig.controller.openEditor(slotID: a, in: .master, ownerName: "Master")
        await rig.controller.openEditor(slotID: b, in: .device("d"), ownerName: "Speaker")
        rig.factory.sessions[a]?.state = Data([1, 1])
        rig.factory.sessions[b]?.state = Data([2, 2])
        await rig.controller.saveAllOpenEditors()
        #expect(rig.controller.slot(a, in: .master)?.fullState == Data([1, 1]))
        #expect(rig.controller.slot(b, in: .device("d"))?.fullState == Data([2, 2]))
    }

    @Test("the quit path saves an open editor without a timer tick or a run loop")
    func saveAtQuit() async throws {
        let rig = Rig()
        let id = try #require(rig.controller.addPlugin(plugin("aaaa", "A"), to: .master))
        await rig.controller.openEditor(slotID: id, in: .master, ownerName: "Master")
        rig.factory.sessions[id]?.state = Data([9, 9])
        rig.controller.saveAllOpenEditorsNow()
        #expect(rig.controller.slot(id, in: .master)?.fullState == Data([9, 9]))
    }

    @Test("the quit path also saves an editor whose close-save is still queued")
    func saveAtQuitWhileClosing() async throws {
        let rig = Rig()
        let id = try #require(rig.controller.addPlugin(plugin("aaaa", "A"), to: .master))
        await rig.controller.openEditor(slotID: id, in: .master, ownerName: "Master")
        rig.factory.sessions[id]?.state = Data([7])
        rig.controller.closeEditor(slotID: id)
        rig.controller.saveAllOpenEditorsNow()
        #expect(rig.controller.slot(id, in: .master)?.fullState == Data([7]))
        await rig.controller.waitForPendingSaves()
    }

    @Test("the render instance's latency is not overwritten by the editing instance's")
    func renderLatencyWins() async throws {
        let rig = Rig()
        rig.factory.latency = 240
        let id = try #require(rig.controller.addPlugin(plugin("aaaa", "A"), to: .master))
        rig.controller.applySlotStatus(slotID: id, status: AUSlotStatus(failure: nil, latencyFrames: 441))
        await rig.controller.openEditor(slotID: id, in: .master, ownerName: "Master")
        rig.clock.advance(by: EffectsController.saveInterval)
        await rig.controller.waitForPendingSaves()
        rig.controller.closeEditor(slotID: id)
        await rig.controller.waitForPendingSaves()
        #expect(rig.controller.slot(id, in: .master)?.latencyFrames == 441)
    }

    @Test("without a render status the editing instance's latency is stored")
    func editorLatencyFallback() async throws {
        let rig = Rig()
        rig.factory.latency = 240
        let id = try #require(rig.controller.addPlugin(plugin("aaaa", "A"), to: .master))
        await rig.controller.openEditor(slotID: id, in: .master, ownerName: "Master")
        #expect(rig.controller.slot(id, in: .master)?.latencyFrames == 240)
    }
}

@Suite("EffectsController catalog")
@MainActor
struct EffectsControllerCatalogTests {
    private struct FixedSource: AUComponentSource {
        var records: [AUComponentRecord]
        func components(matching description: AudioComponentDescription) -> [AUComponentRecord] {
            records.filter { $0.description.componentType == description.componentType }
        }
    }

    @Test("refresh fills the plugin list and flags missing plugins")
    func refresh() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BetterTuneFXC-\(UUID().uuidString)")
        let settings = SettingsManager(directory: dir)
        let installed = plugin("aaaa", "Installed")
        var description = installed.id.componentDescription
        description.componentFlags = 2
        let record = AUComponentRecord(description: description, name: "Installed", manufacturerName: "Maker",
                                       versionString: "1", version: 1, isSandboxSafe: true)
        let controller = EffectsController(settings: settings,
                                           catalog: AUComponentCatalog(source: FixedSource(records: [record])),
                                           factory: FakeFactory(), scheduler: ManualEngineScheduler())
        let present = try #require(controller.addPlugin(installed, to: .master))
        let gone = try #require(controller.addPlugin(plugin("gone", "Gone"), to: .master))
        // Nothing is flagged before the scan, so nothing flickers on launch.
        #expect(!controller.isMissing(controller.slot(gone, in: .master)!))
        await controller.refreshCatalog()
        #expect(controller.catalogLoaded)
        #expect(controller.plugins.map(\.name) == ["Installed"])
        #expect(!controller.isMissing(controller.slot(present, in: .master)!))
        #expect(controller.isMissing(controller.slot(gone, in: .master)!))
    }
}

@Suite("EffectsController with a real Apple unit")
@MainActor
struct EffectsControllerAppleUnitTests {
    @Test("AUDelay opens offline, reports a state and keeps it in the slot")
    func realDelay() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BetterTuneFXC-\(UUID().uuidString)")
        let settings = SettingsManager(directory: dir)
        let presenter = RecordingPresenter()
        let controller = EffectsController(settings: settings, scheduler: ManualEngineScheduler())
        controller.presenter = presenter
        var slot = AUSlotState(component: AUComponentID(type: "aufx", subType: "dely", manufacturer: "appl"), name: "AUDelay")
        slot.mode = .inProcess
        settings.setEffectChain([slot], for: .master)
        await controller.openEditor(slotID: slot.id, in: .master, ownerName: "Master")
        #expect(presenter.presented.count == 1)
        controller.closeEditor(slotID: slot.id)
        await controller.waitForPendingSaves()
        let saved = try #require(controller.slot(slot.id, in: .master)?.fullState)
        #expect(!saved.isEmpty)
        #expect(controller.openEditorIDs.isEmpty)
    }
}

// FineTune/Audio/AU/EffectsController.swift
// BetterTune: editing model for Audio Unit effect chains (design 9.1 and 9.4). Owns the
// slot lists shown in the UI, the plugin instances opened for editing and the saving of
// plugin state. The bus engine receives chain changes through `EffectsRendering`.
import AudioToolbox
import Foundation
import Observation

// MARK: - Seams

/// What the render side knows about one slot, for the chain editor.
struct AUSlotStatus: Equatable, Sendable {
    /// Why the slot passes audio dry although it is switched on (fault, load failure), or nil.
    var failure: String?
    /// Latency of the plugin instance that is rendering, in frames (offload block excluded).
    var latencyFrames: Int
}

/// Receives chain changes. The bus engine implements this later; until then the app
/// installs `NoOpEffectsRenderer`.
@MainActor
protocol EffectsRendering: AnyObject {
    func effectsChainDidChange(_ location: EffectsLocation, slots: [AUSlotState])
    func effectsBypassDidChange(_ bypassed: Bool)
    /// A plugin window opened its editing instance. The renderer mirrors the instance's
    /// parameter edits into the render instances of the slot.
    func effectsEditorOpened(slotID: UUID, unit: AUAudioUnit?)
    func effectsEditorClosed(slotID: UUID)
    /// The user's "Try again" on a failed slot: rebuild it from its stored state.
    func effectsRetry(slotID: UUID)
    /// The editing instance's state was saved (timer tick, window close, quit). The renderer
    /// compares it with the render instances and rebuilds a slot whose state differs beyond
    /// the parameters that were mirrored live.
    func effectsEditorStateSaved(slotID: UUID, state: Data)
}

extension EffectsRendering {
    func effectsEditorStateSaved(slotID: UUID, state: Data) {}
    func effectsRetry(slotID: UUID) {}
    func effectsEditorOpened(slotID: UUID, unit: AUAudioUnit?) {}
    func effectsEditorClosed(slotID: UUID) {}
}

@MainActor
final class NoOpEffectsRenderer: EffectsRendering {
    func effectsChainDidChange(_ location: EffectsLocation, slots: [AUSlotState]) {}
    func effectsBypassDidChange(_ bypassed: Bool) {}
}

/// One plugin instance opened for editing (not for rendering).
@MainActor
protocol EffectsEditingSession: AnyObject {
    var latencyFrames: Int { get }
    /// The unit whose view is shown. Nil for fakes.
    var audioUnit: AUAudioUnit? { get }
    func saveState() async throws -> Data
    /// Blocking variant for the quit path, where no run loop is left to finish an async save.
    /// Nil when the state cannot be read within `timeout` seconds (an out-of-process plugin
    /// whose service hangs must not hang the quit).
    func saveStateNow(timeout: TimeInterval) -> Data?
    func close()
}

extension EffectsEditingSession {
    func saveStateNow(timeout: TimeInterval) -> Data? { nil }
}

/// Carries a blocking save's result back from the helper queue.
private final class SaveBox: @unchecked Sendable {
    var data: Data?
}

@MainActor
protocol EffectsSessionFactory: AnyObject {
    func open(slot: AUSlotState) async throws -> any EffectsEditingSession
}

/// Shows and hides the plugin window. Production: `PluginWindowController`.
@MainActor
protocol EffectsEditorPresenting: AnyObject {
    func present(session: any EffectsEditingSession, slotID: UUID, title: String, frameName: String)
    func dismiss(slotID: UUID)
}

// MARK: - Production session

@MainActor
final class AUHostEditingSession: EffectsEditingSession {
    private let host: AUHost
    init(host: AUHost) { self.host = host }

    var latencyFrames: Int { host.latencyFrames }
    var audioUnit: AUAudioUnit? { host.audioUnit }

    func saveState() async throws -> Data {
        try await host.saveState(timeout: 3)
    }

    func saveStateNow(timeout: TimeInterval) -> Data? {
        let host = self.host
        let box = SaveBox()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            box.data = try? host.saveState()
            done.signal()
        }
        // A late result is dropped: the box is only read after a successful wait.
        return done.wait(timeout: .now() + max(0.01, timeout)) == .success ? box.data : nil
    }

    func close() { host.deallocate() }
}

@MainActor
final class AUHostSessionFactory: EffectsSessionFactory {
    private let quarantine: AUQuarantine?
    private let catalog: AUComponentCatalog

    init(quarantine: AUQuarantine?, catalog: AUComponentCatalog = AUComponentCatalog()) {
        self.quarantine = quarantine
        self.catalog = catalog
    }

    func open(slot: AUSlotState) async throws -> any EffectsEditingSession {
        let info = catalog.info(for: slot.component)
        let host = try await AUHost.instantiate(component: slot.component, mode: slot.mode,
                                                info: info, quarantine: quarantine)
        // Allocation is what makes the latency figure meaningful. Nothing is rendered.
        try? host.allocate(sampleRate: 48_000, maxFrames: 4096)
        if let state = slot.fullState { try? host.restoreState(state) }
        return AUHostEditingSession(host: host)
    }
}

// MARK: - Controller

@MainActor
@Observable
final class EffectsController {
    /// Seconds between automatic state saves while a plugin window is open.
    static let saveInterval: TimeInterval = 5

    /// Installed effect plugins, filled by `refreshCatalog()`.
    private(set) var plugins: [AUPluginInfo] = []
    private(set) var catalogLoaded = false
    /// Per-slot failure shown in the chain editor ("could not open", "quarantined").
    private(set) var editorErrors: [UUID: String] = [:]
    /// Slots that run as passthrough because the plugin faulted or could not load (badge text).
    private(set) var slotFailures: [UUID: String] = [:]
    /// One quiet line about plugins that were quarantined (at launch or after repeated faults).
    private(set) var quarantineNotice: String?
    /// Why effects are off for now although they are configured (ladder level L3), or nil.
    private(set) var effectsSuspendedReason: String?
    /// Bumped on every change so views refresh even for same-count edits.
    private(set) var revision = 0

    @ObservationIgnored private let settings: SettingsManager
    @ObservationIgnored private let catalog: AUComponentCatalog
    @ObservationIgnored let quarantine: AUQuarantine?
    @ObservationIgnored private let factory: any EffectsSessionFactory
    @ObservationIgnored private let scheduler: any EngineScheduling
    @ObservationIgnored var renderer: any EffectsRendering
    @ObservationIgnored weak var presenter: (any EffectsEditorPresenting)?

    private struct OpenEditor {
        let session: any EffectsEditingSession
        let location: EffectsLocation
    }
    @ObservationIgnored private var editors: [UUID: OpenEditor] = [:]
    /// Editors whose window closed but whose state save has not finished yet.
    @ObservationIgnored private var closing: [UUID: OpenEditor] = [:]
    /// Latency of the live render instance per slot. It wins over the editing instance's figure,
    /// which is measured at 48 kHz and not at the bus rate.
    @ObservationIgnored private var renderLatency: [UUID: Int] = [:]
    @ObservationIgnored private var opening: Set<UUID> = []
    @ObservationIgnored private var timer: EngineScheduledWork?
    @ObservationIgnored private var saveTask: Task<Void, Never>?

    init(settings: SettingsManager,
         catalog: AUComponentCatalog = AUComponentCatalog(),
         quarantine: AUQuarantine? = nil,
         factory: (any EffectsSessionFactory)? = nil,
         scheduler: any EngineScheduling = TaskEngineScheduler(),
         renderer: any EffectsRendering = NoOpEffectsRenderer()) {
        self.settings = settings
        self.catalog = catalog
        self.quarantine = quarantine
        self.factory = factory ?? AUHostSessionFactory(quarantine: quarantine, catalog: catalog)
        self.scheduler = scheduler
        self.renderer = renderer
    }

    // MARK: Catalog

    func refreshCatalog() async {
        let catalog = self.catalog
        let found = await Task.detached(priority: .userInitiated) { catalog.scan() }.value
        plugins = found
        catalogLoaded = true
        revision += 1
    }

    /// Reason a plugin cannot be added, or nil when it is usable.
    func disabledReason(for component: AUComponentID) -> String? {
        guard let record = quarantine?.quarantinedRecords.first(where: { $0.component == component }) else { return nil }
        return record.reason
    }

    /// True when the catalog has been scanned and does not contain the slot's plugin.
    func isMissing(_ slot: AUSlotState) -> Bool {
        catalogLoaded && !plugins.contains { $0.id == slot.component }
    }

    // MARK: Render-side status

    /// The renderer reports a slot's state: badge reason and the latency of the live instance.
    /// A latency that differs from the stored value is saved, so the chain editor shows the
    /// real figure without a plugin window having been opened.
    func applySlotStatus(slotID: UUID, status: AUSlotStatus?) {
        let failure = status?.failure
        renderLatency[slotID] = status?.latencyFrames
        if slotFailures[slotID] != failure {
            slotFailures[slotID] = failure
            revision += 1
        }
        guard let status else { return }
        for (location, slots) in settings.allEffectChains {
            guard let slot = slots.first(where: { $0.id == slotID }) else { continue }
            if slot.latencyFrames != status.latencyFrames {
                mutate(slotID, in: location) { $0.latencyFrames = max(0, status.latencyFrames) }
            }
            return
        }
    }

    /// "Try again" on a failed slot's badge: the render side re-instantiates it.
    func retry(slotID: UUID) {
        renderer.effectsRetry(slotID: slotID)
    }

    /// Words a quiet notice about quarantined plugins (names come from the saved chains).
    func noteQuarantined(_ components: [AUComponentID], reason: String? = nil) {
        guard !components.isEmpty else { return }
        let known = settings.allEffectChains.values.joined()
        let names = components.map { id in
            known.first { $0.component == id }.map { $0.name.isEmpty ? id.fourCCString : $0.name } ?? id.fourCCString
        }
        let list = names.joined(separator: ", ")
        let text = reason.map { String(localized: "\(list) was turned off: \($0)") }
            ?? String(localized: "\(list) was turned off because BetterTune quit while using it")
        guard quarantineNotice != text else { return }   // one crash, one notice
        quarantineNotice = text
        revision += 1
    }

    /// The bus runs without Audio Unit chains (degradation ladder L3); chains come back by
    /// themselves when the bus recovers.
    func setEffectsSuspended(reason: String?) {
        guard effectsSuspendedReason != reason else { return }
        effectsSuspendedReason = reason
        revision += 1
    }

    func dismissQuarantineNotice() {
        guard quarantineNotice != nil else { return }
        quarantineNotice = nil
        revision += 1
    }

    // MARK: Reading

    func slots(for location: EffectsLocation) -> [AUSlotState] {
        _ = revision
        return settings.effectChain(for: location)
    }

    func slot(_ id: UUID, in location: EffectsLocation) -> AUSlotState? {
        slots(for: location).first { $0.id == id }
    }

    /// Total latency of the chain, bypassed slots included (design 6.4).
    func chainLatencyFrames(for location: EffectsLocation) -> Int {
        slots(for: location).reduce(0) { $0 + $1.latencyFrames }
    }

    var effectsBypassed: Bool { _ = revision; return settings.effectsBypassed }

    func setEffectsBypassed(_ bypassed: Bool) {
        guard settings.effectsBypassed != bypassed else { return }
        settings.setEffectsBypassed(bypassed)
        revision += 1
        renderer.effectsBypassDidChange(bypassed)
    }

    // MARK: Editing the chain

    @discardableResult
    func addPlugin(_ info: AUPluginInfo, to location: EffectsLocation, at index: Int? = nil) -> UUID? {
        guard disabledReason(for: info.id) == nil else { return nil }
        var list = settings.effectChain(for: location)
        // A longer chain would be cut back to the limit when settings load again.
        guard list.count < AUChainState.maxSlots else { return nil }
        let slot = AUSlotState(info: info)
        list.insert(slot, at: min(max(index ?? list.count, 0), list.count))
        commit(list, for: location)
        return slot.id
    }

    func removeSlot(_ id: UUID, from location: EffectsLocation) {
        var list = settings.effectChain(for: location)
        guard let index = list.firstIndex(where: { $0.id == id }) else { return }
        list.remove(at: index)
        closeEditor(slotID: id, saveFirst: false)
        editorErrors[id] = nil
        commit(list, for: location)
    }

    /// Moves a slot so that it ends up at `destination` (an index in the list after removal).
    func moveSlot(_ id: UUID, to destination: Int, in location: EffectsLocation) {
        var list = settings.effectChain(for: location)
        guard let from = list.firstIndex(where: { $0.id == id }) else { return }
        let slot = list.remove(at: from)
        let target = min(max(destination, 0), list.count)
        list.insert(slot, at: target)
        guard target != from else { return }
        commit(list, for: location)
    }

    /// Drag and drop: puts the dragged slot where the target slot is.
    func moveSlot(_ id: UUID, onto targetID: UUID, in location: EffectsLocation) {
        let list = settings.effectChain(for: location)
        guard id != targetID, let to = list.firstIndex(where: { $0.id == targetID }) else { return }
        moveSlot(id, to: to, in: location)
    }

    func setBypassed(_ bypassed: Bool, slotID: UUID, in location: EffectsLocation) {
        mutate(slotID, in: location) { $0.isBypassed = bypassed }
    }

    func rename(_ slotID: UUID, to name: String, in location: EffectsLocation) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        mutate(slotID, in: location) { $0.name = trimmed }
    }

    private func mutate(_ id: UUID, in location: EffectsLocation, _ change: (inout AUSlotState) -> Void) {
        var list = settings.effectChain(for: location)
        guard let index = list.firstIndex(where: { $0.id == id }) else { return }
        let before = list[index]
        change(&list[index])
        guard list[index] != before else { return }
        commit(list, for: location)
    }

    private func commit(_ list: [AUSlotState], for location: EffectsLocation) {
        settings.setEffectChain(list, for: location)
        revision += 1
        renderer.effectsChainDidChange(location, slots: list)
    }

    // MARK: Plugin editors

    var openEditorIDs: Set<UUID> { Set(editors.keys) }

    /// Editing instances of the open plugin windows, by slot.
    var openEditorUnits: [UUID: AUAudioUnit] {
        editors.compactMapValues { $0.session.audioUnit }
    }

    /// Instantiates the plugin and asks the presenter for a window. A second call for a
    /// slot that is already open or opening does nothing.
    func openEditor(slotID: UUID, in location: EffectsLocation, ownerName: String) async {
        guard let slot = slot(slotID, in: location),
              editors[slotID] == nil, !opening.contains(slotID) else { return }
        opening.insert(slotID)
        defer { opening.remove(slotID) }
        editorErrors[slotID] = nil
        do {
            let session = try await factory.open(slot: slot)
            // The slot can be removed while the plugin loads.
            guard self.slot(slotID, in: location) != nil else {
                session.close()
                return
            }
            editors[slotID] = OpenEditor(session: session, location: location)
            let latency = session.latencyFrames
            if renderLatency[slotID] == nil, latency != slot.latencyFrames {
                mutate(slotID, in: location) { $0.latencyFrames = max(0, latency) }
            }
            renderer.effectsEditorOpened(slotID: slotID, unit: session.audioUnit)
            presenter?.present(session: session, slotID: slotID,
                               title: "\(slot.name) \u{2014} \(ownerName)",
                               frameName: "BetterTune.Plugin.\(slot.component.fourCCString)")
            scheduleSave()
        } catch {
            editorErrors[slotID] = Self.message(for: error)
            revision += 1
        }
    }

    /// Called when the plugin window closed (or the slot was removed). Saves the state
    /// unless `saveFirst` is false, then releases the plugin.
    func closeEditor(slotID: UUID, saveFirst: Bool = true) {
        guard let editor = editors.removeValue(forKey: slotID) else { return }
        renderer.effectsEditorClosed(slotID: slotID)
        presenter?.dismiss(slotID: slotID)
        if editors.isEmpty { timer?.cancel(); timer = nil }
        let session = editor.session
        guard saveFirst else { session.close(); return }
        let location = editor.location
        let previous = saveTask
        closing[slotID] = editor
        saveTask = Task { @MainActor [weak self] in
            await previous?.value
            await self?.store(session: session, slotID: slotID, location: location)
            self?.closing[slotID] = nil
            session.close()
        }
    }

    /// True when another slot still fits in the chain.
    func canAddPlugin(to location: EffectsLocation) -> Bool {
        settings.effectChain(for: location).count < AUChainState.maxSlots
    }

    /// Closes the windows of slots that no longer exist, for example after settings were
    /// reset behind the controller's back.
    func closeEditorsWithoutSlots() {
        for (slotID, editor) in editors where slot(slotID, in: editor.location) == nil {
            closeEditor(slotID: slotID, saveFirst: false)
            editorErrors[slotID] = nil
        }
        revision += 1
    }

    /// Saves every open plugin's state now. Used at quit and by the timer.
    func saveAllOpenEditors() async {
        let open = editors
        for (slotID, editor) in open {
            await store(session: editor.session, slotID: slotID, location: editor.location)
        }
    }

    /// Quit path: saves every open or still-closing plugin without awaiting anything, because
    /// the run loop is gone by the time the app terminates. Call it while the instances live.
    ///
    /// Bounded: all saves together take at most `timeout` seconds, so a plugin whose state call
    /// hangs cannot hold the quit. The caller flushes the settings right after.
    func saveAllOpenEditorsNow(timeout: TimeInterval = 0.3) {
        var all = closing
        for (slotID, editor) in editors { all[slotID] = editor }
        let deadline = Date().addingTimeInterval(timeout)
        for (slotID, editor) in all {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0.005, let data = editor.session.saveStateNow(timeout: remaining) else { continue }
            applySavedState(data, latency: editor.session.latencyFrames, slotID: slotID, location: editor.location)
        }
    }

    /// Waits for saves started by `closeEditor` and the timer.
    func waitForPendingSaves() async {
        await saveTask?.value
    }

    private func store(session: any EffectsEditingSession, slotID: UUID, location: EffectsLocation) async {
        guard let data = try? await session.saveState() else { return }
        applySavedState(data, latency: session.latencyFrames, slotID: slotID, location: location)
    }

    private func applySavedState(_ data: Data, latency: Int, slotID: UUID, location: EffectsLocation) {
        let keepLatency = renderLatency[slotID] != nil
        if slot(slotID, in: location)?.fullState != data {
            renderer.effectsEditorStateSaved(slotID: slotID, state: data)
        }
        // The slot may be gone or the state unchanged by now.
        mutate(slotID, in: location) {
            $0.fullState = data
            if !keepLatency { $0.latencyFrames = max(0, latency) }
        }
    }

    private func scheduleSave() {
        guard timer == nil, !editors.isEmpty else { return }
        timer = scheduler.schedule(after: Self.saveInterval) { [weak self] in
            guard let self else { return }
            self.timer = nil
            let previous = self.saveTask
            self.saveTask = Task { @MainActor [weak self] in
                await previous?.value
                await self?.saveAllOpenEditors()
            }
            self.scheduleSave()
        }
    }

    private static func message(for error: Error) -> String {
        if let host = error as? AUHostError {
            switch host {
            case .quarantined: return String(localized: "Quarantined after a crash")
            case .instantiationTimeout: return String(localized: "The plugin did not respond")
            default: return host.description
            }
        }
        return error.localizedDescription
    }
}

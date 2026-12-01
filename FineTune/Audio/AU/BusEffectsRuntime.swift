// FineTune/Audio/AU/BusEffectsRuntime.swift
// BetterTune: connects the persisted Audio Unit chains to the render path of the mix-bus
// engine (design 9.3, 9.7, S10, S11).
//
// The runtime is the only owner of render instances. For every bus core it builds one
// `AUChain` per place (app strip, device lane, master), fills it from the descriptors in
// `BusParamStore` and attaches it to the strip, lane or master. Plugin windows keep their own
// editing instance (`EffectsController`); parameter edits are mirrored into every render
// instance of the slot (design 9.7 item 3), so a window never has to re-bind after a rebuild.
//
// Rule for state that is not a parameter (presets, internal data): whenever the editing
// instance's `fullState` is saved (timer tick, window close, quit) and differs from the last one
// seen, the runtime reads each render instance's own `fullState`. Parameters were mirrored live,
// so the two agree unless something beyond them changed. If they differ, the slot is replaced:
// the old instance fades to dry (10 ms bypass fade), a new one is built from the saved state,
// then it takes the old one's place and fades in (10 ms). Latency and PDC are refreshed after
// the swap. The check runs once per distinct editor state, so a plugin whose state never
// compares equal cannot cause a rebuild loop.
import AudioToolbox
import Foundation
import os

// MARK: - Seams

/// What `BusController` asks of the effects layer. All calls are on the main actor.
@MainActor
protocol BusCoreChainProviding: AnyObject {
    /// A new generation's core exists and is not rendering yet. Attach its chains, then call
    /// `completion` exactly once (it may be called before this returns).
    /// `workgroup` is the generation's aggregate IO workgroup, which offloaded plugins' workers
    /// join (a rebuild brings a new aggregate and so a new workgroup).
    /// `chainsEnabled` is false at degradation level L3: the core is built without chains.
    func prepare(core: BusCore, key: BusKey, workgroup: IOWorkgroup?, chainsEnabled: Bool,
                 completion: @escaping @MainActor () -> Void)
    /// L3 begins or ends for a bus: its cores drop their chains' wet path (or take it back).
    func setChainsEnabled(_ enabled: Bool, core: BusCore)
    /// The strips of a live core were rebound to other apps (`BusCore.relabel`).
    func coreDidRelabel(_ core: BusCore)
    /// The core's IO proc was started: from here on its plugins render.
    func coreDidStartRendering(_ core: BusCore)
    /// The generation is discarded; drop the bookkeeping for its core.
    func release(core: BusCore)
}

extension BusCoreChainProviding {
    func setChainsEnabled(_ enabled: Bool, core: BusCore) {}
    func coreDidStartRendering(_ core: BusCore) {}
}

/// Builds one render slot. Never throws: a plugin that cannot be loaded becomes a placeholder
/// that passes audio through, delayed by the latency it last reported (design 9.7 item 6).
nonisolated protocol AUSlotBuilding: Sendable {
    /// - Parameters:
    ///   - cycleFrames: the IO cycle, which an offloaded plugin adds as its one block of latency.
    ///   - spare: a warm instance of the same plugin (instantiated, not allocated), if one is ready.
    func build(state: AUSlotState, sampleRate: Double, maxFrames: Int, cycleFrames: Int, settled: Bool,
               spare: AUHost?) async -> AUSlotBuildResult
    /// Same, for a slot built for the aggregate whose IO workgroup is `workgroup`; an offloaded
    /// plugin's worker joins it. The runtime always calls this form.
    func build(state: AUSlotState, sampleRate: Double, maxFrames: Int, cycleFrames: Int, settled: Bool,
               spare: AUHost?, workgroup: IOWorkgroup?) async -> AUSlotBuildResult
    /// A warm instance for the next rebuild, or nil when the plugin is not worth keeping warm
    /// (out of process, third party).
    func makeSpare(for state: AUSlotState) async -> AUHost?
}

extension AUSlotBuilding {
    func makeSpare(for state: AUSlotState) async -> AUHost? { nil }
    /// Builders that ignore the IO workgroup (fakes) keep the six-argument form.
    func build(state: AUSlotState, sampleRate: Double, maxFrames: Int, cycleFrames: Int, settled: Bool,
               spare: AUHost?, workgroup: IOWorkgroup?) async -> AUSlotBuildResult {
        await build(state: state, sampleRate: sampleRate, maxFrames: maxFrames, cycleFrames: cycleFrames,
                    settled: settled, spare: spare)
    }
}

nonisolated struct AUSlotBuildResult: Sendable {
    var slot: AUChainSlot
    /// Why the slot is a placeholder, nil when the plugin is running.
    var failure: String?
}

/// Production builder: instantiate, restore state, allocate, wrap. Runs off the main actor.
/// Out-of-process and third-party plugins render on a worker thread (`bus.offloadAU`, design
/// 9.6): the IO proc never waits for them. Apple units stay inline.
nonisolated struct AUHostSlotBuilder: AUSlotBuilding {
    let quarantine: AUQuarantine?
    let catalog: AUComponentCatalog
    /// `bus.offloadAU`: offload out-of-process and untrusted plugins.
    let offloads: Bool
    let workgroup: @Sendable () -> IOWorkgroup?

    init(quarantine: AUQuarantine?, catalog: AUComponentCatalog = AUComponentCatalog(), offloads: Bool = true,
         workgroup: @escaping @Sendable () -> IOWorkgroup? = { nil }) {
        self.quarantine = quarantine
        self.catalog = catalog
        self.offloads = offloads
        self.workgroup = workgroup
    }

    func build(state: AUSlotState, sampleRate: Double, maxFrames: Int, cycleFrames: Int, settled: Bool,
               spare: AUHost?) async -> AUSlotBuildResult {
        await build(state: state, sampleRate: sampleRate, maxFrames: maxFrames, cycleFrames: cycleFrames,
                    settled: settled, spare: spare, workgroup: nil)
    }

    /// `ioWorkgroup` is the IO workgroup of the aggregate the slot is built for; it wins over
    /// the builder-wide fallback closure.
    func build(state: AUSlotState, sampleRate: Double, maxFrames: Int, cycleFrames: Int, settled: Bool,
               spare: AUHost?, workgroup ioWorkgroup: IOWorkgroup?) async -> AUSlotBuildResult {
        do {
            let host: AUHost
            if let spare, spare.componentID == state.component {
                host = spare
            } else {
                let info = catalog.info(for: state.component)
                host = try await AUHost.instantiate(component: state.component, mode: state.mode,
                                                    info: info, quarantine: quarantine)
            }
            // State before allocation (design 9.4); a rejected state leaves the defaults.
            if let data = state.fullState { try? host.restoreState(data) }
            try host.allocate(sampleRate: sampleRate, maxFrames: maxFrames)
            let offload = offloads && (host.loadedMode == .outOfProcess || !state.component.isAppleBuiltIn)
            let slot = try AUChainSlot(host: host, state: state, startSettled: settled,
                                       offloadFrames: offload ? cycleFrames : nil, workgroup: offload ? (ioWorkgroup ?? workgroup()) : nil)
            return AUSlotBuildResult(slot: slot, failure: nil)
        } catch {
            let reason = (error as? AUHostError)?.description ?? error.localizedDescription
            return AUSlotBuildResult(
                slot: AUChainSlot(placeholder: state, sampleRate: sampleRate, maxFrames: maxFrames),
                failure: reason)
        }
    }

    func makeSpare(for state: AUSlotState) async -> AUHost? {
        guard state.component.isAppleBuiltIn, state.mode != .outOfProcess else { return nil }
        return try? await AUHost.instantiate(component: state.component, mode: .inProcess, quarantine: nil)
    }
}

// MARK: - Runtime

@MainActor
final class BusEffectsRuntime: BusCoreChainProviding {
    /// A generation waits at most this long for its plugins before it starts without them.
    static let prepareTimeout: TimeInterval = 4

    /// Design 9.6 item 4 and S11: a plugin that faulted `crashLoopFaults` times within
    /// `crashLoopWindow` seconds is quarantined.
    static let crashLoopFaults = 3
    static let crashLoopWindow: TimeInterval = 600
    /// One automatic re-instantiation this long after a fault (design 9.6 item 1).
    static let reinstantiateDelay: TimeInterval = 3
    static let healthInterval: TimeInterval = 0.5
    /// Warm spares kept at most (memory), in-process Apple units only.
    static let maxSpares = 8

    private let store: BusParamStore
    private let scheduler: any EngineScheduling
    private let now: () -> TimeInterval
    private(set) var builder: any AUSlotBuilding
    /// The IO cycle an offloaded plugin adds as its pipeline block.
    var cycleFrames = 512
    /// Crash-loop quarantine target; nil keeps the count without acting.
    var quarantine: AUQuarantine?
    /// Slot status for the chain editor (badge reason, live latency).
    var onStatus: ((UUID, AUSlotStatus?) -> Void)?
    /// A plugin was quarantined after repeated faults.
    var onQuarantined: ((AUComponentID, String) -> Void)?
    /// Performance mode and "Bypass All Effects": every slot passes audio dry (latency kept).
    private(set) var bypassAll = false

    /// Why a slot runs as a placeholder, by slot id.
    private(set) var failures: [UUID: String] = [:]
    private(set) var isShutDown = false

    private final class Binding {
        let chain: AUChain
        /// Strip identity the chain was built for (strips only); a relabel replaces the chain.
        var identity: BusAppIdentity?
        init(chain: AUChain, identity: BusAppIdentity? = nil) { self.chain = chain; self.identity = identity }
    }

    private enum Place: Hashable {
        case master
        case strip(ObjectIdentifier)
        case lane(String)
    }

    private final class Entry {
        weak var core: BusCore?
        let key: BusKey
        var bindings: [Place: Binding] = [:]
        var building: Set<UUID> = []
        var preparing = true
        /// The core's IO proc runs: the crash-attribution record may start its clean-render clock.
        var rendering = false
        /// False while the bus runs at degradation level L3: no chains are built or heard.
        var chainsEnabled = true
        var pending = 0
        var completion: (@MainActor () -> Void)?
        var timeout: EngineScheduledWork?
        /// IO workgroup of the core's aggregate, handed to offloaded slots built for it.
        var workgroup: IOWorkgroup?
        init(core: BusCore, key: BusKey) { self.core = core; self.key = key }
    }

    private var entries: [ObjectIdentifier: Entry] = [:]

    private struct EditorMirror {
        let unit: AUAudioUnit
        let token: AUParameterObserverToken?
    }
    private var editors: [UUID: EditorMirror] = [:]

    private var spares: [UUID: AUHost] = [:]
    private var spareBuilding: Set<UUID> = []
    private var desiredIDs: Set<UUID> = []
    private var statuses: [UUID: AUSlotStatus] = [:]
    private var faultTimes: [AUComponentID: [TimeInterval]] = [:]
    private var reinstantiated: Set<UUID> = []
    private var healthWork: EngineScheduledWork?
    private var healthPasses = 0
    /// Last editor state looked at, per slot (the divergence check runs once per distinct state).
    private var lastEditorState: [UUID: Data] = [:]
    /// Saved states that no render instance could be compared with yet (chains suspended at L3);
    /// replayed when chains run again.
    private var pendingEditorState: [UUID: Data] = [:]
    /// States whose comparison is still running (the same state is not read twice meanwhile).
    private var comparingEditorState: [UUID: Data] = [:]
    /// Slots that are being swapped for a fresh instance (their bypass flag belongs to the swap).
    private var replacing: Set<UUID> = []
    /// Time of the last crash-loop count per component, so one crash counts once across cores.
    private var lastCounted: [AUComponentID: TimeInterval] = [:]
    private var notified: Set<AUComponentID> = []
    private var suspendedReason: String?
    /// Reads a render instance's `fullState` (a seam for tests).
    var readRenderState: (AUChainSlot) async -> Data? = { slot in try? await slot.host?.saveState(timeout: 2) }
    /// Degradation level L3 is active for some bus: the reason, or nil when chains run.
    var onSuspended: ((String?) -> Void)?

    init(store: BusParamStore, scheduler: any EngineScheduling, builder: any AUSlotBuilding,
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.store = store
        self.scheduler = scheduler
        self.builder = builder
        self.now = now
    }

    /// Crashes of a component inside the crash-loop window (each crash counted once).
    func recentFaultCount(for component: AUComponentID) -> Int { faultTimes[component]?.count ?? 0 }

    /// Warm spares waiting for the next rebuild.
    var spareCount: Int { spares.count }

    /// Switches the plugin loader (production: quarantine-aware `AUHostSlotBuilder`).
    func setBuilder(_ builder: any AUSlotBuilding) { self.builder = builder }

    // MARK: Reading

    /// Cores that currently hold chains.
    var coreCount: Int { entries.values.filter { $0.core != nil }.count }

    /// Plugins that are loading right now (all cores).
    var pendingBuildCount: Int { entries.values.reduce(0) { $0 + $1.building.count } }

    /// Every render slot built for `slotID`, one per core and place.
    func renderSlots(for slotID: UUID) -> [AUChainSlot] {
        entries.values.flatMap { $0.bindings.values.compactMap { $0.chain.slot(id: slotID) } }
    }

    /// The chain attached to a core's master stage, if any.
    func masterChain(of core: BusCore) -> AUChain? { entries[ObjectIdentifier(core)]?.bindings[.master]?.chain }

    // MARK: BusCoreChainProviding

    func prepare(core: BusCore, key: BusKey, workgroup: IOWorkgroup?, chainsEnabled: Bool = true,
                 completion: @escaping @MainActor () -> Void) {
        guard !isShutDown else { completion(); return }
        let entry = Entry(core: core, key: key)
        entry.workgroup = workgroup
        entry.chainsEnabled = chainsEnabled
        entries[ObjectIdentifier(core)] = entry
        updateSuspension()
        scheduleHealth()
        reconcile(entry)
        entry.preparing = false
        guard entry.pending > 0 else { completion(); return }
        entry.completion = completion
        entry.timeout = scheduler.schedule(after: Self.prepareTimeout) { [weak self, weak entry] in
            guard let self, let entry else { return }
            self.finishPrepare(entry)
        }
    }

    func setChainsEnabled(_ enabled: Bool, core: BusCore) {
        guard let entry = entries[ObjectIdentifier(core)], entry.chainsEnabled != enabled else { return }
        entry.chainsEnabled = enabled
        reconcile(entry)
        updateSuspension()
        if enabled, !pendingEditorState.isEmpty {
            let pending = pendingEditorState
            pendingEditorState = [:]
            for (slotID, state) in pending { editorStateSaved(slotID: slotID, state: state) }
        }
    }

    private func updateSuspension() {
        let reason = entries.values.contains { !$0.chainsEnabled && $0.core != nil }
            ? String(localized: "the audio engine is running in a reduced mode after a problem") : nil
        guard reason != suspendedReason else { return }
        suspendedReason = reason
        onSuspended?(reason)
    }

    func coreDidStartRendering(_ core: BusCore) {
        guard let entry = entries[ObjectIdentifier(core)], !entry.rendering else { return }
        entry.rendering = true
        for binding in entry.bindings.values { binding.chain.confirmCleanRendering(after: 3) }
    }

    func coreDidRelabel(_ core: BusCore) {
        guard let entry = entries[ObjectIdentifier(core)] else { return }
        reconcile(entry)
    }

    func release(core: BusCore) {
        guard let entry = entries.removeValue(forKey: ObjectIdentifier(core)) else { return }
        entry.timeout?.cancel()
        entry.completion?()
        entry.completion = nil
        entry.core = nil
        updateSuspension()
    }

    func shutdown() {
        isShutDown = true
        for entry in entries.values {
            entry.timeout?.cancel()
            let done = entry.completion
            entry.completion = nil
            done?()
        }
        entries.removeAll()
        healthWork?.cancel(); healthWork = nil
        spares.removeAll()
        for (_, mirror) in editors { removeObserver(mirror) }
        editors.removeAll()
        // Orderly shutdown: nothing renders any more, so no plugin can be blamed for a later exit.
        quarantine?.endAllOwned()
    }

    // MARK: Changes from the engine

    /// The descriptors in the store changed (chain edits, bypass). Applies them to every core.
    func reconcileAll() {
        guard !isShutDown else { return }
        entries = entries.filter { $0.value.core != nil }
        desiredIDs = []
        for entry in entries.values { reconcile(entry) }
        for id in spares.keys where !desiredIDs.contains(id) { spares[id] = nil }
        for id in statuses.keys where !desiredIDs.contains(id) { statuses[id] = nil; onStatus?(id, nil) }
    }

    func setBypassAll(_ bypass: Bool) {
        guard bypassAll != bypass else { return }
        bypassAll = bypass
        reconcileAll()
    }

    // MARK: Plugin windows

    /// A plugin window opened its editing instance: mirror its parameter edits into the render
    /// instances of the slot.
    func editorOpened(slotID: UUID, unit: AUAudioUnit?) {
        if let old = editors.removeValue(forKey: slotID) { removeObserver(old) }
        guard let unit, let tree = unit.parameterTree else { return }
        let token = tree.token(byAddingParameterObserver: Self.makeObserver { [weak self] address, value in
            self?.mirror(slotID: slotID, address: address, value: value)
        })
        editors[slotID] = EditorMirror(unit: unit, token: token)
    }

    /// The parameter observer runs on an arbitrary queue: it is built outside the main-actor
    /// context and hops to the main actor before touching the runtime.
    nonisolated private static func makeObserver(
        _ forward: @escaping @MainActor @Sendable (AUParameterAddress, AUValue) -> Void
    ) -> AUParameterObserver {
        { address, value in
            DispatchQueue.main.async { MainActor.assumeIsolated { forward(address, value) } }
        }
    }

    func editorClosed(slotID: UUID) {
        if let mirror = editors.removeValue(forKey: slotID) { removeObserver(mirror) }
        // Parameters may have changed the plugin's latency (design 9.5).
        refreshLatencies(ofSlot: slotID)
    }

    private func removeObserver(_ mirror: EditorMirror) {
        if let token = mirror.token { mirror.unit.parameterTree?.removeParameterObserver(token) }
    }

    private func mirror(slotID: UUID, address: AUParameterAddress, value: AUValue) {
        for slot in renderSlots(for: slotID) {
            slot.host?.audioUnit.parameterTree?.parameter(withAddress: address)?.setValue(value, originator: nil)
        }
    }

    /// Copies every parameter of the open editing instance into a freshly built render slot.
    private func mirrorAll(slotID: UUID, into slot: AUChainSlot) {
        guard let source = editors[slotID]?.unit.parameterTree?.allParameters,
              let tree = slot.host?.audioUnit.parameterTree else { return }
        for parameter in source { tree.parameter(withAddress: parameter.address)?.setValue(parameter.value, originator: nil) }
    }

    private func refreshLatencies(ofSlot slotID: UUID) {
        for entry in entries.values {
            guard let core = entry.core else { continue }
            var changed = false
            for binding in entry.bindings.values where binding.chain.slot(id: slotID) != nil {
                binding.chain.refreshLatencies()
                changed = true
            }
            if changed { core.refreshPDC() }
        }
    }

    // MARK: Reconcile

    private func reconcile(_ entry: Entry) {
        guard !isShutDown, let core = entry.core else { return }
        var changed = false

        changed = sync(entry, core: core, place: .master, identity: nil,
                       desired: store.master.auChain.slots, attach: { core.setMasterChain($0) }) || changed
        var strips: [AppStrip] = Array(core.strips)
        if let rest = core.restStrip { strips.append(rest) }
        for strip in strips {
            let identity = strip.identity
            changed = sync(entry, core: core, place: .strip(ObjectIdentifier(strip)), identity: identity,
                           desired: store.app(identity).auChain.slots, attach: { strip.setAUChain($0) }) || changed
        }
        for lane in core.lanes {
            let uid = lane.deviceUID
            changed = sync(entry, core: core, place: .lane(uid), identity: nil,
                           desired: store.lane(uid).auChain.slots, attach: { lane.setAUChain($0) }) || changed
        }
        if changed { core.refreshPDC() }
    }

    /// Brings one place in line with `desired`. Returns true when the chain structure or its
    /// latency changed (the caller then refreshes PDC).
    private func sync(_ entry: Entry, core: BusCore, place: Place, identity: BusAppIdentity?,
                      desired: [AUSlotState], attach: (AUChain?) -> Void) -> Bool {
        var binding = entry.bindings[place]
        var droppedOld = false
        if let existing = binding, existing.identity != identity {
            // The strip now carries another app: its old instances do not belong to it.
            entry.bindings[place] = nil
            binding = nil
            attach(nil)
            // The strip keeps the detached chain until it dies: free its plugin instances now.
            for slot in existing.chain.slots {
                existing.chain.remove(id: slot.id)
                failures[slot.id] = nil
            }
            droppedOld = true
        }
        if binding == nil {
            guard !desired.isEmpty else { return droppedOld }
            let chain = AUChain(sampleRate: core.sampleRate, maxFrames: core.maxFrames)
            binding = Binding(chain: chain, identity: identity)
            entry.bindings[place] = binding
            attach(chain)
        }
        guard let binding else { return droppedOld }
        let chain = binding.chain
        var changed = droppedOld

        let wanted = Set(desired.map(\.id))
        desiredIDs.formUnion(wanted)
        for slot in chain.slots where !wanted.contains(slot.id) {
            chain.remove(id: slot.id)
            failures[slot.id] = nil
            changed = true
        }
        for state in desired {
            if let slot = chain.slot(id: state.id) { applyFlags(state, to: slot, levelAllows: entry.chainsEnabled) }
        }
        for state in desired where entry.chainsEnabled && chain.slot(id: state.id) == nil && !entry.building.contains(state.id) {
            startBuild(state, entry: entry, core: core, place: place, identity: identity)
        }
        let present = desired.map(\.id).filter { chain.slot(id: $0) != nil }
        for (index, id) in present.enumerated() where chain.slots[index].id != id {
            try? chain.move(id: id, to: index)
            changed = true
        }
        if changed { chain.refreshLatencies() }
        return changed
    }

    private func applyFlags(_ state: AUSlotState, to slot: AUChainSlot, levelAllows: Bool = true) {
        // A slot that is being swapped keeps the bypass the swap gave it (fade to dry).
        if !replacing.contains(state.id), slot.isBypassed != state.isBypassed { slot.setBypass(state.isBypassed) }
        let enabled = state.isEnabled && !bypassAll && levelAllows
        if slot.isEnabled != enabled { slot.setEnabled(enabled) }
    }

    // MARK: Building

    private func startBuild(_ state: AUSlotState, entry: Entry, core: BusCore, place: Place, identity: BusAppIdentity?) {
        entry.building.insert(state.id)
        let settled = entry.preparing
        if settled { entry.pending += 1 }
        let builder = self.builder
        let rate = core.sampleRate
        let frames = core.maxFrames
        let cycle = cycleFrames
        let counted = settled
        let spare = spares.removeValue(forKey: state.id)
        let workgroup = entry.workgroup
        Task { @MainActor [weak self, weak entry, weak core] in
            let result = await builder.build(state: state, sampleRate: rate, maxFrames: frames, cycleFrames: cycle,
                                             settled: settled, spare: spare, workgroup: workgroup)
            guard let self else { return }
            guard let entry, let core else { return }
            self.finishBuild(result, state: state, entry: entry, core: core, place: place, identity: identity, counted: counted)
        }
    }

    private func finishBuild(_ result: AUSlotBuildResult, state: AUSlotState, entry: Entry, core: BusCore,
                             place: Place, identity: BusAppIdentity?, counted: Bool) {
        entry.building.remove(state.id)
        defer {
            if counted { entry.pending -= 1; if entry.pending <= 0 { finishPrepare(entry) } }
        }
        guard !isShutDown, entries[ObjectIdentifier(core)] === entry,
              let binding = entry.bindings[place], binding.identity == identity else { return }
        // The slot may have been removed or edited while the plugin loaded: use the current descriptors.
        let desired = currentDescriptors(place, core: core)
        guard let index = desired.firstIndex(where: { $0.id == state.id }) else { return }
        let chain = binding.chain
        let position = desired[..<index].filter { chain.slot(id: $0.id) != nil }.count
        // Flags are final before the audio thread can see the slot. A slot that finished after the
        // prepare wait ended joins a live core and fades in like any late insert.
        applyFlags(desired[index], to: result.slot, levelAllows: entry.chainsEnabled)
        result.slot.createdAt = now()
        if counted && entry.completion == nil { result.slot.restartFadeIn() }
        do {
            try chain.insert(result.slot, at: position)
        } catch {
            failures[state.id] = "could not insert: \(error)"
            return
        }
        failures[state.id] = result.failure
        mirrorAll(slotID: state.id, into: result.slot)
        chain.refreshLatencies()
        core.refreshPDC()
        // The 3 s of clean rendering only count once the core renders; a core still attaching
        // keeps the record until `coreDidStartRendering`.
        if entry.rendering { chain.confirmCleanRendering(after: 3) }
        report(slot: result.slot)
        if result.failure == nil { ensureSpare(for: desired[index], loaded: result.slot) }
    }

    // MARK: State beyond parameters (see the rule at the top of the file)

    /// The editing instance's state was saved. Looks for a render instance that differs from it
    /// and swaps that instance for one built from the saved state.
    func editorStateSaved(slotID: UUID, state: Data) {
        guard !isShutDown, lastEditorState[slotID] != state, comparingEditorState[slotID] != state else { return }
        pendingEditorState[slotID] = nil
        for entry in entries.values {
            guard let core = entry.core else { continue }
            guard entry.chainsEnabled else { pendingEditorState[slotID] = state; continue }
            for (place, binding) in entry.bindings {
                guard let slot = binding.chain.slot(id: slotID), slot.hasPlugin, !slot.isFaulted else { continue }
                comparingEditorState[slotID] = state
                Task { @MainActor [weak self, weak entry, weak core] in
                    guard let self else { return }
                    defer { if self.comparingEditorState[slotID] == state { self.comparingEditorState[slotID] = nil } }
                    guard let entry, let core else { return }
                    // A timed-out read compared nothing: the state stays unrecorded so a resend is checked.
                    guard let current = await self.readRenderState(slot) else { return }
                    self.lastEditorState[slotID] = state
                    guard !Self.sameState(current, state) else { return }
                    self.replaceSlot(slotID: slotID, with: state, entry: entry, core: core, place: place, old: slot)
                }
            }
        }
    }

    /// Two saved states are the same when their property lists are equal.
    nonisolated static func sameState(_ a: Data, _ b: Data) -> Bool {
        if a == b { return true }
        guard let x = try? PropertyListSerialization.propertyList(from: a, options: [], format: nil),
              let y = try? PropertyListSerialization.propertyList(from: b, options: [], format: nil) else { return false }
        return (x as AnyObject).isEqual(y)
    }

    private func replaceSlot(slotID: UUID, with state: Data, entry: Entry, core: BusCore, place: Place, old: AUChainSlot) {
        guard !isShutDown, !replacing.contains(slotID), entries[ObjectIdentifier(core)] === entry,
              entry.bindings[place]?.chain.slot(id: slotID) === old,
              var descriptor = currentDescriptors(place, core: core).first(where: { $0.id == slotID }) else { return }
        descriptor.fullState = state
        replacing.insert(slotID)
        old.setBypass(true)                       // 10 ms fade to the latency-matched dry path
        let builder = self.builder
        let rate = core.sampleRate, frames = core.maxFrames, cycle = cycleFrames, workgroup = entry.workgroup
        let identity = entry.bindings[place]?.identity
        let built = descriptor
        Task { @MainActor [weak self, weak entry, weak core] in
            let result = await builder.build(state: built, sampleRate: rate, maxFrames: frames, cycleFrames: cycle,
                                             settled: false, spare: nil, workgroup: workgroup)
            guard let self else { return }
            // Let the old instance finish its fade before it is taken out.
            _ = self.scheduler.schedule(after: AUChainSlot.fadeSeconds * 2) { [weak self, weak entry, weak core] in
                guard let self, let entry, let core else { return }
                self.finishReplace(result, descriptor: built, entry: entry, core: core, place: place, identity: identity, old: old)
            }
        }
    }

    private func finishReplace(_ result: AUSlotBuildResult, descriptor: AUSlotState, entry: Entry, core: BusCore,
                               place: Place, identity: BusAppIdentity?, old: AUChainSlot) {
        replacing.remove(descriptor.id)
        guard !isShutDown, entries[ObjectIdentifier(core)] === entry, let binding = entry.bindings[place],
              binding.identity == identity, let index = binding.chain.slots.firstIndex(where: { $0 === old }) else {
            reconcile(entry)
            return
        }
        // A plugin that cannot load keeps the old instance (flags are restored by the reconcile).
        guard result.failure == nil else { reconcile(entry); return }
        let chain = binding.chain
        chain.remove(id: descriptor.id)
        applyFlags(descriptor, to: result.slot, levelAllows: entry.chainsEnabled)
        result.slot.createdAt = now()
        do { try chain.insert(result.slot, at: index) } catch { failures[descriptor.id] = "could not insert: \(error)" }
        chain.refreshLatencies()
        core.refreshPDC()
        if entry.rendering { chain.confirmCleanRendering(after: 3) }
        report(slot: result.slot)
    }

    // MARK: Warm spares (design 9.7 item 1)

    /// Keeps one instantiated, unallocated instance of an in-process plugin ready, so the next
    /// rebuild pays for `fullState` and allocation only.
    private func ensureSpare(for state: AUSlotState, loaded slot: AUChainSlot) {
        guard spares[state.id] == nil, !spareBuilding.contains(state.id),
              spares.count + spareBuilding.count < Self.maxSpares,
              slot.host?.loadedMode == .inProcess, !slot.isOffloaded else { return }
        spareBuilding.insert(state.id)
        let builder = self.builder
        Task { @MainActor [weak self] in
            let host = await builder.makeSpare(for: state)
            guard let self else { return }
            self.spareBuilding.remove(state.id)
            if let host, self.desiredIDs.contains(state.id), !self.isShutDown { self.spares[state.id] = host }
        }
    }

    // MARK: Health: faults, crash loop, one re-instantiation (design 9.6)

    private func scheduleHealth() {
        guard healthWork == nil, !isShutDown else { return }
        healthWork = scheduler.schedule(after: Self.healthInterval) { [weak self] in
            guard let self else { return }
            self.healthWork = nil
            self.healthPass()
            if !self.entries.isEmpty { self.scheduleHealth() }
        }
    }

    /// Looks at every render slot: a latched fault turns the slot's badge on, counts toward the
    /// crash-loop rule and arms the single automatic re-instantiation; the latency of the live
    /// instance is read again every few passes.
    func healthPass() {
        guard !isShutDown else { return }
        healthPasses += 1
        let refreshLatency = healthPasses % 4 == 0
        let time = now()
        // One plugin death latches every live instance of the component; it counts once per pass.
        var countedThisPass = Set<AUComponentID>()
        for entry in entries.values {
            guard let core = entry.core else { continue }
            var latencyChanged = false
            for (place, binding) in entry.bindings {
                if refreshLatency {
                    let before = binding.chain.latencyFrames
                    binding.chain.refreshLatencies()
                    if binding.chain.latencyFrames != before { latencyChanged = true }
                }
                for slot in binding.chain.slots {
                    if slot.isFaulted, !slot.faultAcknowledged {
                        slot.faultAcknowledged = true
                        // One crash counts once: not twice in a pass, and not again for an instance that
                        // existed before the fault that was counted (the other core's copy).
                        let fresh = lastCounted[slot.state.component].map { slot.createdAt > $0 } ?? true
                        let counts = fresh && countedThisPass.insert(slot.state.component).inserted
                        if counts { lastCounted[slot.state.component] = time }
                        slotFaulted(slot, entry: entry, core: core, place: place, at: time, countsTowardLoop: counts)
                    }
                    report(slot: slot)
                }
            }
            if latencyChanged { core.refreshPDC() }
        }
    }

    /// `AUFaultCause.reason` is English (the file is audio-thread code, no String construction).
    private static func localizedReason(_ cause: AUFaultCause) -> String {
        switch cause {
        case .none: String(localized: "no fault")
        case .renderError: String(localized: "the plugin returned an error")
        case .invalidOutput: String(localized: "the plugin produced invalid audio")
        case .tooSlow: String(localized: "the plugin was too slow for the audio cycle")
        case .timedOut: String(localized: "the plugin did not answer in time")
        }
    }

    private func slotFaulted(_ slot: AUChainSlot, entry: Entry, core: BusCore, place: Place, at time: TimeInterval,
                             countsTowardLoop: Bool) {
        let cause = slot.faultCause
        failures[slot.id] = slot.health.isUnstable ? String(localized: "turned off after repeated faults") : Self.localizedReason(cause)
        var times = (faultTimes[slot.state.component] ?? []).filter { time - $0 < Self.crashLoopWindow }
        if countsTowardLoop { times.append(time) }
        faultTimes[slot.state.component] = times
        if times.count >= Self.crashLoopFaults {
            let reason = String(localized: "it failed \(times.count) times in \(Int(Self.crashLoopWindow / 60)) minutes")
            failures[slot.id] = reason
            // The instance that counted this crash already quarantined the component.
            guard countsTowardLoop else { return }
            // Apple's own units are trusted and never quarantined; the slot just stays off.
            if AUQuarantine.isTracked(slot.state.component), notified.insert(slot.state.component).inserted {
                quarantine?.quarantine(slot.state.component, reason: reason)
                onQuarantined?(slot.state.component, reason)
            }
            return
        }
        guard !reinstantiated.contains(slot.id) else { return }
        reinstantiated.insert(slot.id)
        let id = slot.id
        _ = scheduler.schedule(after: Self.reinstantiateDelay) { [weak self, weak entry, weak core] in
            guard let self, let entry, let core else { return }
            self.reinstantiate(slotID: id, entry: entry, core: core, place: place)
        }
    }

    /// Replaces a faulted slot by a fresh instance built from the stored state; it fades in.
    private func reinstantiate(slotID: UUID, entry: Entry, core: BusCore, place: Place) {
        guard !isShutDown, entries[ObjectIdentifier(core)] === entry, let binding = entry.bindings[place],
              let old = binding.chain.slot(id: slotID), old.isFaulted || !old.hasPlugin,
              currentDescriptors(place, core: core).contains(where: { $0.id == slotID }) else { return }
        if quarantine?.isQuarantined(old.state.component) == true { return }
        binding.chain.remove(id: slotID)
        binding.chain.refreshLatencies()
        core.refreshPDC()
        failures[slotID] = nil
        reconcile(entry)
    }

    /// The user's "try again": allows another automatic re-instantiation of a failed slot.
    func retry(slotID: UUID) {
        reinstantiated.remove(slotID)
        // A user retry starts the plugin over: a quarantine notice may be given again for it.
        for slot in renderSlots(for: slotID) { notified.remove(slot.state.component) }
        for entry in entries.values {
            guard let core = entry.core else { continue }
            for (place, binding) in entry.bindings where binding.chain.slot(id: slotID) != nil {
                reinstantiate(slotID: slotID, entry: entry, core: core, place: place)
            }
        }
    }

    private func report(slot: AUChainSlot) {
        let status = AUSlotStatus(failure: failures[slot.id], latencyFrames: slot.state.latencyFrames)
        guard statuses[slot.id] != status else { return }
        statuses[slot.id] = status
        onStatus?(slot.id, status)
    }

    private func currentDescriptors(_ place: Place, core: BusCore) -> [AUSlotState] {
        switch place {
        case .master: return store.master.auChain.slots
        case .lane(let uid): return store.lane(uid).auChain.slots
        case .strip(let id):
            var strips: [AppStrip] = Array(core.strips)
            if let rest = core.restStrip { strips.append(rest) }
            guard let strip = strips.first(where: { ObjectIdentifier($0) == id }) else { return [] }
            return store.app(strip.identity).auChain.slots
        }
    }

    private func finishPrepare(_ entry: Entry) {
        entry.timeout?.cancel()
        entry.timeout = nil
        let done = entry.completion
        entry.completion = nil
        done?()
    }
}

// FineTune/Audio/AU/BusEffectsRuntime.swift
// BetterTune: connects the persisted Audio Unit chains to the render path of the mix-bus
// engine (design 9.3, 9.7, S10, S11).
//
// The runtime is the only owner of render instances. For every bus core it builds one
// `AUChain` per place (app strip, device lane, master), fills it from the descriptors in
// `BusParamStore` and attaches it to the strip, lane or master. Plugin windows keep their own
// editing instance (`EffectsController`); parameter edits are mirrored into every render
// instance of the slot (design 9.7 item 3), so a window never has to re-bind after a rebuild.
import AudioToolbox
import Foundation
import os

// MARK: - Seams

/// What `BusController` asks of the effects layer. All calls are on the main actor.
@MainActor
protocol BusCoreChainProviding: AnyObject {
    /// A new generation's core exists and is not rendering yet. Attach its chains, then call
    /// `completion` exactly once (it may be called before this returns).
    func prepare(core: BusCore, key: BusKey, completion: @escaping @MainActor () -> Void)
    /// The strips of a live core were rebound to other apps (`BusCore.relabel`).
    func coreDidRelabel(_ core: BusCore)
    /// The generation is discarded; drop the bookkeeping for its core.
    func release(core: BusCore)
}

/// Builds one render slot. Never throws: a plugin that cannot be loaded becomes a placeholder
/// that passes audio through, delayed by the latency it last reported (design 9.7 item 6).
nonisolated protocol AUSlotBuilding: Sendable {
    /// - Parameters:
    ///   - cycleFrames: the IO cycle, which an offloaded plugin adds as its one block of latency.
    ///   - spare: a warm instance of the same plugin (instantiated, not allocated), if one is ready.
    func build(state: AUSlotState, sampleRate: Double, maxFrames: Int, cycleFrames: Int, settled: Bool,
               spare: AUHost?) async -> AUSlotBuildResult
    /// A warm instance for the next rebuild, or nil when the plugin is not worth keeping warm
    /// (out of process, third party).
    func makeSpare(for state: AUSlotState) async -> AUHost?
}

extension AUSlotBuilding {
    func makeSpare(for state: AUSlotState) async -> AUHost? { nil }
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
    let workgroup: @Sendable () -> WorkGroup?

    init(quarantine: AUQuarantine?, catalog: AUComponentCatalog = AUComponentCatalog(), offloads: Bool = true,
         workgroup: @escaping @Sendable () -> WorkGroup? = { nil }) {
        self.quarantine = quarantine
        self.catalog = catalog
        self.offloads = offloads
        self.workgroup = workgroup
    }

    func build(state: AUSlotState, sampleRate: Double, maxFrames: Int, cycleFrames: Int, settled: Bool,
               spare: AUHost?) async -> AUSlotBuildResult {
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
                                       offloadFrames: offload ? cycleFrames : nil, workgroup: offload ? workgroup() : nil)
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
        var pending = 0
        var completion: (@MainActor () -> Void)?
        var timeout: EngineScheduledWork?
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

    init(store: BusParamStore, scheduler: any EngineScheduling, builder: any AUSlotBuilding,
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.store = store
        self.scheduler = scheduler
        self.builder = builder
        self.now = now
    }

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

    func prepare(core: BusCore, key: BusKey, completion: @escaping @MainActor () -> Void) {
        guard !isShutDown else { completion(); return }
        let entry = Entry(core: core, key: key)
        entries[ObjectIdentifier(core)] = entry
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
        if let existing = binding, existing.identity != identity {
            // The strip now carries another app: its old instances do not belong to it.
            entry.bindings[place] = nil
            binding = nil
            attach(nil)
        }
        if binding == nil {
            guard !desired.isEmpty else { return false }
            let chain = AUChain(sampleRate: core.sampleRate, maxFrames: core.maxFrames)
            binding = Binding(chain: chain, identity: identity)
            entry.bindings[place] = binding
            attach(chain)
        }
        guard let binding else { return false }
        let chain = binding.chain
        var changed = false

        let wanted = Set(desired.map(\.id))
        desiredIDs.formUnion(wanted)
        for slot in chain.slots where !wanted.contains(slot.id) {
            chain.remove(id: slot.id)
            failures[slot.id] = nil
            changed = true
        }
        for state in desired {
            if let slot = chain.slot(id: state.id) { applyFlags(state, to: slot) }
        }
        for state in desired where chain.slot(id: state.id) == nil && !entry.building.contains(state.id) {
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

    private func applyFlags(_ state: AUSlotState, to slot: AUChainSlot) {
        if slot.isBypassed != state.isBypassed { slot.setBypass(state.isBypassed) }
        let enabled = state.isEnabled && !bypassAll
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
        Task { @MainActor [weak self, weak entry, weak core] in
            let result = await builder.build(state: state, sampleRate: rate, maxFrames: frames, cycleFrames: cycle,
                                             settled: settled, spare: spare)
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
        do {
            try chain.insert(result.slot, at: position)
        } catch {
            failures[state.id] = "could not insert: \(error)"
            return
        }
        failures[state.id] = result.failure
        applyFlags(desired[index], to: result.slot)
        mirrorAll(slotID: state.id, into: result.slot)
        chain.refreshLatencies()
        core.refreshPDC()
        chain.confirmCleanRendering(after: 3)
        report(slot: result.slot)
        if result.failure == nil { ensureSpare(for: desired[index], loaded: result.slot) }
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
                        slotFaulted(slot, entry: entry, core: core, place: place, at: time)
                    }
                    report(slot: slot)
                }
            }
            if latencyChanged { core.refreshPDC() }
        }
    }

    private func slotFaulted(_ slot: AUChainSlot, entry: Entry, core: BusCore, place: Place, at time: TimeInterval) {
        let cause = slot.faultCause
        failures[slot.id] = slot.health.isUnstable ? "turned off after repeated faults" : cause.reason
        var times = (faultTimes[slot.state.component] ?? []).filter { time - $0 < Self.crashLoopWindow }
        times.append(time)
        faultTimes[slot.state.component] = times
        if times.count >= Self.crashLoopFaults {
            let reason = "it failed \(times.count) times in \(Int(Self.crashLoopWindow / 60)) minutes"
            failures[slot.id] = reason
            // Apple's own units are trusted and never quarantined; the slot just stays off.
            if AUQuarantine.isTracked(slot.state.component) {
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
              let old = binding.chain.slot(id: slotID), old.isFaulted,
              currentDescriptors(place, core: core).contains(where: { $0.id == slotID }) else { return }
        if quarantine?.isQuarantined(old.state.component) == true { return }
        binding.chain.remove(id: slotID)
        failures[slotID] = nil
        reconcile(entry)
    }

    /// The user's "try again": allows another automatic re-instantiation of a failed slot.
    func retry(slotID: UUID) {
        reinstantiated.remove(slotID)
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

// FineTune/Audio/Bus/BusController.swift
// BetterTune: bus generation state machine (design 7.3 to 7.5, 8, 10).
import AudioToolbox
import Foundation

/// Turns desired state (`BusPlannerInput`) into live HAL objects and keeps every change
/// glitch-free: one `Bus` per `BusKey`, each with a live generation, at most one warming
/// generation (`next`) and generations that are retiring.
///
/// ```
/// building -> attaching -> awaitingTransplant -> starting -> warming (gate 0) -> ready -> live
///                                                                                   \-> fading (equal power, forced)
/// live -> retiring (gate 0, wait, teardown)
/// ```
///
/// The state machine runs on the main actor against the injected clock and scheduler, so tests
/// drive time explicitly. Every blocking HAL call runs through the injected `BusHALExecutor`
/// (production: the serial `bus-hal` queue): a build is three jobs (taps and aggregate, IO proc
/// and buffer, start), a teardown is one. With `InlineBusHALExecutor` each job completes inside
/// the call that submitted it, which keeps the controller deterministic under test.
///
/// Policies:
/// - Updates are debounced (`Timing.debounce`) and coalesced: only the latest plan matters.
/// - A bus that is building finishes first; the next plan becomes exactly one follow-up.
/// - Rebuilds start at most every `minRebuildInterval` per bus; more than `stormRebuilds`
///   in `stormWindow` enter settling mode (new follow-default apps stay in the rest tap).
/// - A rebuild of a bus whose only change is an unconfigured app starting or stopping is
///   idle priority: it waits for 300 ms of silence and for AU tails, at most `idleDeadline`.
/// - A plan that only renames the apps of existing tap positions is applied to the live
///   generation (`BusCore.relabel`), without a rebuild.
/// - Buses started in the same tick switch together, so a re-route A to B hands over in
///   one tick. Removed buses retire after every started replacement has switched.
/// - A generation that stops calling back (sentinel) or never becomes ready is failed; the
///   bus then climbs the degradation ladder (`BusLevel`).
@MainActor
final class BusController {
    struct Timing: Sendable {
        var debounce = 0.25
        var pumpInterval = 0.01
        var minRebuildInterval = 2.0
        var stormRebuilds = 4
        var stormWindow = 30.0
        var settlingDuration = 30.0
        var minWarmUp = 0.15
        /// Longest AU tail the warm-up waits for (design 7.3: min(2 s, tail)).
        var maxWarmUpTail = 2.0
        /// A warming generation that renders nothing this long after its warm-up ended failed.
        var warmGrace = 1.0
        var readyTimeout = 2.0
        /// How often the controller looks at the sentinel's verdicts while a generation runs.
        var sentinelCheck = 0.1
        var transplantTimeout = 0.25
        var silentWindow = 0.02
        var urgentSwitchTimeout = 1.0
        var idleDeadline = 10.0
        var idleSilence = 0.3
        var forcedFade = 0.04
        var retireDelay = 0.06
        var rateChangeGate = 0.003
        var maxAttempts = 3
        var retryBackoff = 0.5
        /// Two frozen generations inside this window climb one ladder level.
        var freezeWindow = 60.0
        /// A degraded bus that stayed healthy this long goes back to L0 at the next plan.
        var levelResetAfter = 60.0
        var aggregateBufferFrames: UInt32 = 512
        var maxDelayMs = GroupMember.maxDelayMs
        /// Idle suspension: a live generation stops its IO after this much silence from every
        /// process it captures, and looks at that every `idleCheck` seconds.
        var idleAfter = CaptureIdleSuspender.defaultIdleAfter
        var idleCheck = 1.0
    }

    enum SwitchMode: Equatable, Sendable { case cold, silentWindow, forcedFade }

    enum Event: Equatable, Sendable {
        case buildStarted(BusID, generation: Int)
        case buildFailed(BusID, step: String, attempt: Int)
        case gaveUp(BusID, step: String)
        case switched(BusID, generation: Int, mode: SwitchMode)
        case retired(BusID, generation: Int, teardownErrors: Int)
        case removed(BusID)
        case transplantTimedOut(BusID)
        case coldRestart(BusID)
        case settlingEntered
        /// The sentinel found a generation that stopped calling back.
        case frozen(BusID, generation: Int)
        /// The bus moved on the degradation ladder.
        case degraded(BusID, BusLevel)
        /// L4: the owner should run this bus's apps on the legacy engine.
        case fallbackToLegacy(BusID)
        /// L5: the owner should leave this bus's apps untapped (raw audio).
        case direct(BusID)
        /// A plan that only renamed slots was applied to the live generation.
        case relabeled(BusID)
        /// A lost device's lane was gated to zero in a live core.
        case laneGated(BusID, device: String)
    }

    struct GateCommand: Equatable, Sendable {
        let time: TimeInterval
        let bus: BusID
        let old: Float
        let new: Float
    }

    struct BusStatus: Equatable, Sendable {
        let id: BusID
        let key: BusKey
        let liveGeneration: Int?
        let pendingGeneration: Int?
        let livePlan: BusPlan?
        /// The step that made the controller give up on the wanted plan.
        let failure: String?
        let level: BusLevel
    }

    // MARK: Generation and bus state

    private final class Generation {
        enum Phase { case attaching, awaitingTransplant, starting, warming, ready, fading, live, retiring, dead }
        /// Controller-wide unique id (sentinel key).
        let uid: Int
        let number: Int
        var plan: BusPlan
        let core: BusCore
        let io: BusGenerationIO
        let box: BusResourceBox
        var phase: Phase
        var batch = 0
        var deadline: TimeInterval = 0
        var warmEnd: TimeInterval = 0
        var readySince: TimeInterval = 0
        var retireAt: TimeInterval = 0
        var fadeStart: TimeInterval = 0
        var transplantToken: UInt32?
        /// IO thread workgroup of this generation's aggregate (AU offload workers join it).
        var workgroup: IOWorkgroup?
        var claimedInternal = false
        /// Idle suspension of this generation's IO (created lazily while the live generation
        /// is eligible; nil when the setting is off).
        var idle: CaptureIdleSuspender?
        /// Objects that must outlive this generation's audio callback: cores of discarded
        /// successors whose transplant command may still sit in this core's mailbox.
        var holds: [AnyObject] = []
        init(uid: Int, number: Int, plan: BusPlan, core: BusCore, io: BusGenerationIO, box: BusResourceBox, phase: Phase) {
            self.uid = uid
            self.number = number
            self.plan = plan
            self.core = core
            self.io = io
            self.box = box
            self.phase = phase
        }
    }

    /// A build whose first job is in flight (the core does not exist yet).
    private final class BuildTicket {
        let number: Int
        let plan: BusPlan
        let batch: Int
        let epoch: Int
        let box = BusResourceBox()
        var cancelled = false
        init(number: Int, plan: BusPlan, batch: Int, epoch: Int) {
            self.number = number
            self.plan = plan
            self.batch = batch
            self.epoch = epoch
        }
    }

    private final class Bus {
        let id: BusID
        let key: BusKey
        var live: Generation?
        var next: Generation?
        var building: BuildTicket?
        var retiring: [Generation] = []
        /// What the planner asked for, and what is built (the request at the current level).
        var requested: BusPlan?
        var wanted: BusPlan?
        var level: BusLevel = .healthy
        var levelSince: TimeInterval = 0
        var freezes: [TimeInterval] = []
        var urgent = true
        var bypassBudget = false
        var wantedSince: TimeInterval = 0
        var lastStart: TimeInterval = -.infinity
        var starts: [TimeInterval] = []
        var attempts = 0
        var retryAt: TimeInterval = 0
        var failure: String?
        /// Owner callback of an L4/L5 step, held until the retired live generation's taps are gone.
        var pendingHandoff: (() -> Void)?
        /// Teardown jobs of discarded generations that have not completed yet.
        var teardownsPending = 0
        var generationCounter = 0
        init(id: BusID, key: BusKey) { self.id = id; self.key = key }
    }

    private struct StageA: Sendable {
        let rate: Double
        let layout: LaneLayout
    }

    private enum StageResult<T: Sendable>: Sendable {
        case ok(T)
        case failed(step: String)
    }

    // MARK: Dependencies and state

    private let hal: any AudioHAL
    private let scheduler: any EngineScheduling
    private let halExecutor: any BusHALExecutor
    private let now: () -> TimeInterval
    private let store: BusParamStore
    private let pid: Int32
    /// Watches every started generation (design 10.2). Drive it with `BusSentinelThread` in
    /// production and with `poll(now:)` in tests.
    let sentinel: BusSentinel
    /// BetterTune's own sounds (metronome, test signal). One producer writes it; the live core
    /// of `internalTarget` reads it. Producers render at that bus's sample rate (`io(for:)`).
    let internalSource: BusInternalSource?
    var timing: Timing
    /// Pause the IO of live generations while nothing they capture plays, so the Mac can
    /// idle-sleep (coreaudiod holds a sleep assertion for every running IO context). Resuming
    /// is event-driven (property listeners); see `CaptureIdleSuspender` for the trade-off.
    var idleSuspensionEnabled = false {
        didSet {
            guard idleSuspensionEnabled != oldValue else { return }
            if idleSuspensionEnabled { armIdleWatch() } else { idlePass() }
        }
    }

    private var buses: [BusKey: Bus] = [:]
    private var busCounter = 0
    private var batchCounter = 0
    private var generationUIDs = 0
    private var epoch = 0
    private var lastInput: BusPlannerInput?
    private var committedInput: BusPlannerInput?
    private var lostDevices: Set<String> = []
    private var settlingUntil: TimeInterval = -.infinity
    private var commitWork: EngineScheduledWork?
    private var pumpWork: EngineScheduledWork?
    private var settleWork: EngineScheduledWork?
    private var sentinelWork: EngineScheduledWork?
    private var idleWork: EngineScheduledWork?
    private let idleRegistry = CaptureIdleRegistry()
    /// HAL jobs submitted and not yet completed.
    private var inFlight = 0
    private var eventSource: BusHALEventSource?

    private(set) var lastResult: BusPlanResult = .empty
    private(set) var events: [Event] = []
    private(set) var gateCommands: [GateCommand] = []
    var onEvent: ((Event) -> Void)?
    /// The default output changed (forwarded from the HAL event source; the owner replans).
    var onDefaultOutputChange: ((String?) -> Void)?
    /// L4 reached for this bus: run its apps on the legacy engine.
    var onFallbackToLegacy: ((BusKey) -> Void)?
    /// L5 reached for this bus: leave its apps untapped.
    var onDirect: ((BusKey) -> Void)?
    /// Builds and attaches the Audio Unit chains of every new core before it starts (design
    /// 9.7). Nil in tests that do not host plugins.
    weak var chains: (any BusCoreChainProviding)?
    private static let logLimit = 1024

    /// The bus whose live core reads `internalSource` (the bus that carries BetterTune's own
    /// sounds); nil means nobody does.
    private(set) var internalTarget: BusKey?

    init(
        hal: some AudioHAL, scheduler: some EngineScheduling, store: BusParamStore,
        timing: Timing = Timing(), pid: Int32 = ProcessInfo.processInfo.processIdentifier,
        halExecutor: some BusHALExecutor = InlineBusHALExecutor(),
        sentinel: BusSentinel = BusSentinel(),
        internalSource: BusInternalSource? = BusInternalSource(),
        now: @escaping () -> TimeInterval
    ) {
        self.hal = hal
        self.scheduler = scheduler
        self.halExecutor = halExecutor
        self.store = store
        self.timing = timing
        self.pid = pid
        self.sentinel = sentinel
        self.internalSource = internalSource
        self.now = now
        let registry = idleRegistry
        internalSource?.setWakeHook { registry.wakeAll() }
    }

    // MARK: Public API

    /// Desired state changed. Debounced; later calls inside the window replace the input.
    func update(_ input: BusPlannerInput) {
        lastInput = input
        guard commitWork == nil else { return }
        commitWork = scheduler.schedule(after: timing.debounce) { [weak self] in self?.commitNow() }
    }

    /// Devices disappeared. Gates their lanes to zero in the live cores at once (the HAL may
    /// keep calling), then replans without debounce or rebuild budget (design 8).
    func deviceLost(_ uids: Set<String>) {
        guard !uids.isEmpty else { return }
        lostDevices.formUnion(uids)
        for bus in buses.values {
            var affected = bus.wanted.map { plan in uids.contains { uid in plan.devices.contains { $0.rawValue == uid } } } ?? false
            if let b = bus.building, uids.contains(where: { uid in b.plan.devices.contains { $0.rawValue == uid } }) { b.cancelled = true; affected = true }
            for g in [bus.live, bus.next].compactMap({ $0 }) {
                for uid in uids where g.plan.devices.contains(where: { $0.rawValue == uid }) {
                    g.core.setLaneDead(uid, true)
                    record(.laneGated(bus.id, device: uid))
                    affected = true
                }
            }
            if affected { bus.bypassBudget = true }
        }
        commitWork?.cancel()
        commitNow()
    }

    func deviceLost(_ uid: String) { deviceLost([uid]) }

    /// Previously lost devices are back: replan with the normal debounce.
    func deviceFound(_ uids: Set<String>) {
        let back = uids.intersection(lostDevices)
        guard !back.isEmpty else { return }
        lostDevices.subtract(back)
        // A device came back: buses given up on (L4/L5 or a recorded failure) get a fresh start.
        for bus in buses.values where (bus.failure != nil || bus.level != .healthy) && !back.isDisjoint(with: bus.key.members) {
            bus.pendingHandoff = nil
            bus.failure = nil
            bus.attempts = 0
            bus.retryAt = 0
            bus.level = .healthy
            bus.wanted = bus.requested
        }
        if commitWork == nil { commitWork = scheduler.schedule(after: timing.debounce) { [weak self] in self?.commitNow() } }
    }

    func deviceFound(_ uid: String) { deviceFound([uid]) }

    /// A member's sample rate changed. A running aggregate goes silent when this happens, so
    /// the generation is gated out in 3 ms, destroyed, and rebuilt at the new rate with no
    /// overlap (design 8).
    func sampleRateChanged(_ uid: String) {
        for bus in buses.values {
            let planned = [bus.live?.plan, bus.next?.plan, bus.building?.plan]
            let affected = planned.contains { $0?.devices.contains { $0.rawValue == uid } == true }
            guard affected else { continue }
            // A duplicate notification: the running generation already has the device's rate.
            if bus.building == nil, bus.next == nil, let live = bus.live,
               let id = hal.deviceID(forUID: uid), let rate = try? hal.nominalSampleRate(of: id),
               rate == live.io.sampleRate { continue }
            bus.building?.cancelled = true
            dropNext(bus)
            if let l = bus.live {
                l.core.setGate(0)
                l.phase = .retiring
                l.retireAt = now() + timing.rateChangeGate
                bus.retiring.append(l)
                bus.live = nil
                releaseInternal(l)
            }
            bus.attempts = 0
            bus.failure = nil
            bus.retryAt = 0
            bus.bypassBudget = true
            record(.coldRestart(bus.id))
        }
        kick()
    }

    /// Applies a HAL event (device removal, rate change, default change).
    func handle(_ event: HALEvent) {
        switch event {
        case .devicesLost(let uids): deviceLost(uids)
        case .devicesFound(let uids): deviceFound(uids)
        case .sampleRateChanged(let uid): sampleRateChanged(uid)
        case .defaultOutputChanged(let uid): onDefaultOutputChange?(uid)
        }
    }

    /// Starts listening to the HAL through `source` (the source calls back on the main actor).
    func listen(to source: BusHALEventSource) {
        eventSource?.stop()
        eventSource = source
        source.start { [weak self] event in self?.handle(event) }
    }

    /// Sets which bus carries `internalSource`. Takes effect at once when that bus is live,
    /// otherwise at its next switch.
    func setInternalTarget(_ key: BusKey?) {
        internalTarget = key
        guard let source = internalSource else { return }
        if let key, let live = buses[key]?.live { source.setOwner(live.core.internalToken) } else { source.setOwner(0) }
    }

    /// Destroys every HAL object at once (app quit).
    func shutdown() {
        epoch += 1
        eventSource?.stop(); eventSource = nil
        commitWork?.cancel(); commitWork = nil
        pumpWork?.cancel(); pumpWork = nil
        settleWork?.cancel(); settleWork = nil
        sentinelWork?.cancel(); sentinelWork = nil
        idleWork?.cancel(); idleWork = nil
        for bus in buses.values {
            if let ticket = bus.building {
                // Queued behind the in-flight build job, so what that job made is destroyed even
                // when its completion never runs (quit).
                ticket.cancelled = true
                teardown(ticket.box)
            }
            dropNext(bus)
            for g in [bus.live].compactMap({ $0 }) + bus.retiring { discard(g) }
            bus.live = nil; bus.next = nil; bus.building = nil; bus.retiring = []; bus.wanted = nil
        }
        buses.removeAll()
        lastInput = nil
        internalSource?.setOwner(0)
    }

    var statuses: [BusStatus] {
        buses.values.sorted { $0.key < $1.key }.map {
            BusStatus(id: $0.id, key: $0.key, liveGeneration: $0.live?.number, pendingGeneration: $0.next?.number,
                      livePlan: $0.live?.plan, failure: $0.failure, level: $0.level)
        }
    }

    /// True when no work is pending: nothing building, retiring or waiting to start.
    var isQuiescent: Bool {
        commitWork == nil && !needsPump && inFlight == 0
    }

    /// Live generation number per bus id (`BusID.rawValue`).
    var liveGenerationByBus: [String: Int] {
        Dictionary(buses.values.compactMap { b in b.live.map { (b.id.rawValue, $0.number) } }, uniquingKeysWith: { a, _ in a })
    }

    /// Forgets given-up failures and tries again (new user action or a device came back).
    func retryFailed() {
        for bus in buses.values where bus.failure != nil || bus.level != .healthy {
            bus.pendingHandoff = nil
            bus.failure = nil
            bus.attempts = 0
            bus.retryAt = 0
            bus.level = .healthy
            bus.wanted = bus.requested
        }
        kick()
    }

    /// The owner reports that running this bus's apps on the legacy engine failed too (L5).
    func reportLegacyFailed(_ key: BusKey) {
        guard let bus = buses[key], bus.level == .legacy else { return }
        setLevel(bus, .direct, step: "legacy", now())
    }

    func core(for key: BusKey) -> BusCore? { buses[key]?.live?.core }
    func io(for key: BusKey) -> BusGenerationIO? { buses[key]?.live?.io }
    var livePlans: [BusPlan] { buses.values.compactMap { $0.live?.plan }.sorted { $0.key < $1.key } }

    // MARK: Commit

    private func commitNow() {
        commitWork = nil
        guard var input = lastInput else { return }
        let t = now()
        recoverLevels(t)
        if !lostDevices.isEmpty {
            input.devices.removeAll { lostDevices.contains($0.uid) }
            if let d = input.defaultOutputUID, lostDevices.contains(d) { input.defaultOutputUID = nil }
            if var group = input.activeGroup {
                group.memberUIDs.removeAll { lostDevices.contains($0) }
                if let c = group.clockUID, lostDevices.contains(c) { group.clockUID = nil }
                input.activeGroup = group.memberUIDs.isEmpty ? nil : group
            }
        }
        if t < settlingUntil {
            // Settling: apps that are not slotted yet stay in the rest tap.
            let slotted = Set(buses.values.flatMap { $0.live?.plan.slotMap.entries.map(\.identity) ?? [] })
            // Direct apps stay: their pids must keep being excluded from the rest tap.
            let exempt = input.directApps.union(input.autoDirectApps)
            input.apps.removeAll { $0.route == .followDefault && !slotted.contains($0.identity) && !exempt.contains($0.identity) }
        }
        let result = BusPlanner.plan(input, previous: livePlans)
        lastResult = result
        let previous = committedInput
        committedInput = input

        var seen = Set<BusKey>()
        for plan in result.plans {
            seen.insert(plan.key)
            let bus = busFor(plan.key)
            guard bus.requested != plan else { continue }
            bus.requested = plan
            let effective = plan.degraded(to: bus.level)
            // Same devices and taps, only app names moved between existing tap positions:
            // rebind the live strips instead of building a generation.
            if let live = bus.live, bus.next == nil, bus.building == nil, bus.wanted != effective,
               live.plan.canAdopt(effective), live.core.canRelabel(to: effective.slotMap) {
                live.core.relabel(to: effective.slotMap, store: store)
                chains?.coreDidRelabel(live.core)
                live.plan = effective
                bus.wanted = effective
                record(.relabeled(bus.id))
                continue
            }
            guard bus.wanted != effective else { continue }
            bus.wanted = effective
            bus.wantedSince = t
            bus.urgent = isUrgent(bus: bus, plan: effective, input: input, previous: previous)
            if bus.level < .legacy {
                bus.attempts = 0
                bus.failure = nil
                bus.retryAt = 0
            }
        }
        for bus in buses.values where !seen.contains(bus.key) { bus.wanted = nil; bus.requested = nil }
        kick()
    }

    private func busFor(_ key: BusKey) -> Bus {
        if let b = buses[key] { return b }
        let b = Bus(id: BusID("b\(busCounter)"), key: key)
        busCounter += 1
        buses[key] = b
        return b
    }

    private func isUrgent(bus: Bus, plan: BusPlan, input: BusPlannerInput, previous: BusPlannerInput?) -> Bool {
        guard let live = bus.live?.plan else { return true }
        if live.devices != plan.devices { return true }
        if Set(live.taps.map(\.source)) != Set(plan.taps.map(\.source)) { return true }
        if let previous, previous.directApps != input.directApps || previous.autoDirectApps != input.autoDirectApps { return true }
        // A process that joins a rest tap's exclusion list is captured by the live rest tap until the
        // rebuild (I3: direct, rejected and slotted apps are never tapped), so it cannot wait for idle.
        for tap in plan.taps {
            guard case .exclude(let planned, _) = tap.scope else { continue }
            var known = Set<BusProcessID>()
            for old in live.taps where old.source == tap.source {
                if case .exclude(let pids, _) = old.scope { known.formUnion(pids) }
            }
            if !Set(planned).isSubset(of: known) { return true }
        }
        // A slot that disappears while its app still has processes means the app moved (route,
        // direct): that must switch together with the bus that takes it over.
        for entry in live.slotMap.entries where plan.slotMap.tapIndex(of: entry.identity) == nil {
            if input.apps.contains(where: { $0.identity == entry.identity && !$0.processIDs.isEmpty }) { return true }
        }
        for entry in plan.slotMap.entries where live.tap(for: entry.identity) != plan.tap(for: entry.identity) {
            let app = input.apps.first { $0.identity == entry.identity }
            if app?.isConfigured != false || app?.route.explicitDevices != nil { return true }
        }
        return false
    }

    /// A degraded bus that stayed healthy for `levelResetAfter` tries L0 again.
    private func recoverLevels(_ t: TimeInterval) {
        for bus in buses.values where bus.level > .healthy && bus.level < .legacy && bus.live != nil && bus.failure == nil {
            guard t - bus.levelSince >= timing.levelResetAfter else { continue }
            if bus.level == .withoutAU, let live = bus.live { chains?.setChainsEnabled(true, core: live.core) }
            bus.level = .healthy
            bus.levelSince = t
            bus.requested = nil
            record(.degraded(bus.id, .healthy))
        }
    }

    // MARK: Pump

    private var needsPump: Bool {
        buses.values.contains { bus in
            if bus.next != nil || bus.building != nil || !bus.retiring.isEmpty { return true }
            if [bus.live, bus.next].contains(where: { $0.map { sentinel.isFailed($0.uid) } == true }) { return true }
            if bus.wanted == nil { return bus.live != nil }
            return bus.failure == nil && bus.live?.plan != bus.wanted
        }
    }

    private func kick() {
        guard pumpWork == nil, needsPump else { return }
        pumpWork = scheduler.schedule(after: timing.pumpInterval) { [weak self] in
            guard let self else { return }
            self.pumpWork = nil
            self.tick()
        }
    }

    private func tick() {
        let t = now()
        for bus in buses.values.sorted(by: { $0.key < $1.key }) { advance(bus, t) }
        coordinateSwitches(t)
        retireRemoved(t)
        startEligible(t)
        for (key, bus) in buses where bus.wanted == nil && bus.live == nil && bus.next == nil && bus.building == nil && bus.retiring.isEmpty {
            buses.removeValue(forKey: key)
        }
        kick()
    }

    private func advance(_ bus: Bus, _ t: TimeInterval) {
        for g in bus.retiring where g.phase == .retiring && t >= g.retireAt {
            let number = g.number
            discard(g, bus: bus) { [weak self] errors in
                self?.record(.retired(bus.id, generation: number, teardownErrors: errors))
            }
        }
        bus.retiring.removeAll { $0.phase == .dead }

        // Sentinel verdicts: a frozen generation had its taps destroyed (processes are un-muted).
        if let l = bus.live, sentinel.isFailed(l.uid) { handleFrozenLive(bus, l, t) }
        if let n = bus.next, sentinel.isFailed(n.uid) {
            record(.frozen(bus.id, generation: n.number))
            n.box.update { $0.taps = []; $0.isStarted = false }
            failBuild(bus, step: "frozen", batch: n.batch)
        }

        guard let n = bus.next else { return }
        if bus.wanted == nil { dropNext(bus); return }
        switch n.phase {
        case .awaitingTransplant:
            var done = false
            if let old = bus.live, let token = n.transplantToken {
                _ = old.core.mailbox.drainEvents { rec in
                    if rec.kind == BusCoreMailbox.transplantDoneEvent && rec.tag == token { done = true }
                }
            }
            // The late command must not copy into a core that is about to render; if the copy
            // already started there is nothing to cancel and the done event is imminent.
            if !done && t >= n.deadline && n.core.cancelTransplant() { record(.transplantTimedOut(bus.id)); done = true }
            if done { beginWarmUp(bus, n, t) }
        case .warming:
            if t >= n.warmEnd && n.io.blocksRendered >= 2 {
                n.phase = .ready
                n.readySince = t
            } else if t >= n.warmEnd + timing.warmGrace && n.io.blocksRendered < 2 {
                failBuild(bus, step: "readyTimeout", batch: n.batch)
            }
        case .fading:
            let x = min(1, (t - n.fadeStart) / timing.forcedFade)
            let newGate = Float(sin(x * Double.pi / 2)), oldGate = Float(cos(x * Double.pi / 2))
            n.core.setGate(newGate)
            bus.live?.core.setGate(oldGate)
            log(GateCommand(time: t, bus: bus.id, old: oldGate, new: newGate))
            // Both gains are 0.707 at the midpoint: hand the internal source over there so
            // BetterTune's own sounds keep a constant level through the fade.
            if x >= 0.5 { claimInternal(bus, n) }
            if x >= 1 { n.core.setGate(1); bus.live?.core.setGate(0); finalizeSwitch(bus, mode: .forcedFade, t) }
        case .attaching, .starting, .ready, .live, .retiring, .dead:
            break
        }
    }

    /// The live generation stopped calling back and its taps are gone. Retire it without a
    /// stop call and rebuild; a second freeze inside the window climbs the ladder.
    private func handleFrozenLive(_ bus: Bus, _ l: Generation, _ t: TimeInterval) {
        record(.frozen(bus.id, generation: l.number))
        l.box.update { $0.taps = []; $0.isStarted = false }
        l.core.setGate(0)
        releaseInternal(l)
        discard(l, bus: bus)
        bus.live = nil
        bus.freezes.removeAll { t - $0 > timing.freezeWindow }
        bus.freezes.append(t)
        bus.attempts = 0
        bus.retryAt = 0
        bus.bypassBudget = true
        record(.coldRestart(bus.id))
        if bus.freezes.count >= 2 { setLevel(bus, bus.level.next, step: "frozen", t) } else if bus.level < .rebuild { setLevel(bus, .rebuild, step: "frozen", t) }
    }

    private func coordinateSwitches(_ t: TimeInterval) {
        let pending = buses.values.compactMap { b -> (Bus, Generation)? in b.next.map { (b, $0) } }
        for batch in Set(pending.map { $0.1.batch }).sorted() {
            let members = pending.filter { $0.1.batch == batch }
            let ready = members.filter { $0.1.phase == .ready }
            guard !ready.isEmpty, members.allSatisfy({ $0.1.phase == .ready || $0.1.phase == .fading }) else { continue }
            let since = ready.map { $0.1.readySince }.max() ?? t
            /// A switch in a silent window also needs the old generation's AU tails to be over.
            func silent(_ bus: Bus) -> Bool {
                guard let live = bus.live else { return true }
                return live.io.silentRunSeconds >= max(timing.silentWindow, tailSeconds(live))
            }
            let allSilent = ready.allSatisfy { silent($0.0) }
            let urgent = ready.contains { $0.0.urgent }
            let timedOut = t - since >= (urgent ? timing.urgentSwitchTimeout : timing.idleDeadline)
            guard allSilent || timedOut else { continue }
            // One mode for the whole batch, so a handover never leaves a process in two live taps.
            let anyFade = ready.contains { !silent($0.0) }
            for (bus, n) in ready {
                if anyFade {
                    n.phase = .fading
                    n.fadeStart = t
                } else if bus.live == nil {
                    n.core.setGate(1)
                    finalizeSwitch(bus, mode: .cold, t)
                } else {
                    n.core.setGate(1)
                    bus.live?.core.setGate(0)
                    log(GateCommand(time: t, bus: bus.id, old: 0, new: 1))
                    finalizeSwitch(bus, mode: .silentWindow, t)
                }
            }
        }
    }

    private func finalizeSwitch(_ bus: Bus, mode: SwitchMode, _ t: TimeInterval) {
        guard let n = bus.next else { return }
        n.phase = .live
        claimInternal(bus, n)
        if let old = bus.live {
            old.phase = .retiring
            old.retireAt = t + timing.retireDelay
            bus.retiring.append(old)
        }
        bus.live = n
        bus.next = nil
        bus.attempts = 0
        bus.bypassBudget = false
        record(.switched(bus.id, generation: n.number, mode: mode))
    }

    /// Retires every bus the plan no longer contains, once no bus that is still switching is
    /// about to take over any of its processes. Buses that are unrelated to it do not delay it,
    /// so a removed bus never double-captures next to a replacement that already switched.
    private func retireRemoved(_ t: TimeInterval) {
        for bus in buses.values where bus.wanted == nil {
            guard let l = bus.live else { continue }
            let waiting = buses.values.contains { other in
                guard other !== bus, let wanted = other.wanted, other.live?.plan != wanted else { return false }
                if other.failure != nil && other.next == nil && other.building == nil { return false }
                guard Self.plansOverlap(l.plan, wanted) else { return false }
                return !(other.live.map { Self.plansOverlap(l.plan, $0.plan) } ?? false)
            }
            guard !waiting else { continue }
            l.core.setGate(0)
            l.phase = .retiring
            l.retireAt = t + timing.retireDelay
            bus.retiring.append(l)
            bus.live = nil
            releaseInternal(l)
            record(.removed(bus.id))
        }
    }

    /// True when some process could be read by a tap of `a` and a tap of `b`.
    nonisolated private static func plansOverlap(_ a: BusPlan, _ b: BusPlan) -> Bool {
        a.taps.contains { x in b.taps.contains { y in tapsOverlap(x, y) } }
    }

    nonisolated private static func tapsOverlap(_ x: PlannedTap, _ y: PlannedTap) -> Bool {
        guard x.source == y.source else { return false }
        switch (x.scope, y.scope) {
        case (.include(let p), .include(let q)): return !Set(p).isDisjoint(with: q)
        case (.include(let p), .exclude(let q, _)): return p.contains { !q.contains($0) }
        case (.exclude(let q, _), .include(let p)): return p.contains { !q.contains($0) }
        case (.exclude, .exclude): return true
        }
    }

    private func startEligible(_ t: TimeInterval) {
        let all = buses.values.sorted { $0.key < $1.key }
        func needs(_ b: Bus) -> Bool { b.wanted != nil && b.live?.plan != b.wanted }
        func canStart(_ b: Bus) -> Bool {
            needs(b) && b.next == nil && b.building == nil && b.retiring.isEmpty && b.failure == nil && t >= b.retryAt
        }
        /// Does a bus generation with this plan read process `pid` that plays to `source`?
        func captures(_ plan: BusPlan?, _ pid: BusProcessID, _ source: CaptureSourceUID) -> Bool {
            plan?.taps.contains { tap in
                switch tap.scope {
                case .include(let pids): return pids.contains(pid)
                case .exclude(let pids, _): return tap.source == source && !pids.contains(pid)
                }
            } ?? false
        }
        /// Buses that still read a process `bus` is about to take over. They must rebuild in
        /// the same batch, otherwise the process would sit in two live taps until the budget
        /// allows the other rebuild (design 8, re-route A to B).
        func partners(of bus: Bus) -> [Bus] {
            guard let wanted = bus.wanted else { return [] }
            var incoming: [(BusProcessID, CaptureSourceUID)] = []
            for tap in wanted.taps {
                for pid in tap.includedProcesses where !captures(bus.live?.plan, pid, tap.source) { incoming.append((pid, tap.source)) }
            }
            guard !incoming.isEmpty else { return [] }
            return all.filter { other in
                guard other !== bus, other.wanted != nil else { return false }
                return incoming.contains { pid, source in
                    (captures(other.live?.plan, pid, source) || captures(other.next?.plan, pid, source))
                        && !captures(other.wanted, pid, source)
                }
            }
        }
        var started = Set<ObjectIdentifier>()
        var batch: Int?
        for bus in all where needs(bus) && !started.contains(ObjectIdentifier(bus)) {
            guard canStart(bus) else { continue }
            let group = partners(of: bus)
            if !group.isEmpty {
                guard group.allSatisfy({ canStart($0) && !started.contains(ObjectIdentifier($0)) }) else { continue }
            } else if let live = bus.live {
                if !bus.bypassBudget && t < bus.lastStart + timing.minRebuildInterval { continue }
                if !bus.urgent && !bus.bypassBudget {
                    // Idle priority: wait for silence, and for the AU tails to ring out.
                    let idle = live.io.silentRunSeconds >= max(timing.idleSilence, tailSeconds(live))
                    if !idle && t < bus.wantedSince + timing.idleDeadline { continue }
                }
            }
            if batch == nil { batchCounter += 1; batch = batchCounter }
            let members = [bus] + group
            for member in members {
                guard let plan = member.wanted else { continue }
                member.urgent = true
                started.insert(ObjectIdentifier(member))
                start(member, plan, batch: batch!, t)
            }
        }
    }

    // MARK: Build (HAL work on the executor, state changes on the main actor)

    private func start(_ bus: Bus, _ plan: BusPlan, batch: Int, _ t: TimeInterval) {
        bus.lastStart = t
        bus.starts.append(t)
        bus.starts.removeAll { t - $0 > timing.stormWindow }
        if bus.starts.count > timing.stormRebuilds && t >= settlingUntil {
            settlingUntil = t + timing.settlingDuration
            record(.settlingEntered)
            settleWork?.cancel()
            settleWork = scheduler.schedule(after: timing.settlingDuration) { [weak self] in self?.commitNow() }
        }
        // A paused live generation must run before its successor is built: the transplant and
        // the crossfade both need it to render. The wake job runs ahead of the build jobs.
        // A wake while still running only bumps the epoch, which cancels a queued pause.
        if let idle = bus.live?.idle { if idle.isPaused { submit({ idle.wake() }, completion: { _ in }) } else { idle.wake() } }
        bus.generationCounter += 1
        let ticket = BuildTicket(number: bus.generationCounter, plan: plan, batch: batch, epoch: epoch)
        bus.building = ticket
        let hal = self.hal
        let box = ticket.box
        let name = BusAggregateName.make(pid: pid, bus: bus.id, generation: ticket.number)
        let readyTimeout = timing.readyTimeout
        submit({
            Self.stageA(hal: hal, plan: plan, box: box, name: name, readyTimeout: readyTimeout)
        }, completion: { [weak self] result in
            self?.finishStageA(bus, ticket, result)
        })
    }

    /// Job 1: resolve the clock, create the taps and the aggregate, wait until it is alive,
    /// and read the lane layout. On failure it destroys what it created.
    nonisolated private static func stageA(hal: any AudioHAL, plan: BusPlan, box: BusResourceBox, name: String, readyTimeout: Double) -> StageResult<StageA> {
        var step = "resolve"
        do {
            guard let clockID = hal.deviceID(forUID: plan.clock.rawValue) else { throw HALError(operation: "clock device", status: -1) }
            let rate = try hal.nominalSampleRate(of: clockID)
            var processMap: [BusProcessID: AudioObjectID] = [:]
            for object in try hal.processIDs() {
                if let pid = try? hal.processPID(of: object) { processMap[BusProcessID(pid)] = object }
            }

            step = "createTap"
            var entries: [AggregateTapEntry] = []
            for planned in plan.taps {
                guard let sourceID = hal.deviceID(forUID: planned.source.rawValue) else { throw HALError(operation: "source device", status: -1) }
                let scope: TapSpec.Scope
                switch planned.scope {
                case .include(let pids): scope = .processes(pids.compactMap { processMap[$0] })
                case .exclude(let pids, _): scope = .excluding(pids.compactMap { processMap[$0] })
                }
                let spec = TapSpec(scope: scope, source: planned.source, streamIndex: try hal.firstOutputStreamIndex(of: sourceID))
                let tap = try hal.createTap(spec)
                box.update { $0.taps.append(tap) }
                entries.append(AggregateTapEntry(uuid: tap.uuid, driftCompensation: planned.driftCompensation))
            }

            step = "createAggregate"
            let subDevices = plan.devices.enumerated().map { AggregateSubDevice(member: $0.element, driftCompensation: $0.offset > 0) }
            let aggregate = try hal.createAggregate(AggregateSpec(name: name, subDevices: subDevices, taps: entries))
            box.update { $0.aggregate = aggregate }

            step = "waitUntilReady"
            guard hal.waitUntilReady(aggregate, timeout: readyTimeout) else { throw HALError(operation: "waitUntilReady", status: -2) }

            step = "layout"
            let layout = LaneLayout.make(
                deviceUIDs: plan.devices.map(\.rawValue),
                streamChannelCounts: { uid in hal.deviceID(forUID: uid).map { hal.outputStreamChannelCounts(of: $0) } ?? [] },
                preferredStereo: { uid in hal.deviceID(forUID: uid).map { hal.preferredStereoChannels(of: $0) } ?? (0, 1) })
            // The aggregate must present at least the buffers the lanes were mapped onto.
            guard hal.streamCount(of: aggregate.id, scope: .output) >= layout.outputBufferCount else {
                throw HALError(operation: "output layout", status: -3)
            }
            return .ok(StageA(rate: rate, layout: layout))
        } catch {
            var resources = box.takeAll()
            resources.teardown(using: hal)
            return .failed(step: step)
        }
    }

    private func finishStageA(_ bus: Bus, _ ticket: BuildTicket, _ result: StageResult<StageA>) {
        guard bus.building === ticket else { orphan(ticket.box); return }
        bus.building = nil
        guard ticket.epoch == epoch, buses[bus.key] === bus else { orphan(ticket.box); return }
        switch result {
        case .failed(let step):
            failBuild(bus, step: step, batch: ticket.batch)
        case .ok(let a):
            if ticket.cancelled { orphan(ticket.box); bus.retryAt = max(bus.retryAt, now()); kick(); return }
            let core = BusCore(
                config: BusCore.Config(
                    sampleRate: a.rate, slotMap: ticket.plan.slotMap, layout: a.layout, maxDelayMs: timing.maxDelayMs,
                    internalSource: internalSource),
                store: store)
            core.setGate(0, snap: true)
            let io = BusGenerationIO(core: core, sampleRate: a.rate)
            generationUIDs += 1
            let g = Generation(uid: generationUIDs, number: ticket.number, plan: ticket.plan, core: core, io: io, box: ticket.box, phase: .attaching)
            g.batch = ticket.batch
            bus.next = g
            record(.buildStarted(bus.id, generation: g.number))

            let hal = self.hal
            let box = ticket.box
            let tapCount = ticket.plan.taps.count
            let frames = timing.aggregateBufferFrames
            submit({
                Self.stageB(hal: hal, box: box, io: io, tapCount: tapCount, frames: frames)
            }, completion: { [weak self] result in
                self?.finishStageB(bus, g, result)
            })
        }
    }

    /// Job 2: IO proc, input stream usage (hardware inputs off), aggregate buffer size.
    nonisolated private static func stageB(hal: any AudioHAL, box: BusResourceBox, io: BusGenerationIO, tapCount: Int, frames: UInt32) -> StageResult<IOWorkgroup?> {
        var step = "createIOProc"
        do {
            guard let aggregate = box.snapshot.aggregate else { throw HALError(operation: "aggregate gone", status: -4) }
            let proc = try hal.createIOProc(on: aggregate, block: io.makeBlock())
            box.update { $0.ioProc = proc }
            step = "streamUsage"
            if let flags = BusStreamUsage.inputFlags(
                inputCount: hal.streamCount(of: aggregate.id, scope: .input), tapStreamCount: tapCount) {
                try hal.setInputStreamUsage(flags, ioProc: proc, on: aggregate)
            }
            step = "bufferSize"
            try hal.setAggregateBufferFrameSize(frames, on: aggregate)
            // Read last and never fatal: a missing workgroup only means offload workers run
            // without joining it.
            return .ok(hal.ioWorkgroup(of: aggregate))
        } catch {
            return .failed(step: step)
        }
    }

    private func finishStageB(_ bus: Bus, _ g: Generation, _ result: StageResult<IOWorkgroup?>) {
        guard g.phase == .attaching, bus.next === g else { return }
        switch result {
        case .failed(let step): failBuild(bus, step: step, batch: g.batch); return
        case .ok(let workgroup): g.workgroup = workgroup
        }
        guard let chains else { continueAfterAttach(bus, g); return }
        // The generation stays in `attaching` until its plugins are loaded (or the runtime gives
        // up on them): the old generation keeps playing meanwhile.
        // L3 builds the bus without AU chains: a plugin may be what keeps failing the build.
        chains.prepare(core: g.core, key: bus.key, workgroup: g.workgroup, chainsEnabled: bus.level < .withoutAU) { [weak self] in
            self?.continueAfterAttach(bus, g)
        }
    }

    private func continueAfterAttach(_ bus: Bus, _ g: Generation) {
        guard g.phase == .attaching, bus.next === g else { return }
        let t = now()
        step: do {
            guard let old = bus.live else { break step }
            // A paused old core is copied while holding off its wake (the copy is not synchronised).
            if old.io.blocksRendered > 0, let idle = old.idle,
               idle.withPausedStable({ g.core.transplant(from: old.core) }) {
                break step
            }
            if old.io.blocksRendered > 0 {
                let token = UInt32(truncatingIfNeeded: g.number)
                if g.core.requestTransplant(from: old.core, token: token) {
                    g.transplantToken = token
                    g.phase = .awaitingTransplant
                    g.deadline = t + timing.transplantTimeout
                    return
                }
            } else {
                g.core.transplant(from: old.core)
            }
        }
        beginWarmUp(bus, g, t)
    }

    /// Sets the warm-up end, then job 3 starts the IO proc (gate 0). Warm-up is
    /// max(150 ms, longest lane delay, min(2 s, longest AU tail)) (design 7.3).
    private func beginWarmUp(_ bus: Bus, _ g: Generation, _ t: TimeInterval) {
        g.core.refreshPDC()
        let rate = g.io.sampleRate
        let laneFrames = g.core.lanes.map { $0.userDelayFrames + $0.processor.pdcFrames }.max() ?? 0
        let tail = min(timing.maxWarmUpTail, Double(g.core.auTailFrames()) / max(rate, 1))
        g.warmEnd = t + max(timing.minWarmUp, Double(laneFrames) / max(rate, 1) + 0.02, tail)
        g.core.setGate(0)
        g.phase = .starting
        let hal = self.hal
        let box = g.box
        submit({
            Self.stageC(hal: hal, box: box)
        }, completion: { [weak self] result in
            self?.finishStageC(bus, g, result)
        })
    }

    /// Job 3: start the IO proc.
    nonisolated private static func stageC(hal: any AudioHAL, box: BusResourceBox) -> StageResult<Void> {
        let held = box.snapshot
        guard let aggregate = held.aggregate, let proc = held.ioProc, !held.isStarted else { return .failed(step: "start") }
        do {
            try hal.start(aggregate, ioProc: proc)
            box.update { $0.isStarted = true }
            return .ok(())
        } catch {
            return .failed(step: "start")
        }
    }

    private func finishStageC(_ bus: Bus, _ g: Generation, _ result: StageResult<Void>) {
        guard g.phase == .starting, bus.next === g else { return }
        if case .failed(let step) = result { failBuild(bus, step: step, batch: g.batch); return }
        g.phase = .warming
        chains?.coreDidStartRendering(g.core)
        armSentinelWatch()
        armIdleWatch()
        let io = g.io
        let hal = self.hal
        sentinel.watch(
            id: g.uid, now: now(), taps: g.box.snapshot.taps,
            heartbeat: { io.heartbeat() },
            destroyTap: { tap in try? hal.destroyTap(tap) })
    }

    /// The build or start of `bus.next` (or of its ticket) failed: drop it, cancel the partners
    /// that were to switch together with it, and retry with backoff or climb the ladder.
    private func failBuild(_ bus: Bus, step: String, batch: Int?) {
        let t = now()
        let failedBatch = batch ?? bus.next?.batch
        dropNext(bus)
        bus.attempts += 1
        record(.buildFailed(bus.id, step: step, attempt: bus.attempts))
        if bus.attempts >= timing.maxAttempts {
            bus.attempts = 0
            setLevel(bus, bus.level.next, step: step, t)
        } else {
            bus.retryAt = t + timing.retryBackoff * Double(1 << (bus.attempts - 1))
        }
        guard let failedBatch else { return }
        // A member that failed must not leave the others to switch alone.
        for other in buses.values where other !== bus {
            if let n = other.next, n.batch == failedBatch, n.phase != .fading, n.phase != .live {
                dropNext(other)
                other.retryAt = max(other.retryAt, bus.retryAt)
            }
            if let b = other.building, b.batch == failedBatch {
                b.cancelled = true
                other.retryAt = max(other.retryAt, bus.retryAt)
            }
        }
    }

    /// Moves a bus to `level`. L1 to L3 rebuild the (reduced) plan after a backoff; L4 and L5
    /// stop building and tell the owner.
    private func setLevel(_ bus: Bus, _ level: BusLevel, step: String, _ t: TimeInterval) {
        bus.level = level
        bus.levelSince = t
        record(.degraded(bus.id, level))
        switch level {
        case .healthy:
            break
        case .rebuild, .reduced, .withoutAU:
            if level == .withoutAU {
                // The generation that plays now stops using its chains too (they keep their instances).
                for g in [bus.live, bus.next] { if let g { chains?.setChainsEnabled(false, core: g.core) } }
            }
            bus.failure = nil
            bus.wanted = bus.requested?.degraded(to: level) ?? bus.wanted
            bus.retryAt = t + timing.retryBackoff
        case .legacy:
            bus.failure = step
            record(.gaveUp(bus.id, step: step))
            record(.fallbackToLegacy(bus.id))
            handOff(bus, t) { [weak self] in self?.onFallbackToLegacy?(bus.key) }
        case .direct:
            bus.failure = step
            record(.direct(bus.id))
            handOff(bus, t) { [weak self] in self?.onDirect?(bus.key) }
        }
    }

    /// L4/L5 give the apps to the owner, so this bus must stop capturing them first (I6): the
    /// build and the successor are dropped, the live generation retires, and `action` runs once
    /// its taps are destroyed.
    private func handOff(_ bus: Bus, _ t: TimeInterval, _ action: @escaping () -> Void) {
        bus.building?.cancelled = true
        dropNext(bus)
        guard let l = bus.live else {
            if bus.retiring.isEmpty && bus.teardownsPending == 0 { action() } else { bus.pendingHandoff = action }
            return
        }
        bus.pendingHandoff = action
        l.core.setGate(0)
        l.phase = .retiring
        l.retireAt = t + timing.retireDelay
        bus.retiring.append(l)
        bus.live = nil
        releaseInternal(l)
        record(.removed(bus.id))
        kick()
    }

    private func runHandoff(_ bus: Bus) {
        guard bus.teardownsPending == 0, bus.retiring.allSatisfy({ $0.phase == .dead }), let action = bus.pendingHandoff else { return }
        bus.pendingHandoff = nil
        action()
    }

    /// While generations run, look at the sentinel's verdicts every `sentinelCheck` seconds and
    /// wake the pump when one failed (a steady bus has no other reason to tick).
    private func armSentinelWatch() {
        guard sentinelWork == nil else { return }
        sentinelWork = scheduler.schedule(after: timing.sentinelCheck) { [weak self] in
            guard let self else { return }
            self.sentinelWork = nil
            let running = self.buses.values.flatMap { [$0.live, $0.next].compactMap { $0 } }
            if running.contains(where: { self.sentinel.isFailed($0.uid) }) { self.kick() }
            if !running.isEmpty { self.armSentinelWatch() }
        }
    }

    // MARK: Idle suspension

    /// While generations run (and the setting is on), looks every `idleCheck` seconds at whether
    /// the live generation of each bus may pause its IO.
    private func armIdleWatch() {
        guard idleWork == nil, idleSuspensionEnabled else { return }
        idleWork = scheduler.schedule(after: timing.idleCheck) { [weak self] in
            guard let self else { return }
            self.idleWork = nil
            self.idlePass()
            if self.idleSuspensionEnabled, self.buses.values.contains(where: { $0.live != nil }) { self.armIdleWatch() }
        }
    }

    /// Never pause while a switch, a rebuild or a retire is in flight, while the bus is going
    /// away, or while an internal source (metronome, test signal) streams into this bus.
    private func idleBlocked(_ bus: Bus, _ l: Generation) -> Bool {
        if l.phase != .live || bus.next != nil || bus.building != nil || !bus.retiring.isEmpty { return true }
        if bus.wanted == nil || (bus.live?.plan != bus.wanted && bus.failure == nil) { return true }
        if bus.key == internalTarget, internalSource?.isStreaming == true { return true }
        // Let the AU and delay tails drain before the idle clock starts (capped for absurd tails).
        if l.io.silentRunSeconds < min(tailSeconds(l), 60) { return true }
        return false
    }

    private func idlePass() {
        let t = now()
        for bus in buses.values.sorted(by: { $0.key < $1.key }) {
            guard let l = bus.live else { continue }
            if l.idle?.resumeFailed == true || (!idleSuspensionEnabled && releaseIdle(l)) {
                // The resume failed: the aggregate is stopped for good. Un-mute and rebuild,
                // whether or not the setting is still on.
                for tap in l.box.snapshot.taps { try? hal.destroyTap(tap) }
                handleFrozenLive(bus, l, t)
                kick()
                continue
            }
            guard idleSuspensionEnabled else { continue }
            if idleBlocked(bus, l) {
                if let s = l.idle { s.resetIdleClock(); if s.isPaused { submit({ s.wake() }, completion: { _ in }) } }
                continue
            }
            let s = ensureIdle(l)
            if let epoch = s.evaluate(now: t, blocked: false) {
                submit({ s.pause(epoch: epoch) }, completion: { _ in })
            }
        }
    }

    private func ensureIdle(_ g: Generation) -> CaptureIdleSuspender {
        if let s = g.idle { return s }
        let held = g.box.snapshot
        let hal = self.hal, box = g.box, io = g.io
        let own = pid
        let taps = g.plan.taps
        let aggregate = held.aggregate, proc = held.ioProc
        let s = CaptureIdleSuspender(
            hal: hal, idleAfter: timing.idleAfter,
            captures: { pid in
                pid != own && taps.contains { tap in
                    switch tap.scope {
                    case .include(let pids): pids.contains(pid)
                    case .exclude(let pids, _): !pids.contains(pid)
                    }
                }
            },
            startIO: {
                guard let aggregate, let proc else { throw HALError(operation: "idle resume", status: -4) }
                try hal.start(aggregate, ioProc: proc)
            },
            stopIO: {
                guard let aggregate, let proc else { throw HALError(operation: "idle pause", status: -4) }
                try hal.stop(aggregate, ioProc: proc)
                // Armed while no callback runs, so even a pause that a wake undoes at once
                // restarts with a fade-in (the first block must never beat the flag).
                io.core.requestResumeFade()
            },
            onPausedChange: { paused in
                box.update { $0.isStarted = !paused }
                io.setSuspended(paused)
            })
        g.idle = s
        idleRegistry.add(s)
        return s
    }

    /// Setting turned off (or the generation goes away): resume and drop the suspender.
    /// Returns true when the resume failed: the aggregate stays stopped and stays suspended.
    @discardableResult
    private func releaseIdle(_ g: Generation) -> Bool {
        guard let s = g.idle else { return false }
        if s.isPaused { s.wake() }
        let failed = s.resumeFailed
        s.dispose()
        idleRegistry.remove(s)
        g.idle = nil
        if !failed { g.io.setSuspended(false) }
        return failed
    }

    // MARK: Internal source ownership

    private func tailSeconds(_ g: Generation) -> Double {
        Double(g.core.auTailFrames()) / max(g.io.sampleRate, 1)
    }

    /// Makes `g` the reader of the internal source when its bus is the target.
    private func claimInternal(_ bus: Bus, _ g: Generation) {
        guard let source = internalSource, bus.key == internalTarget, !g.claimedInternal else { return }
        g.claimedInternal = true
        source.setOwner(g.core.internalToken)
    }

    private func releaseInternal(_ g: Generation) {
        guard let source = internalSource, source.currentOwner == g.core.internalToken else { return }
        source.setOwner(0)
    }

    // MARK: Teardown

    /// Releases a generation's HAL objects on the executor. `completion` gets the number of
    /// failed teardown steps. A frozen generation's box has no taps and is not marked started,
    /// so teardown neither destroys its taps twice nor stops a possibly stuck aggregate.
    private func discard(_ g: Generation, bus: Bus? = nil, completion: (@MainActor (Int) -> Void)? = nil) {
        g.phase = .dead
        if let s = g.idle {
            s.dispose()
            idleRegistry.remove(s)
            g.idle = nil
        }
        store.detach(g.core)
        chains?.release(core: g.core)
        sentinel.unwatch(id: g.uid)
        releaseInternal(g)
        // The audio callback may still run until the IO proc is destroyed: the job keeps the
        // core, the IO and anything the core must keep alive until it is done.
        let keep: [AnyObject] = [g.core, g.io] + g.holds
        bus?.teardownsPending += 1
        teardown(g.box, keeping: keep, completion: { [weak self] errors in
            completion?(errors)
            if let bus {
                bus.teardownsPending -= 1
                self?.runHandoff(bus)
            }
        })
    }

    /// Drops the warming generation. When its transplant command may still be queued in the
    /// live core's mailbox, the live core keeps the dropped core alive (the command holds a raw
    /// pointer to it).
    private func dropNext(_ bus: Bus) {
        guard let n = bus.next else { return }
        if n.transplantToken != nil, let old = bus.live { old.holds.append(n.core) }
        discard(n, bus: bus)
        bus.next = nil
    }

    private func submit<T: Sendable>(_ work: @escaping @Sendable () -> T, completion: @escaping @MainActor (T) -> Void) {
        inFlight += 1
        halExecutor.run(work, completion: { [weak self] result in
            self?.inFlight -= 1
            completion(result)
        })
    }

    private func teardown(_ box: BusResourceBox, keeping: [AnyObject] = [], completion: (@MainActor (Int) -> Void)? = nil) {
        let hal = self.hal
        nonisolated(unsafe) let keep = keeping
        submit({
            var resources = box.takeAll()
            let errors = resources.teardown(using: hal).count
            withExtendedLifetime(keep) {}
            return errors
        }, completion: { count in completion?(count) })
    }

    /// A build that nobody wants any more (shutdown, cancelled): destroy whatever it made.
    private func orphan(_ box: BusResourceBox) { teardown(box) }

    // MARK: Log

    private func record(_ event: Event) {
        events.append(event)
        if events.count > Self.logLimit { events.removeFirst(events.count - Self.logLimit) }
        onEvent?(event)
    }

    private func log(_ command: GateCommand) {
        gateCommands.append(command)
        if gateCommands.count > Self.logLimit { gateCommands.removeFirst(gateCommands.count - Self.logLimit) }
    }
}

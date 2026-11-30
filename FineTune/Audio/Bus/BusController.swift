// FineTune/Audio/Bus/BusController.swift
// BetterTune: bus generation state machine (design 7.3 to 7.5, 8).
import AudioToolbox
import Foundation

/// Turns desired state (`BusPlannerInput`) into live HAL objects and keeps every change
/// glitch-free: one `Bus` per `BusKey`, each with a live generation, at most one warming
/// generation (`next`) and generations that are retiring.
///
/// ```
/// building -> awaitingTransplant -> warming (gate 0) -> ready -> live
///                                                          \-> fading (equal power, forced)
/// live -> retiring (gate 0, wait, teardown)
/// ```
///
/// Everything runs on the main actor against the injected `AudioHAL`, `EngineScheduling`
/// and clock, so tests drive time explicitly. HAL calls block here; production wraps the
/// controller's HAL traffic in the `bus-hal` queue (S6/S7).
///
/// Policies:
/// - Updates are debounced (`Timing.debounce`) and coalesced: only the latest plan matters.
/// - A bus that is building finishes first; the next plan becomes exactly one follow-up.
/// - Rebuilds start at most every `minRebuildInterval` per bus; more than `stormRebuilds`
///   in `stormWindow` enter settling mode (new follow-default apps stay in the rest tap).
/// - A rebuild of a bus whose only change is an unconfigured app starting or stopping is
///   idle priority: it waits for 300 ms of silence, at most `idleDeadline`.
/// - Buses started in the same tick switch together, so a re-route A to B hands over in
///   one tick. Removed buses retire after every started replacement has switched.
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
        var readyTimeout = 2.0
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
        var aggregateBufferFrames: UInt32 = 512
        var maxDelayMs = GroupMember.maxDelayMs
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
    }

    // MARK: Generation and bus state

    private final class Generation {
        enum Phase { case awaitingTransplant, warming, ready, fading, live, retiring }
        let number: Int
        let plan: BusPlan
        let core: BusCore
        let io: BusGenerationIO
        var resources: BusGenerationResources
        var phase: Phase
        var batch = 0
        var deadline: TimeInterval = 0
        var warmEnd: TimeInterval = 0
        var readySince: TimeInterval = 0
        var retireAt: TimeInterval = 0
        var fadeStart: TimeInterval = 0
        var transplantToken: UInt32?
        init(number: Int, plan: BusPlan, core: BusCore, io: BusGenerationIO, resources: BusGenerationResources, phase: Phase) {
            self.number = number
            self.plan = plan
            self.core = core
            self.io = io
            self.resources = resources
            self.phase = phase
        }
    }

    private final class Bus {
        let id: BusID
        let key: BusKey
        var live: Generation?
        var next: Generation?
        var retiring: [Generation] = []
        var wanted: BusPlan?
        var urgent = true
        var bypassBudget = false
        var wantedSince: TimeInterval = 0
        var lastStart: TimeInterval = -.infinity
        var starts: [TimeInterval] = []
        var attempts = 0
        var retryAt: TimeInterval = 0
        var failure: String?
        var generationCounter = 0
        init(id: BusID, key: BusKey) { self.id = id; self.key = key }
    }

    // MARK: Dependencies and state

    private let hal: any AudioHAL
    private let scheduler: any EngineScheduling
    private let now: () -> TimeInterval
    private let store: BusParamStore
    private let pid: Int32
    var timing: Timing

    private var buses: [BusKey: Bus] = [:]
    private var busCounter = 0
    private var batchCounter = 0
    private var lastInput: BusPlannerInput?
    private var committedInput: BusPlannerInput?
    private var lostDevices: Set<String> = []
    private var settlingUntil: TimeInterval = -.infinity
    private var commitWork: EngineScheduledWork?
    private var pumpWork: EngineScheduledWork?
    private var settleWork: EngineScheduledWork?

    private(set) var lastResult: BusPlanResult = .empty
    private(set) var events: [Event] = []
    private(set) var gateCommands: [GateCommand] = []
    var onEvent: ((Event) -> Void)?
    private static let logLimit = 1024

    init(
        hal: some AudioHAL, scheduler: some EngineScheduling, store: BusParamStore,
        timing: Timing = Timing(), pid: Int32 = ProcessInfo.processInfo.processIdentifier,
        now: @escaping () -> TimeInterval
    ) {
        self.hal = hal
        self.scheduler = scheduler
        self.store = store
        self.timing = timing
        self.pid = pid
        self.now = now
    }

    // MARK: Public API

    /// Desired state changed. Debounced; later calls inside the window replace the input.
    func update(_ input: BusPlannerInput) {
        lastInput = input
        guard commitWork == nil else { return }
        commitWork = scheduler.schedule(after: timing.debounce) { [weak self] in self?.commitNow() }
    }

    /// A device disappeared. Replans at once, without debounce or rebuild budget (design 8).
    func deviceLost(_ uid: String) {
        lostDevices.insert(uid)
        for bus in buses.values where [bus.live?.plan, bus.next?.plan, bus.wanted].contains(where: { $0?.devices.contains { $0.rawValue == uid } == true }) {
            bus.bypassBudget = true
        }
        commitWork?.cancel()
        commitNow()
    }

    /// A previously lost device is back: replan with the normal debounce.
    func deviceFound(_ uid: String) {
        guard lostDevices.remove(uid) != nil else { return }
        if commitWork == nil { commitWork = scheduler.schedule(after: timing.debounce) { [weak self] in self?.commitNow() } }
    }

    /// A member's sample rate changed. A running aggregate goes silent when this happens, so
    /// the generation is gated out in 3 ms, destroyed, and rebuilt at the new rate with no
    /// overlap (design 8).
    func sampleRateChanged(_ uid: String) {
        for bus in buses.values {
            let affected = [bus.live, bus.next].contains { $0?.plan.devices.contains { $0.rawValue == uid } == true }
            guard affected else { continue }
            if let n = bus.next { discard(n); bus.next = nil }
            if let l = bus.live {
                l.core.setGate(0)
                l.phase = .retiring
                l.retireAt = now() + timing.rateChangeGate
                bus.retiring.append(l)
                bus.live = nil
            }
            bus.attempts = 0
            bus.failure = nil
            bus.retryAt = 0
            bus.bypassBudget = true
            record(.coldRestart(bus.id))
        }
        kick()
    }

    /// Destroys every HAL object at once (app quit).
    func shutdown() {
        commitWork?.cancel(); commitWork = nil
        pumpWork?.cancel(); pumpWork = nil
        settleWork?.cancel(); settleWork = nil
        for bus in buses.values {
            for g in [bus.live, bus.next].compactMap({ $0 }) + bus.retiring { discard(g) }
            bus.live = nil; bus.next = nil; bus.retiring = []; bus.wanted = nil
        }
        buses.removeAll()
        lastInput = nil
    }

    var statuses: [BusStatus] {
        buses.values.sorted { $0.key < $1.key }.map {
            BusStatus(id: $0.id, key: $0.key, liveGeneration: $0.live?.number, pendingGeneration: $0.next?.number,
                      livePlan: $0.live?.plan, failure: $0.failure)
        }
    }

    /// True when no work is pending: nothing building, retiring or waiting to start.
    var isQuiescent: Bool {
        commitWork == nil && !needsPump
    }

    /// Live generation number per bus id (`BusID.rawValue`).
    var liveGenerationByBus: [String: Int] {
        Dictionary(buses.values.compactMap { b in b.live.map { (b.id.rawValue, $0.number) } }, uniquingKeysWith: { a, _ in a })
    }

    /// Forgets given-up failures and tries again (new user action or a device came back).
    func retryFailed() {
        for bus in buses.values where bus.failure != nil { bus.failure = nil; bus.attempts = 0; bus.retryAt = 0 }
        kick()
    }

    func core(for key: BusKey) -> BusCore? { buses[key]?.live?.core }
    func io(for key: BusKey) -> BusGenerationIO? { buses[key]?.live?.io }
    var livePlans: [BusPlan] { buses.values.compactMap { $0.live?.plan }.sorted { $0.key < $1.key } }

    // MARK: Commit

    private func commitNow() {
        commitWork = nil
        guard var input = lastInput else { return }
        let t = now()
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
            input.apps.removeAll { $0.route == .followDefault && !slotted.contains($0.identity) }
        }
        let result = BusPlanner.plan(input, previous: livePlans)
        lastResult = result
        let previous = committedInput
        committedInput = input

        var seen = Set<BusKey>()
        for plan in result.plans {
            seen.insert(plan.key)
            let bus = busFor(plan.key)
            guard bus.wanted != plan else { continue }
            bus.wanted = plan
            bus.wantedSince = t
            bus.urgent = isUrgent(bus: bus, plan: plan, input: input, previous: previous)
            bus.attempts = 0
            bus.failure = nil
            bus.retryAt = 0
        }
        for bus in buses.values where !seen.contains(bus.key) { bus.wanted = nil }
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

    // MARK: Pump

    private var needsPump: Bool {
        buses.values.contains { bus in
            if bus.next != nil || !bus.retiring.isEmpty { return true }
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
        for (key, bus) in buses where bus.wanted == nil && bus.live == nil && bus.next == nil && bus.retiring.isEmpty {
            buses.removeValue(forKey: key)
        }
        kick()
    }

    private func advance(_ bus: Bus, _ t: TimeInterval) {
        for g in bus.retiring where t >= g.retireAt {
            let errors = discard(g)
            record(.retired(bus.id, generation: g.number, teardownErrors: errors))
        }
        bus.retiring.removeAll { $0.phase == .retiring && t >= $0.retireAt }

        guard let n = bus.next else { return }
        if bus.wanted == nil { discard(n); bus.next = nil; return }
        switch n.phase {
        case .awaitingTransplant:
            var done = false
            if let old = bus.live, let token = n.transplantToken {
                _ = old.core.mailbox.drainEvents { rec in
                    if rec.kind == BusCoreMailbox.transplantDoneEvent && rec.tag == token { done = true }
                }
            }
            if !done && t >= n.deadline { record(.transplantTimedOut(bus.id)); done = true }
            if done {
                do { try beginWarmUp(n, t) } catch { failBuild(bus, step: "start", error: error) }
            }
        case .warming:
            if t >= n.warmEnd && n.io.blocksRendered >= 2 {
                n.phase = .ready
                n.readySince = t
            }
        case .fading:
            let x = min(1, (t - n.fadeStart) / timing.forcedFade)
            let newGate = Float(sin(x * Double.pi / 2)), oldGate = Float(cos(x * Double.pi / 2))
            n.core.setGate(newGate)
            bus.live?.core.setGate(oldGate)
            log(GateCommand(time: t, bus: bus.id, old: oldGate, new: newGate))
            if x >= 1 { n.core.setGate(1); bus.live?.core.setGate(0); finalizeSwitch(bus, mode: .forcedFade, t) }
        case .ready, .live, .retiring:
            break
        }
    }

    private func coordinateSwitches(_ t: TimeInterval) {
        let pending = buses.values.compactMap { b -> (Bus, Generation)? in b.next.map { (b, $0) } }
        for batch in Set(pending.map { $0.1.batch }).sorted() {
            let members = pending.filter { $0.1.batch == batch }
            let ready = members.filter { $0.1.phase == .ready }
            guard !ready.isEmpty, members.allSatisfy({ $0.1.phase == .ready || $0.1.phase == .fading }) else { continue }
            let since = ready.map { $0.1.readySince }.max() ?? t
            func silent(_ bus: Bus) -> Bool {
                guard let live = bus.live else { return true }
                return live.io.silentRunSeconds >= timing.silentWindow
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

    private func retireRemoved(_ t: TimeInterval) {
        let handoffPending = buses.values.contains { $0.next != nil || ($0.live == nil && $0.wanted != nil && $0.failure == nil) }
        guard !handoffPending else { return }
        for bus in buses.values where bus.wanted == nil {
            guard let l = bus.live else { continue }
            l.core.setGate(0)
            l.phase = .retiring
            l.retireAt = t + timing.retireDelay
            bus.retiring.append(l)
            bus.live = nil
            record(.removed(bus.id))
        }
    }

    private func startEligible(_ t: TimeInterval) {
        let all = buses.values.sorted { $0.key < $1.key }
        func needs(_ b: Bus) -> Bool { b.wanted != nil && b.live?.plan != b.wanted }
        func canStart(_ b: Bus) -> Bool { needs(b) && b.next == nil && b.retiring.isEmpty && b.failure == nil && t >= b.retryAt }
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
                    let idle = live.io.silentRunSeconds >= timing.idleSilence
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
            // A member that failed to build must not leave the others to switch alone.
            if members.contains(where: { $0.next == nil }) {
                let retry = members.map(\.retryAt).max() ?? t
                for m in members {
                    if let n = m.next { discard(n); m.next = nil; m.retryAt = max(m.retryAt, retry) }
                }
            }
        }
    }

    // MARK: Build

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
        bus.generationCounter += 1
        var failedStep = "build"
        do {
            let g = try build(bus, plan, number: bus.generationCounter, batch: batch, t, step: &failedStep)
            bus.next = g
            record(.buildStarted(bus.id, generation: g.number))
        } catch {
            failBuild(bus, step: failedStep, error: error)
        }
    }

    private func failBuild(_ bus: Bus, step: String, error: Error) {
        if let n = bus.next { discard(n); bus.next = nil }
        bus.attempts += 1
        record(.buildFailed(bus.id, step: step, attempt: bus.attempts))
        if bus.attempts >= timing.maxAttempts {
            bus.failure = step
            record(.gaveUp(bus.id, step: step))
        } else {
            bus.retryAt = now() + timing.retryBackoff * Double(1 << (bus.attempts - 1))
        }
    }

    private func build(_ bus: Bus, _ plan: BusPlan, number: Int, batch: Int, _ t: TimeInterval, step: inout String) throws -> Generation {
        var res = BusGenerationResources()
        var core: BusCore?
        do {
            step = "resolve"
            guard let clockID = hal.deviceID(forUID: plan.clock.rawValue) else { throw HALError(operation: "clock device", status: -1) }
            let rate = try hal.nominalSampleRate(of: clockID)
            let processMap = try processObjects()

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
                res.taps.append(tap)
                entries.append(AggregateTapEntry(uuid: tap.uuid, driftCompensation: planned.driftCompensation))
            }

            step = "createAggregate"
            let subDevices = plan.devices.enumerated().map { AggregateSubDevice(member: $0.element, driftCompensation: $0.offset > 0) }
            let name = BusAggregateName.make(pid: pid, bus: bus.id, generation: number)
            let aggregate = try hal.createAggregate(AggregateSpec(name: name, subDevices: subDevices, taps: entries))
            res.aggregate = aggregate

            step = "waitUntilReady"
            guard hal.waitUntilReady(aggregate, timeout: timing.readyTimeout) else { throw HALError(operation: "waitUntilReady", status: -2) }

            step = "core"
            let layout = LaneLayout.make(
                deviceUIDs: plan.devices.map(\.rawValue),
                streamChannelCounts: { uid in
                    let id = self.hal.deviceID(forUID: uid)
                    return [Int](repeating: 2, count: max(1, id.map { self.hal.streamCount(of: $0, scope: .output) } ?? 1))
                },
                preferredStereo: { _ in (0, 1) })
            let newCore = BusCore(
                config: BusCore.Config(sampleRate: rate, slotMap: plan.slotMap, layout: layout, maxDelayMs: timing.maxDelayMs),
                store: store)
            core = newCore
            newCore.setGate(0)
            let io = BusGenerationIO(core: newCore, sampleRate: rate)

            step = "createIOProc"
            res.ioProc = try hal.createIOProc(on: aggregate, block: io.makeBlock())

            step = "streamUsage"
            if let flags = BusStreamUsage.inputFlags(
                inputCount: hal.streamCount(of: AudioObjectID(aggregate.id), scope: .input), tapStreamCount: plan.taps.count) {
                try hal.setInputStreamUsage(flags, ioProc: res.ioProc!, on: aggregate)
            }
            step = "bufferSize"
            try hal.setAggregateBufferFrameSize(timing.aggregateBufferFrames, on: aggregate)

            let g = Generation(number: number, plan: plan, core: newCore, io: io, resources: res, phase: .warming)
            g.batch = batch
            step = "transplant"
            if let old = bus.live {
                if old.io.blocksRendered > 0 {
                    let token = UInt32(truncatingIfNeeded: number)
                    if newCore.requestTransplant(from: old.core, token: token) {
                        g.transplantToken = token
                        g.phase = .awaitingTransplant
                        g.deadline = t + timing.transplantTimeout
                        return g
                    }
                } else {
                    newCore.transplant(from: old.core)
                }
            }
            step = "start"
            try beginWarmUp(g, t)
            return g
        } catch {
            if let core { store.detach(core) }
            res.teardown(using: hal)
            throw error
        }
    }

    /// Starts the IO proc (gate 0) and sets the warm-up end: max(150 ms, longest lane delay).
    private func beginWarmUp(_ g: Generation, _ t: TimeInterval) throws {
        g.core.refreshPDC()
        let rate = g.io.sampleRate
        let laneFrames = g.core.lanes.map { $0.userDelayFrames + $0.processor.pdcFrames }.max() ?? 0
        g.warmEnd = t + max(timing.minWarmUp, Double(laneFrames) / max(rate, 1) + 0.02)
        g.core.setGate(0)
        if let aggregate = g.resources.aggregate, let proc = g.resources.ioProc, !g.resources.isStarted {
            try hal.start(aggregate, ioProc: proc)
            g.resources.isStarted = true
        }
        g.phase = .warming
    }

    private func processObjects() throws -> [BusProcessID: AudioObjectID] {
        var map: [BusProcessID: AudioObjectID] = [:]
        for object in try hal.processIDs() {
            if let pid = try? hal.processPID(of: object) { map[BusProcessID(pid)] = object }
        }
        return map
    }

    /// Releases a generation's HAL objects. Returns the number of failed teardown steps.
    @discardableResult
    private func discard(_ g: Generation) -> Int {
        store.detach(g.core)
        return g.resources.teardown(using: hal).count
    }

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

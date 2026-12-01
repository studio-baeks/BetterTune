// FineTune/Audio/Bus/BusEngineHost.swift
// BetterTune: everything `AudioEngine` needs to run the mix-bus engine, behind one seam.
//
// The engine describes the world as a `BusEngineState` (planner input plus DSP parameters);
// the host pushes the parameters into the `BusParamStore` (never into taps) and hands the
// planner input to the `BusController`. Tests build a host on `SimulatedHAL`; production
// builds one on `CoreAudioHAL`.
import Foundation
import os

/// Desired state of the bus engine, produced by `AudioEngine` from its own state.
nonisolated struct BusEngineState {
    var input = BusPlannerInput()
    var master = MasterDSPState()
    var lanes: [String: LaneDSPState] = [:]
    var apps: [BusAppIdentity: AppDSPState] = [:]
    /// Every Audio Unit chain passes audio dry (performance mode, "Bypass All Effects"). The
    /// stored chains stay as they are, so ending it restores them exactly.
    var auBypass = false
}

@MainActor
final class BusEngineHost {
    struct Dependencies {
        var hal: any AudioHAL
        var scheduler: any EngineScheduling
        var halExecutor: any BusHALExecutor
        var now: () -> TimeInterval
        var sentinel: BusSentinel
        /// Poll the sentinel from a real thread (production). Tests poll it on the simulated clock.
        var runSentinelThread: Bool
        /// Listen to HAL events (production; tests drive the host directly or pass a source).
        var eventSource: BusHALEventSource?
        /// Run the internal-source feeder on its own timer thread (production).
        var feederRunsOnTimer: Bool
        /// Loads the plugins of the chains; nil uses the real Audio Unit host.
        var slotBuilder: (any AUSlotBuilding)?

        @MainActor
        static func production() -> Dependencies {
            let hal = CoreAudioHAL()
            return Dependencies(
                hal: hal, scheduler: TaskEngineScheduler(), halExecutor: QueueBusHALExecutor(),
                now: { ProcessInfo.processInfo.systemUptime }, sentinel: BusSentinel(),
                runSentinelThread: true, eventSource: BusHALEventSource(hal: hal), feederRunsOnTimer: true,
                slotBuilder: nil)
        }
    }

    let store = BusParamStore()
    let controller: BusController
    let sentinel: BusSentinel
    /// Render instances of the Audio Unit chains of every core (design 9.7).
    let effects: BusEffectsRuntime
    private var sentinelThread: BusSentinelThread?
    private let feeder: BusInternalFeeder?
    private let feederRunsOnTimer: Bool
    private let logger = Logger(subsystem: "com.studiobaeks.BetterTune", category: "BusEngineHost")

    /// The bus that carries BetterTune's own sounds (the system bus), nil when there is none.
    private(set) var systemKey: BusKey?
    private(set) var lastState = BusEngineState()
    private(set) var isShutDown = false

    var onFallbackToLegacy: ((BusKey) -> Void)?
    var onDirect: ((BusKey) -> Void)?
    var onDefaultOutputChange: ((String?) -> Void)?
    /// The system bus appeared, vanished or changed; internal producers re-check their route.
    var onInternalRouteChanged: (() -> Void)?

    private var internalRender: BusInternalFeeder.Render?
    private var lastCanPlayInternal = false
    private var routeWork: EngineScheduledWork?
    private let scheduler: any EngineScheduling
    private let halExecutor: any BusHALExecutor

    init(_ deps: Dependencies) {
        scheduler = deps.scheduler
        halExecutor = deps.halExecutor
        sentinel = deps.sentinel
        let controller = BusController(
            hal: deps.hal, scheduler: deps.scheduler, store: store, halExecutor: deps.halExecutor,
            sentinel: deps.sentinel, now: deps.now)
        self.controller = controller
        effects = BusEffectsRuntime(store: store, scheduler: deps.scheduler,
                                    builder: deps.slotBuilder ?? AUHostSlotBuilder(quarantine: nil), now: deps.now)
        controller.chains = effects
        feeder = controller.internalSource.map { BusInternalFeeder(source: $0) }
        feederRunsOnTimer = deps.feederRunsOnTimer
        if deps.runSentinelThread {
            let thread = BusSentinelThread(sentinel: deps.sentinel)
            thread.start()
            sentinelThread = thread
        }
        controller.onFallbackToLegacy = { [weak self] key in self?.onFallbackToLegacy?(key) }
        controller.onDirect = { [weak self] key in self?.onDirect?(key) }
        controller.onDefaultOutputChange = { [weak self] uid in self?.onDefaultOutputChange?(uid) }
        controller.onEvent = { [weak self] _ in self?.refreshInternalRoute() }
        if let source = deps.eventSource { controller.listen(to: source) }
    }

    // MARK: State

    /// Pushes parameters into the store (only what changed) and replans.
    func apply(_ state: BusEngineState) {
        guard !isShutDown else { return }
        lastState = state
        store.updateMaster { if $0 != state.master { $0 = state.master } }
        for (uid, lane) in state.lanes where store.lane(uid) != lane {
            store.updateLane(uid) { $0 = lane }
        }
        for (identity, app) in state.apps where store.app(identity) != app {
            store.updateApp(identity) { $0 = app }
        }
        effects.setBypassAll(state.auBypass)
        effects.reconcileAll()
        let plan = BusPlanner.plan(state.input)
        systemKey = plan.plans.first { $0.role == .system }?.key
        controller.update(state.input)
        refreshInternalRoute()
    }

    /// Idle suspension of the buses' IO (Settings: pause when nothing plays).
    func setIdleSuspension(_ on: Bool) { controller.idleSuspensionEnabled = on }

    /// Destroys every HAL object at once and stops the helper threads.
    func shutdown(blocking: Bool = false) {
        guard !isShutDown else { return }
        isShutDown = true
        stopInternal()
        routeWork?.cancel(); routeWork = nil
        controller.shutdown()
        effects.shutdown()
        if blocking { halExecutor.drain() }
        sentinelThread?.stop()
        sentinelThread = nil
    }

    /// No HAL job is pending (teardown finished).
    var isQuiescent: Bool { controller.isQuiescent }
    /// Some bus still has a generation (live, building or retiring).
    var hasLivePlans: Bool { !controller.livePlans.isEmpty }
    /// Devices of every live bus, for "is this device in use by us" checks.
    var liveDeviceUIDs: Set<String> { Set(controller.livePlans.flatMap { $0.devices.map(\.rawValue) }) }

    // MARK: Internal source (metronome, test signal)

    var isInternalActive: Bool { internalRender != nil }

    /// True when the system bus is live, so internal sounds can reach the speakers through it.
    var canPlayInternal: Bool {
        guard let key = systemKey else { return false }
        return controller.io(for: key) != nil
    }

    /// Starts feeding `render` to the system bus. False when there is no live system bus.
    @discardableResult
    func startInternal(_ render: @escaping BusInternalFeeder.Render) -> Bool {
        guard !isShutDown, canPlayInternal, let feeder else { return false }
        internalRender = render
        controller.setInternalTarget(systemKey)
        updateFeederRouting()
        feeder.start(render: render, runsOnTimer: feederRunsOnTimer)
        scheduleRouteRefresh()
        return true
    }

    func stopInternal() {
        guard internalRender != nil else { return }
        internalRender = nil
        feeder?.stop()
        controller.setInternalTarget(nil)
    }

    /// Test hook: one feeder pass without the timer thread.
    func stepInternalFeeder() { updateFeederRouting(); feeder?.step() }

    var internalQueuedFrames: Int { controller.internalSource?.queuedFrames ?? 0 }

    private func updateFeederRouting() {
        guard let key = systemKey, let io = controller.io(for: key) else { return }
        feeder?.setRouting(sampleRate: io.sampleRate, cycleFrames: io.cycleFrames)
    }

    /// Keeps the internal target on the current system bus and the feeder on its rate.
    private func refreshInternalRoute() {
        let can = canPlayInternal
        defer { lastCanPlayInternal = can }
        guard internalRender != nil else {
            if can && !lastCanPlayInternal { onInternalRouteChanged?() }
            return
        }
        if !canPlayInternal {
            stopInternal()
            onInternalRouteChanged?()
            return
        }
        if controller.internalTarget != systemKey { controller.setInternalTarget(systemKey) }
        updateFeederRouting()
    }

    /// The rate and cycle of a rebuilt bus change without an event the host sees, so a low
    /// rate timer keeps the feeder routing current while sounds play.
    private func scheduleRouteRefresh() {
        routeWork?.cancel()
        routeWork = scheduler.schedule(after: 0.25) { [weak self] in
            guard let self, self.internalRender != nil else { return }
            self.refreshInternalRoute()
            self.scheduleRouteRefresh()
        }
    }
}

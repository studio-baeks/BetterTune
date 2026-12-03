// FineTune/Audio/Bus/BusMeterSampler.swift
// BetterTune: VU levels of the mix bus engine for the UI.
//
// The strips and master chains keep a peak that resets on read, so exactly one reader may take
// it. This sampler is that reader: while meters are being looked at and a bus is running it
// consumes the peaks at the VU interval, smooths them with the legacy tap model (`VULevel`) and
// stores the result. Rows read the stored levels any number of times without stealing.
import Foundation

/// The meter level model shared by the legacy taps and the bus sampler: exponential smoothing
/// of the raw peak, 0.3 per audio callback (~30 ms attack and decay).
nonisolated enum VULevel {
    static let smoothing: Float = 0.3
    /// Length of one audio callback the smoothing factor was tuned for (512 frames at 48 kHz).
    static let nominalCallback: TimeInterval = 512.0 / 48_000.0

    /// One smoothing step over `dt` seconds: the same curve as `dt / nominalCallback` callbacks.
    static func step(_ level: Float, raw: Float, dt: TimeInterval) -> Float {
        let callbacks = max(1, dt / nominalCallback)
        let factor = Float(1 - pow(Double(1 - smoothing), callbacks))
        return level + factor * (min(raw, 1) - level)
    }
}

@MainActor
final class BusMeterSampler {
    private unowned let controller: BusController
    private let scheduler: any EngineScheduling
    private let now: () -> TimeInterval
    private let interval: TimeInterval
    /// Sampling stops this long after the last read, so nothing ticks without a meter on screen.
    private let readerTimeout: TimeInterval

    private var work: EngineScheduledWork?
    private var lastTick: TimeInterval = 0
    private var lastRead: TimeInterval = -.infinity

    private var appLevels: [BusAppIdentity: Float] = [:]
    private var restLevels: [BusKey: Float] = [:]
    private var busLevels: [BusKey: Float] = [:]

    init(controller: BusController, scheduler: any EngineScheduling, now: @escaping () -> TimeInterval,
         interval: TimeInterval = DesignTokens.Timing.vuMeterUpdateInterval, readerTimeout: TimeInterval = 1.0) {
        self.controller = controller
        self.scheduler = scheduler
        self.now = now
        self.interval = interval
        self.readerTimeout = readerTimeout
    }

    var isSampling: Bool { work != nil }

    // MARK: Reads (never consume)

    func appLevel(_ identity: BusAppIdentity) -> Float { touch(); return appLevels[identity] ?? 0 }
    func restLevel(of key: BusKey) -> Float { touch(); return restLevels[key] ?? 0 }

    /// Level of what the buses play on `uid`: the master peak of the bus that has it as a member.
    func deviceLevel(_ uid: String) -> Float {
        touch()
        var level: Float = 0
        for plan in controller.livePlans where plan.devices.contains(where: { $0.rawValue == uid }) {
            level = max(level, busLevels[plan.key] ?? 0)
        }
        return level
    }

    // MARK: Sampling

    private func touch() {
        lastRead = now()
        guard work == nil, hasRunningBus else { return }
        lastTick = now()
        schedule()
    }

    private var hasRunningBus: Bool {
        controller.livePlans.contains { controller.io(for: $0.key)?.isSuspended == false }
    }

    private func schedule() {
        work = scheduler.schedule(after: interval) { [weak self] in self?.tick() }
    }

    private func tick() {
        work = nil
        let t = now()
        let dt = max(0, t - lastTick)
        lastTick = t
        var seenApps: Set<BusAppIdentity> = []
        var seenKeys: Set<BusKey> = []
        var anyRunning = false
        for plan in controller.livePlans {
            guard let core = controller.core(for: plan.key) else { continue }
            if controller.io(for: plan.key)?.isSuspended == false { anyRunning = true }
            seenKeys.insert(plan.key)
            busLevels[plan.key] = VULevel.step(busLevels[plan.key] ?? 0, raw: core.master.consumePeak(), dt: dt)
            if let rest = core.restStrip {
                restLevels[plan.key] = VULevel.step(restLevels[plan.key] ?? 0, raw: rest.consumePeak(), dt: dt)
            }
            for strip in core.strips {
                let id = strip.identity
                seenApps.insert(id)
                appLevels[id] = VULevel.step(appLevels[id] ?? 0, raw: strip.consumePeak(), dt: dt)
            }
        }
        appLevels = appLevels.filter { seenApps.contains($0.key) }
        restLevels = restLevels.filter { seenKeys.contains($0.key) }
        busLevels = busLevels.filter { seenKeys.contains($0.key) }

        let settled = appLevels.values.allSatisfy { $0 < 0.001 } && busLevels.values.allSatisfy { $0 < 0.001 }
        if (!anyRunning && settled) || t - lastRead > readerTimeout {
            stop()
        } else {
            schedule()
        }
    }

    /// Stops sampling and forgets the levels (bus gone, host shut down, nobody reading).
    func stop() {
        work?.cancel(); work = nil
        appLevels.removeAll(); restLevels.removeAll(); busLevels.removeAll()
    }
}

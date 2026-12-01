// FineTuneTests/BusControllerScenarioTests.swift
// Design 8 lifecycle scenarios and seeded random storms against SimulatedHAL.
import AudioToolbox
import Foundation
import Testing
@testable import FineTune

@MainActor
final class BusRig {
    struct AppSpec {
        var pids: [Int32]
        var route: BusAppRoute = .followDefault
        var configured = false
        var amplitude: Float = 0.2
        var recent = false
    }

    let clock = SimClock()
    let hal: SimulatedHAL
    let scheduler: SimScheduler
    let store = BusParamStore()
    let controller: BusController
    let sentinel = BusSentinel()
    private(set) var apps: [String: AppSpec] = [:]
    private(set) var devices: [String] = []
    private(set) var defaultUID: String
    var directApps: Set<String> = []
    var autoDirect: Set<String> = []
    var activeGroup: [String]?
    var protected: Set<String> = []
    private(set) var log: [(time: TimeInterval, event: BusController.Event)] = []
    private(set) var everMembers: Set<String> = []
    private(set) var violations: [String] = []

    init(devices: [String] = ["spk"], seed: UInt64 = 1, errorRate: Double = 0,
         halExecutor: some BusHALExecutor = InlineBusHALExecutor(), pollSentinel: Bool = true) {
        var config = SimulatedHAL.Config()
        config.seed = seed
        config.errorRate = errorRate
        hal = SimulatedHAL(clock: clock, config: config)
        scheduler = SimScheduler(clock: clock)
        self.devices = devices
        defaultUID = devices[0]
        for d in devices { hal.addDevice(d) }
        hal.setDefault(defaultUID)
        controller = BusController(
            hal: hal, scheduler: scheduler, store: store, pid: 4242, halExecutor: halExecutor, sentinel: sentinel,
            now: { [clock] in clock.now })
        if pollSentinel {
            _ = clock.addTicker(firstDue: 0.1, period: 0.1) { [sentinel] t in sentinel.poll(now: t) }
        }
        controller.onEvent = { [unowned self] e in log.append((clock.now, e)) }
        hal.startMonitor()
    }

    // MARK: Input

    private func playsTo(_ spec: AppSpec) -> String? {
        if let d = spec.route.explicitDevices?.sorted().first(where: { devices.contains($0) }) { return d }
        return devices.contains(defaultUID) ? defaultUID : nil
    }

    private func buildInput() -> BusPlannerInput {
        var input = BusPlannerInput(
            devices: devices.map { BusDeviceInfo(uid: $0, transport: $0 == "bt" ? .bluetooth : .builtIn) },
            defaultOutputUID: devices.contains(defaultUID) ? defaultUID : nil,
            activeGroup: activeGroup.map { BusGroupInput(memberUIDs: $0.filter(devices.contains)) },
            directApps: Set(directApps.map(BusAppIdentity.init)),
            autoDirectApps: Set(autoDirect.map(BusAppIdentity.init)),
            protectedDevices: protected)
        for (name, spec) in apps.sorted(by: { $0.key < $1.key }) {
            input.apps.append(BusAppInput(
                identity: BusAppIdentity(name), processIDs: spec.pids, route: spec.route,
                playsToDeviceUID: playsTo(spec), isConfigured: spec.configured, hasRecentAudio: spec.recent))
        }
        return input
    }

    /// Pushes the model to the simulator (processes) and the controller (debounced plan input).
    func sync() {
        for (_, spec) in apps {
            for pid in spec.pids {
                if let d = playsTo(spec) {
                    hal.addProcess(pid: pid, bundle: "app\(pid)", device: d, amplitude: spec.amplitude)
                    hal.setAmplitude(pid: pid, spec.amplitude)
                    hal.moveProcess(pid: pid, to: d)
                }
            }
        }
        controller.update(buildInput())
    }

    func setApp(_ name: String, pids: [Int32]? = nil, _ change: ((inout AppSpec) -> Void)? = nil) {
        var spec = apps[name] ?? AppSpec(pids: pids ?? [Int32(10 + apps.count)])
        if let pids { spec.pids = pids }
        change?(&spec)
        apps[name] = spec
        sync()
    }

    func removeApp(_ name: String) {
        guard let spec = apps.removeValue(forKey: name) else { return }
        for pid in spec.pids { hal.removeProcess(pid: pid) }
        sync()
    }

    func setDefault(_ uid: String) { defaultUID = uid; hal.setDefault(uid); sync() }

    func loseDevice(_ uid: String, notify: Bool = true) {
        hal.removeDevice(uid)
        devices.removeAll { $0 == uid }
        if defaultUID == uid, let d = devices.first { defaultUID = d; hal.setDefault(d) }
        controller.update(buildInput())
        if notify { controller.deviceLost(uid) }
        sync()
    }

    func restoreDevice(_ uid: String) {
        if hal.deviceID(forUID: uid) == nil { hal.reviveDevice(uid) }
        if !devices.contains(uid) { devices.append(uid) }
        controller.deviceFound(uid)
        sync()
    }

    // MARK: Time and invariants

    /// Runs logical time in 50 ms steps, checking the invariants after each step.
    func run(_ seconds: Double, check: Bool = true) {
        var left = seconds
        while left > 1e-9 {
            let step = min(0.05, left)
            clock.run(for: step)
            left -= step
            if check { checkInvariants() }
        }
    }

    func settle(maxSeconds: Double = 60) {
        var t = 0.0
        while t < maxSeconds && !controller.isQuiescent { run(0.1); t += 0.1 }
        run(0.3)
    }

    private func note(_ s: String) { if violations.count < 20 { violations.append("t=\(clock.now) \(s)") } }

    func checkInvariants() {
        let live = controller.liveGenerationByBus
        let aggregates = hal.liveAggregates
        for a in aggregates { for s in a.spec.subDevices { everMembers.insert(s.member.rawValue) } }
        // At most 2 generations per bus.
        var generations: [String: Int] = [:]
        for a in aggregates { if let bg = hal.busGeneration(of: a) { generations[bg.bus, default: 0] += 1 } }
        for (bus, n) in generations where n > 2 { note("bus \(bus) has \(n) generations") }
        // No process read by two live-generation taps; at most one tap per generation.
        var byProcess: [AudioObjectID: [(bus: String, gen: Int)]] = [:]
        for tap in hal.liveTaps {
            guard let agg = tap.aggregate, let a = hal.liveAggregates.first(where: { $0.id == agg }), let bg = hal.busGeneration(of: a) else { continue }
            for p in hal.capturedProcesses(by: tap) { byProcess[p, default: []].append((bg.bus, bg.generation)) }
        }
        for (p, owners) in byProcess {
            let liveOwners = owners.filter { live[$0.bus] == $0.gen }
            if liveOwners.count > 1 { note("process \(p) read by live taps \(liveOwners) plans \(controller.livePlans.map { "\($0.key) taps=\($0.taps.map { "\($0.source):\($0.scope)" })" })") }
            let keys = owners.map { "\($0.bus)#\($0.gen)" }
            if Set(keys).count != keys.count { note("process \(p) read twice by one generation") }
            if controller.isQuiescent && owners.count > 1 { note("process \(p) double captured at rest") }
        }
        // Containment.
        let outside = hal.writeLog.writes(outside: everMembers)
        if !outside.isEmpty { note("writes outside bus: \(outside)") }
        if !hal.writeViolations.isEmpty { note("write violations \(hal.writeViolations)") }
        for a in aggregates {
            for s in a.spec.subDevices where protected.contains(s.member.rawValue) { note("protected device in aggregate") }
        }
        for tap in hal.liveTaps where protected.contains(tap.spec.source.rawValue) { note("protected device as tap source") }
        // Forced fades are equal power.
        for c in controller.gateCommands where abs(c.old * c.old + c.new * c.new - 1) > 1e-4 { note("gate pair not equal power \(c)") }
    }

    func switchEvents(_ bus: BusID? = nil) -> [(time: TimeInterval, event: BusController.Event)] {
        log.filter { if case .switched(let b, _, _) = $0.event { return bus == nil || b == bus } else { return false } }
    }

    func count(_ match: (BusController.Event) -> Bool) -> Int { log.filter { match($0.event) }.count }
    var builds: Int { count { if case .buildStarted = $0 { return true } else { return false } } }
}

@Suite("BusController scenarios")
@MainActor
struct BusControllerScenarioTests {
    private func expectClean(_ rig: BusRig, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(rig.violations.isEmpty, "\(rig.violations)", sourceLocation: sourceLocation)
    }

    @Test("cold start builds one bus with a rest tap and no hardware writes")
    func coldStart() {
        let rig = BusRig()
        rig.setApp("music", pids: [10])
        rig.run(1)
        #expect(rig.controller.statuses.count == 1)
        #expect(rig.controller.livePlans.first?.slotCount == 0)
        #expect(rig.hal.liveTaps.count == 1)
        #expect(rig.hal.liveAggregates.count == 1)
        #expect(rig.hal.rawLevel("spk") == 0)
        #expect(rig.hal.writeLog.writtenDeviceUIDs.isEmpty)
        let flags = rig.hal.liveAggregates[0].hardwareInputsOff
        #expect(flags, "hardware inputs must be switched off")
        if case .switched(_, _, let mode)? = rig.switchEvents().first?.event { #expect(mode == .cold) } else { Issue.record("no switch") }
        expectClean(rig)
    }

    @Test("rest tap absorbs app start and stop without HAL work")
    func restAbsorbs() {
        let rig = BusRig()
        rig.setApp("music", pids: [10])
        rig.run(1)
        let calls = rig.hal.callLog.count
        rig.setApp("browser", pids: [11])
        rig.run(1)
        rig.setApp("browser") { $0.amplitude = 0 }
        rig.run(1)
        rig.removeApp("browser")
        rig.run(1)
        #expect(rig.hal.callLog.count == calls)
        #expect(rig.builds == 1)
        expectClean(rig)
    }

    @Test("promotion to a slot is one rebuild without an audible gap")
    func promotion() {
        let rig = BusRig()
        rig.setApp("music", pids: [10])
        rig.run(3)
        let before = rig.builds
        rig.setApp("music") { $0.configured = true }
        rig.settle()
        #expect(rig.builds == before + 1)
        #expect(rig.controller.livePlans.first?.slotCount == 1)
        #expect(rig.hal.liveAggregates.count == 1)
        #expect(rig.hal.liveTaps.count == 2)
        if case .switched(_, _, let mode)? = rig.switchEvents().last?.event { #expect(mode == .forcedFade) }
        #expect(rig.hal.longestGap(device: "spk", after: 4) < 0.05, "gap \(rig.hal.longestGap(device: "spk", after: 4))")
        expectClean(rig)
    }

    @Test("silent source switches inside a silent window without fading")
    func silentWindow() {
        let rig = BusRig()
        rig.setApp("music", pids: [10]) { $0.amplitude = 0 }
        rig.run(3)
        rig.setApp("music") { $0.configured = true }
        rig.settle()
        if case .switched(_, _, let mode)? = rig.switchEvents().last?.event { #expect(mode == .silentWindow) } else { Issue.record("no switch") }
        expectClean(rig)
    }

    @Test("forced fade commands are equal power")
    func forcedFade() {
        let rig = BusRig()
        rig.setApp("music", pids: [10])
        rig.run(3)
        rig.setApp("music") { $0.configured = true }
        rig.settle()
        let fades = rig.controller.gateCommands.filter { $0.old > 0 && $0.new > 0 }
        #expect(fades.count >= 3)
        for c in fades { #expect(abs(c.old * c.old + c.new * c.new - 1) < 1e-5) }
        #expect(rig.controller.gateCommands.last.map { $0.new == 1 && $0.old < 1e-6 } == true)
        expectClean(rig)
    }

    @Test("re-routing an app switches both buses in the same tick")
    func reroute() {
        let rig = BusRig(devices: ["spk", "bt"])
        rig.setApp("music", pids: [10]) { $0.configured = true }
        rig.setApp("video", pids: [11]) { $0.configured = true }
        rig.run(3)
        rig.setApp("music") { $0.route = .device("bt") }
        rig.settle()
        #expect(rig.controller.livePlans.count == 2)
        let last = rig.switchEvents().suffix(2)
        #expect(last.count == 2 && last.first?.time == last.last?.time, "\(last.map(\.time))")
        let bt = rig.controller.livePlans.first { $0.devices.map(\.rawValue) == ["bt"] }
        #expect(bt?.tap(for: BusAppIdentity("music")) != nil)
        expectClean(rig)
    }

    @Test("group on and off replaces the system bus make-before-break")
    func group() {
        let rig = BusRig(devices: ["spk", "bt"])
        rig.setApp("music", pids: [10]) { $0.configured = true }
        rig.run(3)
        rig.activeGroup = ["spk", "bt"]
        rig.sync()
        rig.settle()
        #expect(rig.controller.livePlans.map { $0.key.members } == [["bt", "spk"]])
        #expect(rig.hal.liveAggregates.count == 1)
        rig.activeGroup = nil
        rig.sync()
        rig.settle()
        #expect(rig.controller.livePlans.map { $0.key.members } == [["spk"]])
        #expect(rig.hal.liveAggregates.count == 1)
        expectClean(rig)
    }

    @Test("member loss rebuilds at once and rejoin follows")
    func memberLossRejoin() {
        let rig = BusRig(devices: ["spk", "bt"])
        rig.activeGroup = ["spk", "bt"]
        rig.setApp("music", pids: [10]) { $0.configured = true }
        rig.settle()
        #expect(rig.controller.livePlans.first?.devices.count == 2)
        let lostAt = rig.clock.now
        rig.loseDevice("bt")
        rig.run(0.5)
        #expect(rig.log.contains { $0.time >= lostAt && { if case .buildStarted = $0.event { return true } else { return false } }($0) })
        rig.settle()
        #expect(rig.controller.livePlans.map { $0.key.members } == [["spk"]])
        rig.restoreDevice("bt")
        rig.settle()
        #expect(rig.controller.livePlans.map { $0.key.members } == [["bt", "spk"]])
        expectClean(rig)
    }

    @Test("losing the clock device moves the system bus to the new default")
    func clockLoss() {
        let rig = BusRig(devices: ["spk", "bt"])
        rig.setApp("music", pids: [10]) { $0.configured = true }
        rig.settle()
        rig.loseDevice("spk")
        rig.settle()
        #expect(rig.controller.livePlans.map { $0.key.members } == [["bt"]])
        #expect(rig.hal.liveAggregates.count == 1)
        expectClean(rig)
    }

    @Test("sample-rate change rebuilds without overlap at the new rate")
    func rateChange() {
        let rig = BusRig()
        rig.setApp("music", pids: [10]) { $0.configured = true }
        rig.settle()
        let oldGen = rig.controller.liveGenerationByBus.values.first
        rig.hal.setRate("spk", 16_000)
        rig.controller.sampleRateChanged("spk")
        var maxAggregates = 0
        for _ in 0..<100 { rig.run(0.05); maxAggregates = max(maxAggregates, rig.hal.liveAggregates.count) }
        rig.settle()
        #expect(maxAggregates <= 1)
        #expect(rig.controller.liveGenerationByBus.values.first != oldGen)
        #expect(rig.controller.io(for: rig.controller.livePlans[0].key)?.sampleRate == 16_000)
        #expect(rig.log.contains { if case .coldRestart = $0.event { return true } else { return false } })
        expectClean(rig)
    }

    @Test("a rate notification for the rate already running does not restart the bus")
    func duplicateRateNotification() {
        let rig = BusRig()
        rig.setApp("music", pids: [10]) { $0.configured = true }
        rig.settle()
        let gen = rig.controller.liveGenerationByBus.values.first
        rig.controller.sampleRateChanged("spk")
        rig.run(1)
        rig.settle()
        #expect(rig.controller.liveGenerationByBus.values.first == gen)
        #expect(!rig.log.contains { if case .coldRestart = $0.event { return true } else { return false } })
    }

    @Test("direct apps are never captured and protected devices are never written")
    func directAndProtected() {
        let rig = BusRig(devices: ["spk", "umc"])
        rig.directApps = ["daw"]
        rig.autoDirect = ["recorder"]
        rig.protected = ["umc"]
        rig.setApp("daw", pids: [20]) { $0.route = .device("umc") }
        rig.setApp("recorder", pids: [21])
        rig.setApp("music", pids: [10]) { $0.configured = true }
        rig.setApp("player", pids: [30]) { $0.route = .device("umc"); $0.configured = true }
        rig.run(2)
        rig.settle()
        for tap in rig.hal.liveTaps {
            let captured = rig.hal.capturedProcesses(by: tap)
            for pid in [20, 21] { #expect(!captured.contains(AudioObjectID(1000 + pid))) }
        }
        #expect(rig.hal.liveAggregates.allSatisfy { !$0.spec.subDevices.contains { $0.member.rawValue == "umc" } })
        #expect(rig.hal.writeLog.writtenDeviceUIDs.isEmpty)
        expectClean(rig)
    }

    @Test("a direct app that starts audio after the build leaves the rest tap without waiting for idle")
    func directAppAppearsLate() {
        let rig = BusRig()
        rig.directApps = ["daw"]
        rig.setApp("daw", pids: [])
        rig.setApp("music", pids: [10])
        rig.settle()
        rig.setApp("music") { $0.configured = true }
        rig.settle()
        let builds = rig.builds
        rig.setApp("daw", pids: [20])
        rig.run(1.5)  // far below idleDeadline (10 s); the music app keeps playing
        #expect(rig.builds == builds + 1, "the exclusion rebuild is urgent")
        rig.settle()
        let dawObject = AudioObjectID(1000 + 20)
        for tap in rig.hal.liveTaps { #expect(!rig.hal.capturedProcesses(by: tap).contains(dawObject)) }
    }

    @Test("storms are debounced and rebuilds are budgeted")
    func storm() {
        let rig = BusRig()
        for i in 0..<20 { rig.setApp("a\(i)", pids: [Int32(100 + i)]) { $0.configured = true }; rig.run(0.01) }
        rig.run(2)
        #expect(rig.builds == 1, "builds \(rig.builds)")
        for i in 0..<12 {
            rig.setApp("late\(i)", pids: [Int32(200 + i)]) { $0.configured = true }
            rig.run(0.6)
        }
        rig.settle()
        let starts = rig.log.compactMap { e -> TimeInterval? in if case .buildStarted = e.event { return e.time } else { return nil } }
        for (a, b) in zip(starts, starts.dropFirst()) { #expect(b - a >= 2 - 1e-9, "rebuilds \(b - a) s apart") }
        #expect(rig.count { $0 == .settlingEntered } >= 1)
        expectClean(rig)
    }

    @Test("settling keeps direct apps excluded from the rest tap")
    func settlingKeepsDirectExcluded() {
        let rig = BusRig()
        rig.directApps = ["amp"]
        rig.setApp("amp", pids: [50])
        rig.setApp("music", pids: [10]) { $0.configured = true }
        rig.settle()
        for i in 0..<12 {
            rig.setApp("late\(i)", pids: [Int32(200 + i)]) { $0.configured = true }
            rig.run(0.6)
        }
        #expect(rig.count { $0 == .settlingEntered } >= 1)
        rig.run(12)
        rig.settle()
        for tap in rig.hal.liveTaps { #expect(!rig.hal.capturedProcesses(by: tap).contains(AudioObjectID(1000 + 50))) }
    }

    @Test("every HAL failure step converges to a live bus or a reported failure with no leaks")
    func failureSweep() {
        for n in 0..<14 {
            let rig = BusRig(seed: UInt64(n))
            rig.setApp("music", pids: [10]) { $0.configured = true }
            rig.hal.failCall(atIndex: n)
            rig.settle(maxSeconds: 40)
            let status = rig.controller.statuses.first
            #expect(status?.liveGeneration != nil || status?.failure != nil, "call \(n)")
            rig.controller.shutdown()
            #expect(rig.hal.liveObjectCount == 0, "call \(n) leaked \(rig.hal.liveObjectCount)")
            expectClean(rig)
        }
    }

    @Test("persistent failure gives up and leaves no HAL objects")
    func persistentFailure() {
        for call in ["createTap", "createAggregate", "createIOProc", "start", "waitUntilReady", "setAggregateBufferFrameSize"] {
            let rig = BusRig()
            rig.hal.failAlways(call)
            rig.setApp("music", pids: [10]) { $0.configured = true }
            rig.settle(maxSeconds: 40)
            #expect(rig.controller.statuses.first?.failure != nil, "\(call)")
            #expect(rig.hal.liveObjectCount == 0, "\(call) leaked")
            rig.hal.clearFailures()
            rig.controller.retryFailed()
            rig.settle()
            #expect(rig.controller.statuses.first?.liveGeneration != nil, "\(call) retry")
            rig.controller.shutdown()
            #expect(rig.hal.liveObjectCount == 0)
        }
    }

    @Test("a failed follow-up rebuild keeps the live generation until the ladder hands the apps over")
    func failedRebuildKeepsLive() {
        let rig = BusRig()
        rig.setApp("music", pids: [10])
        rig.settle()
        rig.hal.failAlways("createAggregate")
        rig.setApp("music") { $0.configured = true }
        rig.run(1.2)
        #expect(rig.controller.statuses.first?.liveGeneration != nil)
        #expect(rig.hal.liveAggregates.count == 1)
        #expect(rig.hal.liveTaps.count == 1)
        rig.settle(maxSeconds: 40)
        #expect(rig.controller.statuses.first?.level == .legacy)
        #expect(rig.controller.statuses.first?.failure == "createAggregate")
        #expect(rig.controller.statuses.first?.liveGeneration == nil)
        #expect(rig.hal.liveObjectCount == 0)
        expectClean(rig)
    }

    @Test("tap descriptions are immutable and tap-list changes stall the aggregate")
    func simulatorMeasurements() throws {
        let rig = BusRig()
        rig.setApp("music", pids: [10]) { $0.configured = true }
        rig.settle()
        let tap = TapHandle(id: rig.hal.liveTaps[0].id, uuid: rig.hal.liveTaps[0].spec.uuid)
        #expect(throws: HALError.self) { try rig.hal.mutateTap(tap) }
        let aggregate = AggregateHandle(id: rig.hal.liveAggregates[0].id)
        let before = rig.hal.liveAggregates[0].callbacks
        try rig.hal.setTapList([], on: aggregate)
        let calls = rig.hal.liveAggregates[0].callbacks
        rig.clock.run(for: 0.08)
        #expect(rig.hal.liveAggregates[0].callbacks == calls, "stalled")
        rig.clock.run(for: 0.1)
        #expect(rig.hal.liveAggregates[0].callbacks > calls)
        #expect(calls >= before)
    }

    // MARK: Seeded storms

    @Test("random event storms keep every invariant", arguments: Array(0..<400))
    func randomStorm(seed: Int) {
        var rng = SplitMix64(seed: UInt64(seed) &* 7919 &+ 13)
        let rig = BusRig(devices: ["spk", "bt", "usb"], seed: UInt64(seed), errorRate: seed % 5 == 0 ? 0.02 : 0)
        rig.protected = seed % 7 == 0 ? ["usb"] : []
        let names = ["a", "b", "c", "d", "e", "f"]
        var nextPid: Int32 = 50
        var lost: Set<String> = []
        for _ in 0..<(18 + Int(rng.next() % 12)) {
            let name = names[Int(rng.next() % UInt64(names.count))]
            switch rng.next() % 14 {
            case 0, 1:
                nextPid += 1
                rig.setApp(name, pids: [nextPid]) { $0.configured = rng.next() % 2 == 0 }
            case 2: rig.removeApp(name)
            case 3: if rig.apps[name] != nil { rig.setApp(name) { $0.configured.toggle() } }
            case 4: if rig.apps[name] != nil { rig.setApp(name) { $0.amplitude = $0.amplitude > 0 ? 0 : 0.2 } }
            case 5:
                if rig.apps[name] != nil {
                    let routes: [BusAppRoute] = [.followDefault, .device("bt"), .device("spk"), .deviceSet(["spk", "bt"]), .device("usb")]
                    rig.setApp(name) { $0.route = routes[Int(rng.next() % UInt64(routes.count))] }
                }
            case 6:
                if rig.directApps.contains(name) { rig.directApps.remove(name) } else { rig.directApps.insert(name) }
                rig.sync()
            case 7: rig.activeGroup = rig.activeGroup == nil ? ["spk", "bt"] : nil; rig.sync()
            case 8:
                if lost.contains("bt") { rig.restoreDevice("bt"); lost.remove("bt") } else { rig.loseDevice("bt"); lost.insert("bt") }
            case 9:
                if rig.controller.livePlans.contains(where: { $0.devices.contains { $0.rawValue == "spk" } }) {
                    rig.hal.setRate("spk", rig.hal.config.sampleRate * (rng.next() % 2 == 0 ? 2 : 1))
                    rig.controller.sampleRateChanged("spk")
                }
            case 10: break
            case 11: if rig.devices.contains("usb") { rig.setDefault(rig.defaultUID == "usb" ? "spk" : "usb") }
            default: break
            }
            rig.run(Double(rng.next() % 1500) / 1000 + 0.05)
        }
        rig.hal.clearFailures()
        if lost.contains("bt") { rig.restoreDevice("bt") }
        rig.sync()
        rig.controller.retryFailed()
        rig.settle()
        // Final convergence: after quiescence the live plans are what the planner wants.
        var tries = 0
        while tries < 3 && rig.controller.statuses.contains(where: { $0.failure != nil }) {
            rig.controller.retryFailed(); rig.settle(); tries += 1
        }
        if rig.controller.statuses.allSatisfy({ $0.failure == nil }) {
            #expect(rig.controller.livePlans == rig.controller.lastResult.plans, "seed \(seed) did not converge")
        }
        rig.controller.shutdown()
        #expect(rig.hal.liveObjectCount == 0, "seed \(seed) leaked")
        #expect(rig.violations.isEmpty, "seed \(seed): \(rig.violations.prefix(2))")
    }
}

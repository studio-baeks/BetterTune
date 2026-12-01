// FineTuneTests/BusEngineS6S7Tests.swift
// S6 (stream layout, HAL events) and S7 (HAL executor, sentinel, ladder, AU tails, relabel)
// against SimulatedHAL. No wall-clock sleeps, no real taps or aggregates.
import AudioToolbox
import Foundation
import Synchronization
import Testing
import os
@testable import FineTune

/// Holds jobs until the test releases them, so the controller can be observed between a
/// job's submission and its completion.
nonisolated final class ManualBusHALExecutor: BusHALExecutor, @unchecked Sendable {
    private var jobs: [() -> Void] = []
    var pending: Int { jobs.count }

    func run<T: Sendable>(_ work: @escaping @Sendable () -> T, completion: @escaping @MainActor (T) -> Void) {
        jobs.append {
            let result = work()
            MainActor.assumeIsolated { completion(result) }
        }
    }

    @discardableResult
    func runNext() -> Bool {
        guard !jobs.isEmpty else { return false }
        jobs.removeFirst()()
        return true
    }

    func drain() { while runNext() {} }
}

/// Runs each job's work but keeps its main-actor completion back until told (a quit before the
/// run loop gets to it).
nonisolated final class WorkOnlyBusHALExecutor: BusHALExecutor, @unchecked Sendable {
    private var jobs: [() -> Void] = []
    private(set) var completions: [() -> Void] = []

    func run<T: Sendable>(_ work: @escaping @Sendable () -> T, completion: @escaping @MainActor (T) -> Void) {
        jobs.append { [self] in
            let result = work()
            completions.append { MainActor.assumeIsolated { completion(result) } }
        }
    }

    func drain() { while !jobs.isEmpty { jobs.removeFirst()() } }
}

@MainActor
private final class EventCollector {
    var events: [HALEvent] = []
}

private func peak(_ buffer: AudioBuffer) -> Float {
    guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { return 0 }
    var p: Float = 0
    for i in 0..<(Int(buffer.mDataByteSize) / 4) { p = max(p, abs(data[i])) }
    return p
}

@Suite("Bus S6: lane layout from stream configuration")
@MainActor
struct BusLaneLayoutTests {
    /// Largest sample seen per output buffer while running 0.3 s.
    private func outputPeaks(_ rig: BusRig, aggregate index: Int = 0) -> [Float] {
        let list = UnsafeMutableAudioBufferListPointer(rig.hal.liveAggregates[index].output)
        var peaks = [Float](repeating: 0, count: list.count)
        for _ in 0..<30 {
            rig.run(0.01, check: false)
            let now = UnsafeMutableAudioBufferListPointer(rig.hal.liveAggregates[index].output)
            for i in 0..<now.count { peaks[i] = max(peaks[i], peak(now[i])) }
        }
        return peaks
    }

    @Test("a multi-stream interface plays on the stream that holds its preferred stereo pair")
    func preferredPairInThirdStream() {
        let rig = BusRig(devices: ["iface"])
        rig.hal.setStreams("iface", [1, 2, 2], preferred: (3, 4))
        rig.setApp("music", pids: [10])
        rig.run(1.5)
        let core = rig.controller.core(for: BusKey(members: ["iface"]))
        let route = core?.lane(for: "iface")?.route
        #expect(route?.bufferIndex == 2)
        #expect(route?.leftChannel == 0 && route?.rightChannel == 1)
        let peaks = outputPeaks(rig)
        #expect(peaks.count == 3)
        #expect(peaks[2] > 0.01, "\(peaks)")
        #expect(peaks[0] == 0 && peaks[1] == 0, "\(peaks)")
        #expect(rig.violations.isEmpty)
    }

    @Test("a mono stream is written on one channel and a group maps every device to its own buffer")
    func monoAndStereoInOneGroup() {
        let rig = BusRig(devices: ["spk", "mono"])
        rig.hal.setStreams("spk", [2])
        rig.hal.setStreams("mono", [1])
        rig.activeGroup = ["spk", "mono"]
        rig.setApp("music", pids: [10]) { $0.configured = true }
        rig.settle()
        let key = BusKey(members: ["mono", "spk"])
        let core = rig.controller.core(for: key)
        let spk = core?.lane(for: "spk")?.route
        let mono = core?.lane(for: "mono")?.route
        #expect(spk?.bufferIndex == 0 && mono?.bufferIndex == 1)
        #expect(core?.lane(for: "mono")?.bufferChannels == 1)
        #expect(mono?.leftChannel == 0 && mono?.rightChannel == 0)
        let peaks = outputPeaks(rig)
        #expect(peaks.count == 2 && peaks[0] > 0.01 && peaks[1] > 0.01, "\(peaks)")
        #expect(rig.violations.isEmpty)
    }
}

@Suite("Bus S6: HAL events")
@MainActor
struct BusHALEventTests {
    @Test("a device re-enumerated with a new object id is lost then found, with a fresh rate listener")
    func reenumeratedDevice() {
        let hal = SimulatedHAL(clock: SimClock())
        hal.addDevice("spk")
        hal.addDevice("dac")
        let collector = EventCollector()
        let source = BusHALEventSource(hal: hal, hop: BusHALEventSource.inline)
        source.start { collector.events.append($0) }
        let listeners = hal.listenerCount
        hal.addDevice("dac")  // same uid, new object id, one list notification
        #expect(collector.events == [.devicesLost(["dac"]), .devicesFound(["dac"])])
        #expect(hal.listenerCount == listeners, "the stale rate listener is replaced, not leaked")
        hal.setRate("dac", 96_000)
        #expect(collector.events.last == .sampleRateChanged("dac"))
        source.stop()
        #expect(hal.listenerCount == 0)
    }

    @Test("the event source reports device loss, discovery, rate and default changes, then stops")
    func eventSource() {
        let clock = SimClock()
        let hal = SimulatedHAL(clock: clock)
        hal.addDevice("spk")
        hal.addDevice("bt")
        let collector = EventCollector()
        let source = BusHALEventSource(hal: hal, hop: BusHALEventSource.inline)
        source.start { collector.events.append($0) }
        #expect(hal.listenerCount == 2 + 2)

        hal.removeDevice("bt")
        #expect(collector.events == [.devicesLost(["bt"])])
        #expect(hal.listenerCount == 2 + 1, "the lost device's rate listener is removed")

        hal.addDevice("usb")
        #expect(collector.events.last == .devicesFound(["usb"]))
        hal.setRate("spk", 44_100)
        #expect(collector.events.last == .sampleRateChanged("spk"))
        hal.setRate("usb", 96_000)
        #expect(collector.events.last == .sampleRateChanged("usb"))
        hal.setDefault("usb")
        #expect(collector.events.last == .defaultOutputChanged("usb"))

        let count = collector.events.count
        source.stop()
        #expect(hal.listenerCount == 0)
        hal.setRate("spk", 48_000)
        hal.removeDevice("usb")
        #expect(collector.events.count == count)
        #expect(hal.writeLog.writtenDeviceUIDs.isEmpty, "listening never writes")
    }

    @Test("a removed device gates its lane at once, rebuilds without it, and a rate change restarts the bus")
    func controllerFollowsEvents() {
        let rig = BusRig(devices: ["spk", "bt"])
        rig.controller.listen(to: BusHALEventSource(hal: rig.hal, hop: BusHALEventSource.inline))
        rig.activeGroup = ["spk", "bt"]
        rig.setApp("music", pids: [10]) { $0.configured = true }
        rig.settle()
        let key = BusKey(members: ["bt", "spk"])
        let core = rig.controller.core(for: key)
        #expect(core != nil && core?.isLaneDead("bt") == false)

        rig.loseDevice("bt", notify: false)
        #expect(core?.isLaneDead("bt") == true, "gated in the live core without waiting for the HAL")
        #expect(core?.isLaneDead("spk") == false)
        #expect(rig.count { if case .laneGated(_, "bt") = $0 { return true } else { return false } } == 1)
        rig.settle()
        #expect(rig.controller.livePlans.map { $0.key.members } == [["spk"]])

        let builds = rig.builds
        rig.hal.setRate("spk", 16_000)
        rig.settle()
        #expect(rig.builds == builds + 1)
        #expect(rig.count { if case .coldRestart = $0 { return true } else { return false } } >= 1)
        #expect(rig.controller.io(for: BusKey(members: ["spk"]))?.sampleRate == 16_000)
        #expect(rig.violations.isEmpty, "\(rig.violations)")
    }

    @Test("deviceLost and deviceFound take sets")
    func setApi() {
        let rig = BusRig(devices: ["spk", "bt", "usb"])
        rig.activeGroup = ["spk", "bt", "usb"]
        rig.setApp("music", pids: [10]) { $0.configured = true }
        rig.settle()
        let key = BusKey(members: ["bt", "spk", "usb"])
        let core = rig.controller.core(for: key)
        rig.hal.removeDevice("bt")
        rig.hal.removeDevice("usb")
        rig.loseDevice("bt", notify: false)
        rig.loseDevice("usb", notify: false)
        rig.controller.deviceLost(["bt", "usb"])
        #expect(core?.isLaneDead("bt") == true && core?.isLaneDead("usb") == true)
        rig.settle()
        #expect(rig.controller.livePlans.map { $0.key.members } == [["spk"]])
        rig.restoreDevice("bt")
        rig.hal.reviveDevice("usb")
        rig.controller.deviceFound(["usb", "never-lost"])
        rig.settle()
        #expect(rig.violations.isEmpty, "\(rig.violations)")
    }
}

@Suite("Bus S7: HAL executor")
@MainActor
struct BusHALExecutorTests {
    private func drive(_ rig: BusRig, _ executor: ManualBusHALExecutor, steps: Int) {
        for _ in 0..<steps {
            rig.run(0.05)
            executor.drain()
        }
    }

    @Test("the controller makes no HAL call itself: every call runs inside a job")
    func noHALCallOnTheCaller() {
        let executor = ManualBusHALExecutor()
        let rig = BusRig(halExecutor: executor)
        rig.setApp("music", pids: [10])
        rig.run(1)
        #expect(rig.hal.callLog.isEmpty)
        #expect(executor.pending == 1, "first job queued, nothing ran")
        executor.drain()
        #expect(!rig.hal.callLog.isEmpty)
        drive(rig, executor, steps: 40)
        #expect(rig.controller.livePlans.count == 1)
        #expect(rig.hal.rawLevel("spk") == 0)
        #expect(rig.violations.isEmpty, "\(rig.violations)")
    }

    @Test("shutdown destroys what a build job made even when its completion never runs")
    func shutdownWithoutCompletion() {
        let executor = WorkOnlyBusHALExecutor()
        let rig = BusRig(halExecutor: executor)
        rig.setApp("music", pids: [10])
        rig.run(1)
        rig.controller.shutdown()
        executor.drain()  // the quit path: queued jobs run, completions do not
        #expect(rig.hal.liveTaps.isEmpty)
        #expect(rig.hal.liveAggregates.isEmpty)
    }

    @Test("a plan change while a job is in flight is coalesced into one follow-up")
    func changeDuringBuild() {
        let executor = ManualBusHALExecutor()
        let rig = BusRig(halExecutor: executor)
        rig.setApp("music", pids: [10])
        rig.run(0.5)
        rig.setApp("music") { $0.configured = true }
        rig.run(0.5)
        #expect(rig.builds == 0)
        drive(rig, executor, steps: 120)
        #expect(rig.controller.livePlans.first?.slotCount == 1)
        #expect(rig.hal.liveAggregates.count == 1)
        #expect(rig.violations.isEmpty, "\(rig.violations)")
    }

    @Test("shutdown while the first job is in flight leaves nothing behind")
    func shutdownDuringFirstJob() {
        let executor = ManualBusHALExecutor()
        let rig = BusRig(halExecutor: executor)
        rig.setApp("music", pids: [10])
        rig.run(0.5)
        #expect(executor.pending == 1)
        rig.controller.shutdown()
        executor.drain()
        #expect(rig.hal.liveObjectCount == 0)
        #expect(rig.controller.statuses.isEmpty)
    }

    @Test("shutdown between jobs: the teardown runs after the in-flight job and sees what it made")
    func shutdownBetweenJobs() {
        let executor = ManualBusHALExecutor()
        let rig = BusRig(halExecutor: executor)
        rig.setApp("music", pids: [10])
        rig.run(0.5)
        executor.runNext()
        #expect(executor.pending == 1, "stage 2 queued")
        rig.controller.shutdown()
        executor.drain()
        #expect(rig.hal.liveObjectCount == 0)
    }

    @Test("a failing job retries and converges; teardown leaves no objects")
    func failureInJob() {
        let executor = ManualBusHALExecutor()
        let rig = BusRig(halExecutor: executor)
        rig.hal.failNext("createAggregate", times: 1)
        rig.hal.failNext("createIOProc", times: 1)
        rig.setApp("music", pids: [10])
        drive(rig, executor, steps: 200)
        #expect(rig.controller.livePlans.count == 1)
        #expect(rig.hal.liveAggregates.count == 1 && rig.hal.liveIOProcCount == 1)
        rig.controller.shutdown()
        executor.drain()
        #expect(rig.hal.liveObjectCount == 0)
    }

    @Test("seeded storm with a manual executor keeps every invariant")
    func stormWithManualExecutor() {
        for seed in UInt64(1)...40 {
            let executor = ManualBusHALExecutor()
            let rig = BusRig(devices: ["spk", "bt"], seed: seed, errorRate: 0.02, halExecutor: executor)
            var rng = SimRNG(seed: seed)
            for step in 0..<160 {
                switch rng.next() % 12 {
                case 0: rig.setApp("a", pids: [10]) { $0.configured = true }
                case 1: rig.setApp("b", pids: [11, 12])
                case 2: rig.setApp("a") { $0.route = rng.next() % 2 == 0 ? .device("bt") : .followDefault }
                case 3: rig.removeApp("b")
                case 4: rig.activeGroup = rig.activeGroup == nil ? ["spk", "bt"] : nil; rig.sync()
                default: break
                }
                rig.run(0.05)
                if rng.next() % 3 != 0 { executor.runNext() }
                _ = step
            }
            executor.drain()
            rig.controller.shutdown()
            executor.drain()
            #expect(rig.hal.liveObjectCount == 0, "seed \(seed)")
            #expect(rig.violations.isEmpty, "seed \(seed): \(rig.violations)")
        }
    }
}

@Suite("Bus S7: sentinel and ready timeout")
@MainActor
struct BusSentinelTests {
    private nonisolated final class Counter: Sendable {
        private let value = OSAllocatedUnfairLock(initialState: 0)
        func bump() { value.withLock { $0 += 1 } }
        var current: Int { value.withLock { $0 } }
    }

    @Test("a heartbeat that stops is failed after 300 ms, taps destroyed once")
    func unit() {
        let sentinel = BusSentinel()
        let counter = Counter()
        let destroyed = OSAllocatedUnfairLock(initialState: [AudioObjectID]())
        let tap = TapHandle(id: 55, uuid: UUID())
        sentinel.watch(id: 1, now: 0, taps: [tap], heartbeat: { counter.current },
                       destroyTap: { t in destroyed.withLock { $0.append(t.id) } })
        var t = 0.0
        while t < 1.0 - 1e-9 { t += 0.1; counter.bump(); sentinel.poll(now: t) }
        #expect(!sentinel.isFailed(1))
        for _ in 0..<2 { t += 0.1; sentinel.poll(now: t) }
        #expect(!sentinel.isFailed(1), "200 ms without a callback is still healthy")
        t += 0.1
        sentinel.poll(now: t)
        #expect(sentinel.isFailed(1))
        #expect(destroyed.withLock { $0 } == [55])
        t += 0.1
        sentinel.poll(now: t)
        #expect(destroyed.withLock { $0 } == [55], "destroyed once")
        sentinel.unwatch(id: 1)
        #expect(sentinel.watchedCount == 0)
    }

    @Test("a resumed generation gets a grace window for its first callback")
    func resumeGrace() {
        let io = BusGenerationIO(core: BusTest.makeCore(store: BusParamStore(), apps: ["a"]), sampleRate: 48_000)
        let sentinel = BusSentinel()
        sentinel.watch(id: 1, now: 0, taps: [], heartbeat: { io.heartbeat() }, destroyTap: { _ in })
        var t = 0.0
        io.setSuspended(true)
        for _ in 0..<10 { t += 0.1; sentinel.poll(now: t) }
        #expect(!sentinel.isFailed(1))
        io.setSuspended(false)  // IO restarted, the first callback is slow
        for _ in 0..<10 { t += 0.1; sentinel.poll(now: t) }
        #expect(!sentinel.isFailed(1), "1 s after resume is still inside the grace window")
        for _ in 0..<(BusGenerationIO.resumeGraceLooks + 5) { t += 0.1; sentinel.poll(now: t) }
        #expect(sentinel.isFailed(1), "a generation that never calls back is still failed")
    }

    @Test("the sentinel thread starts and stops")
    func thread() {
        let thread = BusSentinelThread(sentinel: BusSentinel())
        thread.start()
        thread.start()
        thread.stop()
        thread.stop()
    }

    @Test("a frozen live generation loses its taps within 400 ms and is rebuilt")
    func frozenLive() {
        let rig = BusRig()
        rig.setApp("music", pids: [10])
        rig.settle()
        #expect(rig.hal.liveTaps.count == 1 && rig.hal.rawLevel("spk") == 0)
        rig.hal.freeze(bus: "b0", generation: 1)
        var elapsed = 0.0
        while !rig.hal.liveTaps.isEmpty && elapsed < 1 { rig.run(0.01); elapsed += 0.01 }
        #expect(elapsed <= 0.41, "taps destroyed after \(elapsed) s")
        #expect(rig.hal.rawLevel("spk") > 0, "processes are un-muted")
        rig.run(2)
        rig.settle()
        #expect(rig.controller.liveGenerationByBus["b0"] == 2)
        #expect(rig.hal.rawLevel("spk") == 0)
        #expect(rig.count { if case .frozen(_, generation: 1) = $0 { return true } else { return false } } == 1)
        #expect(rig.controller.statuses.first?.level == .rebuild)
        #expect(rig.hal.liveAggregates.count == 1)
        #expect(rig.hal.liveObjectCount == 3, "aggregate, IO proc and one tap")

        // A second freeze inside the window climbs the ladder.
        rig.hal.freeze(bus: "b0", generation: 2)
        rig.run(2)
        rig.settle()
        #expect(rig.controller.liveGenerationByBus["b0"] == 3)
        #expect(rig.controller.statuses.first?.level == .reduced)
    }

    @Test("a frozen warming generation is dropped and the live one keeps playing")
    func frozenWarming() {
        let rig = BusRig()
        rig.setApp("music", pids: [10])
        rig.settle()
        rig.setApp("music") { $0.configured = true }
        var guardSteps = 0
        while rig.controller.statuses.first?.pendingGeneration != 2 && guardSteps < 400 { rig.run(0.01); guardSteps += 1 }
        rig.hal.freeze(bus: "b0", generation: 2)
        rig.settle()
        #expect(rig.count { if case .frozen(_, generation: 2) = $0 { return true } else { return false } } == 1)
        #expect(rig.count { if case .buildFailed(_, "frozen", _) = $0 { return true } else { return false } } == 1)
        #expect(rig.controller.livePlans.first?.slotCount == 1, "a later generation took over")
        #expect(rig.hal.liveAggregates.count == 1)
        #expect(rig.violations.isEmpty, "\(rig.violations)")
    }

    @Test("without the sentinel, a warming generation that never renders fails the ready timeout")
    func readyTimeout() {
        let rig = BusRig(pollSentinel: false)
        rig.setApp("music", pids: [10])
        rig.settle()
        rig.setApp("music") { $0.configured = true }
        var guardSteps = 0
        while rig.controller.statuses.first?.pendingGeneration != 2 && guardSteps < 400 { rig.run(0.01); guardSteps += 1 }
        rig.hal.freeze(bus: "b0", generation: 2)
        rig.run(3)
        #expect(rig.count { if case .buildFailed(_, "readyTimeout", _) = $0 { return true } else { return false } } == 1)
        #expect(rig.controller.liveGenerationByBus["b0"] == 1)
        rig.settle()
        #expect(rig.controller.livePlans.first?.slotCount == 1)
        #expect(rig.hal.liveAggregates.count == 1)
    }
}

@Suite("Bus S7: degradation ladder")
@MainActor
struct BusLadderTests {
    @Test("repeated build failures climb L1 to L4, tell the owner once, and leave no objects")
    func climbsToLegacy() {
        let rig = BusRig()
        let fallbacks = Mutable<[BusKey]>([])
        let directs = Mutable<[BusKey]>([])
        rig.controller.onFallbackToLegacy = { fallbacks.value.append($0) }
        rig.controller.onDirect = { directs.value.append($0) }
        rig.hal.failAlways("createTap")
        rig.setApp("music", pids: [10])
        rig.run(40)
        let levels = rig.log.compactMap { entry -> BusLevel? in if case .degraded(_, let l) = entry.event { return l } else { return nil } }
        #expect(levels == [.rebuild, .reduced, .withoutAU, .legacy])
        #expect(fallbacks.value == [BusKey(members: ["spk"])])
        #expect(rig.count { if case .gaveUp = $0 { return true } else { return false } } == 1)
        #expect(rig.controller.statuses.first?.level == .legacy)
        #expect(rig.controller.statuses.first?.failure == "createTap")
        #expect(rig.hal.liveObjectCount == 0)
        let calls = rig.hal.callLog.count
        rig.run(20)
        #expect(rig.hal.callLog.count == calls, "no more attempts at L4")

        rig.controller.reportLegacyFailed(BusKey(members: ["spk"]))
        #expect(directs.value == [BusKey(members: ["spk"])])
        #expect(rig.controller.statuses.first?.level == .direct)

        rig.hal.clearFailures()
        rig.controller.retryFailed()
        rig.settle()
        #expect(rig.controller.statuses.first?.level == .healthy)
        #expect(rig.controller.livePlans.count == 1)
    }

    @Test("a device coming back revives a bus that gave up at L4")
    func deviceFoundRevivesLegacyBus() {
        let rig = BusRig()
        rig.hal.failAlways("createTap")
        rig.setApp("music", pids: [10]) { $0.configured = true }
        rig.settle(maxSeconds: 40)
        #expect(rig.controller.statuses.first?.level == .legacy)
        rig.hal.clearFailures()
        rig.controller.deviceLost("spk")
        rig.controller.deviceFound("spk")
        rig.settle()
        #expect(rig.controller.statuses.first?.level == .healthy)
        #expect(rig.controller.statuses.first?.liveGeneration != nil)
    }

    @Test("reaching L4 or L5 retires the live generation before the owner is told")
    func legacyRetiresLive() {
        let rig = BusRig()
        let fallbacks = Mutable<[Int]>([])
        let directs = Mutable<[Int]>([])
        rig.controller.onFallbackToLegacy = { _ in fallbacks.value.append(rig.hal.liveObjectCount) }
        rig.controller.onDirect = { _ in directs.value.append(rig.hal.liveObjectCount) }
        rig.setApp("music", pids: [10])
        rig.settle()
        #expect(rig.controller.livePlans.count == 1)
        rig.hal.failAlways("createTap")
        rig.setApp("music") { $0.configured = true }
        rig.run(60)
        #expect(rig.controller.statuses.first?.level == .legacy)
        #expect(fallbacks.value == [0], "the old taps are gone when the owner starts legacy taps")
        #expect(rig.controller.livePlans.isEmpty)
        #expect(rig.controller.core(for: BusKey(members: ["spk"])) == nil)
        #expect(rig.hal.liveObjectCount == 0)

        rig.controller.reportLegacyFailed(BusKey(members: ["spk"]))
        #expect(directs.value == [0])
    }

    @Test("L4 waits for every queued teardown, not only the retiring list")
    func legacyWaitsForQueuedTeardowns() {
        let executor = ManualBusHALExecutor()
        let rig = BusRig(halExecutor: executor)
        let taps = Mutable<[Int]>([])
        rig.controller.onFallbackToLegacy = { _ in taps.value.append(rig.hal.liveTaps.count) }
        rig.setApp("music", pids: [10])
        for _ in 0..<80 { rig.run(0.05); executor.drain() }
        #expect(rig.controller.livePlans.count == 1)
        rig.hal.failAlways("createTap")
        rig.setApp("music") { $0.configured = true }
        for _ in 0..<1200 { rig.run(0.05); executor.runNext() }
        executor.drain()
        #expect(taps.value == [0], "the owner starts after every bus tap is destroyed")
    }

    @Test("a group falls back to its clock device at L2 and returns to the full set after a healthy minute")
    func reducedAndRecovery() {
        let rig = BusRig(devices: ["spk", "bt"])
        rig.activeGroup = ["spk", "bt"]
        rig.hal.failNext("createAggregate", times: 6)
        rig.setApp("music", pids: [10]) { $0.configured = true }
        rig.settle()
        #expect(rig.controller.statuses.first?.level == .reduced)
        #expect(rig.controller.livePlans.first?.devices.map(\.rawValue) == ["spk"])
        rig.run(65)
        rig.sync()
        rig.settle()
        #expect(rig.controller.statuses.first?.level == .healthy)
        #expect(rig.controller.livePlans.first?.devices.count == 2)
        #expect(rig.violations.isEmpty, "\(rig.violations)")
    }

    @Test("the reduced plan keeps only the clock device and the same taps")
    func degradedPlan() {
        let input = BusPlannerInput(
            devices: [BusDeviceInfo(uid: "spk", transport: .builtIn), BusDeviceInfo(uid: "bt", transport: .bluetooth)],
            defaultOutputUID: "spk", activeGroup: BusGroupInput(memberUIDs: ["spk", "bt"]),
            apps: [BusAppInput(identity: BusAppIdentity("a"), processIDs: [1], isConfigured: true)])
        let plan = BusPlanner.plan(input, previous: []).plans[0]
        #expect(plan.devices.count == 2)
        #expect(plan.degraded(to: .rebuild) == plan)
        let reduced = plan.degraded(to: .reduced)
        #expect(reduced.devices == [plan.devices[0]] && reduced.taps == plan.taps && reduced.slotMap == plan.slotMap)
        #expect(BusLevel.healthy.next == .rebuild && BusLevel.direct.next == .direct)
    }
}

private final class Mutable<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}

@Suite("Bus S7: AU tails and slot relabeling")
@MainActor
struct BusTailAndRelabelTests {
    private func masterTail(_ core: BusCore, seconds: Double) throws {
        let rate = 8000.0
        let chain = AUChain(sampleRate: rate, maxFrames: 4096)
        try chain.append(AUTest.slot(block: AUTest.gainBlock(1), tail: Int(seconds * rate), rate: rate))
        core.setMasterChain(chain)
    }

    private func lastSwitchMode(_ rig: BusRig) -> BusController.SwitchMode? {
        if case .switched(_, _, let mode)? = rig.switchEvents().last?.event { return mode }
        return nil
    }

    @Test("a core reports the longest AU tail of its chains")
    func tailFrames() throws {
        let store = BusParamStore()
        let core = BusTest.makeCore(store: store, apps: ["a"], lanes: ["x"])
        #expect(core.auTailFrames() == 0)
        let chain = AUChain(sampleRate: BusTest.rate, maxFrames: 4096)
        try chain.append(AUTest.slot(block: AUTest.gainBlock(1), latency: 10, tail: 1000))
        core.setLaneChain(chain, deviceUID: "x")
        #expect(core.auTailFrames() == 1010)
    }

    @Test("a ringing AU tail keeps the silent-window switch from happening")
    func tailBlocksSilentWindow() throws {
        func run(withTail: Bool) throws -> BusController.SwitchMode? {
            let rig = BusRig()
            rig.setApp("music", pids: [10])
            rig.settle()
            if withTail, let core = rig.controller.core(for: BusKey(members: ["spk"])) { try masterTail(core, seconds: 3) }
            rig.setApp("music") { $0.amplitude = 0 }
            rig.run(0.2)
            rig.setApp("music") { $0.configured = true }
            rig.settle()
            return lastSwitchMode(rig)
        }
        #expect(try run(withTail: false) == .silentWindow)
        #expect(try run(withTail: true) == .forcedFade)
    }

    @Test("renaming the apps of existing tap positions relabels the live core without a rebuild")
    func relabel() {
        let rig = BusRig()
        rig.setApp("alpha", pids: [10]) { $0.configured = true }
        rig.settle()
        let key = BusKey(members: ["spk"])
        let core = rig.controller.core(for: key)
        #expect(core?.strip(for: BusAppIdentity("alpha")) != nil)
        rig.store.updateApp(BusAppIdentity("beta")) { $0.volume = 0.5 }
        let builds = rig.builds
        rig.removeApp("alpha")
        rig.setApp("beta", pids: [10]) { $0.configured = true }
        rig.settle()
        #expect(rig.builds == builds)
        #expect(rig.count { if case .relabeled = $0 { return true } else { return false } } == 1)
        #expect(rig.controller.core(for: key) === core)
        #expect(core?.strip(for: BusAppIdentity("beta")) != nil)
        #expect(core?.strip(for: BusAppIdentity("alpha")) == nil)
        #expect(rig.controller.livePlans.first?.slotMap.tapIndex(of: BusAppIdentity("beta")) != nil)
        #expect(rig.violations.isEmpty, "\(rig.violations)")
    }

    @Test("a new slot still costs a rebuild")
    func newSlotRebuilds() {
        let rig = BusRig()
        rig.setApp("alpha", pids: [10]) { $0.configured = true }
        rig.settle()
        let builds = rig.builds
        rig.setApp("beta", pids: [11]) { $0.configured = true }
        rig.settle()
        #expect(rig.builds == builds + 1)
    }
}

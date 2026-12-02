// FineTuneTests/FeedbackRoutingTests.swift
// The volume-feedback pop reaches every output group member instead of the default device only.
// Nothing here plays sound: NSSound is replaced by a recorder, the bus runs on SimulatedHAL.
import AppKit
import Foundation
import Synchronization
import Testing
@testable import FineTune

nonisolated private final class PlayCounter: Sendable {
    private let count = Atomic<Int>(0)
    var value: Int { count.load(ordering: .acquiring) }
    func bump() { count.add(1, ordering: .releasing) }
}

@MainActor
private final class FakePopOutput: FeedbackPopOutput {
    var route: VolumeFeedback.Route
    var accepts = true
    private(set) var played: [(clip: PopClip, route: VolumeFeedback.Route)] = []
    init(route: VolumeFeedback.Route) { self.route = route }
    var feedbackPopRoute: VolumeFeedback.Route { route }
    private(set) var prewarmed: [VolumeFeedback.Route] = []
    func prewarmFeedbackPop(route: VolumeFeedback.Route) { prewarmed.append(route) }
    func playFeedbackPop(_ clip: PopClip, route: VolumeFeedback.Route, fallback: @escaping @MainActor () -> Void) -> Bool {
        guard accepts else { return false }
        played.append((clip, route))
        return true
    }
}

@MainActor
private func pop(_ engine: AudioEngine, _ clip: PopClip) -> Bool {
    engine.playFeedbackPop(clip, route: .bus, fallback: {})
}

private func testClip(rate: Double = 48_000, frames: Int = 4_800, level: Float = 0.5) -> PopClip {
    PopClip(samples: [Float](repeating: level, count: frames), sampleRate: rate)
}

@Suite("Feedback pop routing decision")
struct FeedbackRouteDecisionTests {
    @Test("bus wins, then an engaged multi-device group, else the default device", arguments: [
        (bus: true, members: 0, system: true, expected: VolumeFeedback.Route.bus),
        (bus: true, members: 2, system: true, expected: .bus),
        (bus: false, members: 2, system: true, expected: .group),
        (bus: false, members: 3, system: true, expected: .group),
        (bus: false, members: 2, system: false, expected: .defaultDevice),
        (bus: false, members: 1, system: true, expected: .defaultDevice),
        (bus: false, members: 0, system: true, expected: .defaultDevice),
    ])
    func table(_ c: (bus: Bool, members: Int, system: Bool, expected: VolumeFeedback.Route)) {
        #expect(VolumeFeedback.route(busLive: c.bus, groupMemberCount: c.members, groupIncludesSystemSounds: c.system) == c.expected)
    }
}

@Suite("Feedback pop enqueue")
@MainActor
struct FeedbackPopEnqueueTests {
    private func makePlayer(counter: PlayCounter, prefOn: Bool = true) -> VolumeFeedbackPlayer {
        VolumeFeedbackPlayer(preferenceEnabled: { prefOn }, defaultDevicePlayback: { _ in counter.bump() })
    }

    @Test("with a group path the pop is enqueued there and NSSound stays silent")
    func groupPathInsteadOfDefault() {
        let counter = PlayCounter()
        let player = makePlayer(counter: counter)
        let output = FakePopOutput(route: .bus)
        player.output = output
        player.clip = testClip()
        player.requestFeedback(gain: 0.4)
        player.queue.sync {}
        #expect(output.played.count == 1)
        #expect(output.played.first?.route == .bus)
        #expect(counter.value == 0)
    }

    @Test("a key-down prewarms the group path (honouring the preference) and plays nothing")
    func prewarmOnKeyDown() {
        let counter = PlayCounter()
        let on = makePlayer(counter: counter)
        let output = FakePopOutput(route: .group)
        on.output = output
        on.clip = testClip()
        on.prewarm()
        #expect(output.prewarmed == [.group])
        #expect(output.played.isEmpty && counter.value == 0)

        let off = makePlayer(counter: counter, prefOn: false)
        off.output = output
        off.clip = testClip()
        off.prewarm()
        #expect(output.prewarmed == [.group], "preference off: nothing to warm")
        off.prewarm(shiftHeld: true)
        #expect(output.prewarmed == [.group, .group], "shift inverts the preference")

        let direct = makePlayer(counter: counter)
        let plain = FakePopOutput(route: .defaultDevice)
        direct.output = plain
        direct.clip = testClip()
        direct.prewarm()
        #expect(plain.prewarmed.isEmpty)
    }

    @Test("the legacy group route is passed through too")
    func legacyGroupRoute() {
        let counter = PlayCounter()
        let player = makePlayer(counter: counter)
        let output = FakePopOutput(route: .group)
        player.output = output
        player.clip = testClip()
        player.requestFeedback(gain: 1)
        player.queue.sync {}
        #expect(output.played.map(\.route) == [.group])
        #expect(counter.value == 0)
    }

    @Test("no group or bus: the default device plays it")
    func defaultDevice() {
        let counter = PlayCounter()
        let player = makePlayer(counter: counter)
        let output = FakePopOutput(route: .defaultDevice)
        player.output = output
        player.clip = testClip()
        player.requestFeedback(gain: 1)
        player.queue.sync {}
        #expect(output.played.isEmpty)
        #expect(counter.value == 1)
    }

    @Test("a path that refuses, or a clip that is not decoded yet, falls back to the default device")
    func fallbacks() {
        let counter = PlayCounter()
        let player = makePlayer(counter: counter)
        let output = FakePopOutput(route: .bus)
        output.accepts = false
        player.output = output
        player.clip = testClip()
        player.requestFeedback(gain: 1)
        player.queue.sync {}
        #expect(counter.value == 1)

        let other = PlayCounter()
        let bare = makePlayer(counter: other)
        bare.output = FakePopOutput(route: .bus)
        bare.isLoadingClip = true  // no decode while testing
        bare.requestFeedback(gain: 1)
        bare.queue.sync {}
        #expect(other.value == 1)
    }

    @Test("the system preference and the cooldown still gate everything")
    func gatesStillApply() {
        let counter = PlayCounter()
        let off = makePlayer(counter: counter, prefOn: false)
        let output = FakePopOutput(route: .bus)
        off.output = output
        off.clip = testClip()
        off.requestFeedback(gain: 1)
        off.queue.sync {}
        #expect(output.played.isEmpty && counter.value == 0)

        let on = makePlayer(counter: counter)
        on.output = output
        on.clip = testClip()
        on.requestFeedback(gain: 1)
        on.requestFeedback(gain: 1)  // inside the cooldown
        on.queue.sync {}
        #expect(output.played.count == 1)
    }
}

@Suite("System voices")
struct SystemVoiceTests {
    @Test("voices are tapped but hidden; always-on and non-sound daemons are not voices", arguments: [
        ("com.apple.speech.synthesisserver", true), ("com.apple.siri.client", true),
        ("com.apple.assistant_service", true), ("com.apple.dictation.service", true),
        ("com.apple.VoiceControl", true),
        ("com.apple.CoreSpeech", false), ("com.apple.corespeech", false),
        ("com.apple.audio.coreaudiod", false), ("com.apple.systemsoundserverd", false),
        ("com.apple.Music", false),
    ])
    func classification(_ c: (String, Bool)) {
        let app = AudioApp(id: 1, processObjectIDs: [], name: "x", icon: NSImage(), bundleID: c.0)
        #expect(app.isSystemVoice == c.1)
    }
}

@Suite("One-shot mixer")
struct OneShotMixerTests {
    @Test("a clip is summed into the stream and ends")
    func sumsAndEnds() {
        let mixer = OneShotMixer()
        mixer.trigger(testClip(frames: 100, level: 0.25), gain: 1)
        var buffer = [Float](repeating: 0.1, count: 64)
        buffer.withUnsafeMutableBufferPointer { mixer.mix(into: $0.baseAddress!, frames: 64, sampleRate: 48_000) }
        #expect(buffer.allSatisfy { abs($0 - 0.35) < 1e-5 })
        #expect(!mixer.isIdle)
        var tail = [Float](repeating: 0.1, count: 64)
        tail.withUnsafeMutableBufferPointer { mixer.mix(into: $0.baseAddress!, frames: 64, sampleRate: 48_000) }
        #expect(mixer.isIdle)
        #expect(abs(tail[0] - 0.35) < 1e-5 && abs(tail[63] - 0.1) < 1e-5)
    }

    @Test("a clip at another rate keeps its duration")
    func resamples() {
        let mixer = OneShotMixer()
        mixer.trigger(testClip(rate: 24_000, frames: 2_400, level: 0.5), gain: 0.5)  // 0.1 s
        var buffer = [Float](repeating: 0, count: 4_800)
        buffer.withUnsafeMutableBufferPointer { mixer.mix(into: $0.baseAddress!, frames: 4_800, sampleRate: 48_000) }
        let sounding = buffer.filter { $0 > 0 }.count
        #expect(abs(sounding - 4_800) <= 4)
        #expect(abs(buffer[10] - 0.25) < 1e-5)
    }
}

@Suite("Feedback pop on the bus")
@MainActor
struct FeedbackPopBusTests {
    private func runFeeder(_ fix: BusEngineFixture, seconds: Double) {
        let ticker = fix.clock.addTicker(firstDue: fix.clock.now + 0.005, period: 0.005) { [weak fix] _ in
            MainActor.assumeIsolated { fix?.host?.stepInternalFeeder() }
        }
        fix.run(seconds)
        fix.clock.remove(ticker)
    }

    @Test("a pop reaches every group member with the lane delay, then the stream stops")
    func reachesAllMembers() {
        let fix = BusEngineFixture(apps: [], mode: .bus)
        fix.processes.activeApps = []
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp", delayMs: 40)])
        #expect(fix.engine.activateOutputGroup(group.id))
        fix.settle()
        #expect(fix.engine.feedbackPopRoute == .bus)

        var first: [String: TimeInterval] = [:]
        let ticker = fix.clock.addTicker(firstDue: fix.clock.now + 0.005, period: 0.005) { [weak fix] t in
            MainActor.assumeIsolated {
                guard let fix else { return }
                fix.host?.stepInternalFeeder()
                for a in fix.hal.liveAggregates {
                    for (uid, p) in a.lastPeak where p.peak > 0.01 && t - p.time < 0.02 && first[uid] == nil { first[uid] = p.time }
                }
            }
        }
        #expect(pop(fix.engine, testClip(frames: 2_400)))
        fix.run(0.6)
        fix.clock.remove(ticker)
        #expect(first["spk"] != nil && first["hp"] != nil)
        if let spk = first["spk"], let hp = first["hp"] { #expect(hp - spk >= 0.03) }
        #expect(fix.host?.hasOneShotsPlaying == false)
        #expect(fix.host?.isInternalActive == false)
        #expect(fix.host?.controller.internalTarget == nil, "the stream ends when the pop is done")
        #expect(fix.legacyTaps == 0)
    }

    @Test("a pop does not cut off a running metronome")
    func metronomeKeepsRunning() {
        let fix = BusEngineFixture(apps: [], mode: .bus)
        fix.processes.activeApps = []
        fix.settle()
        #expect(fix.engine.startBusInternal { mono, frames, _ in for i in 0..<frames { mono[i] = 0 } })
        #expect(pop(fix.engine, testClip(frames: 2_400)))
        runFeeder(fix, seconds: 0.6)
        #expect(fix.host?.hasOneShotsPlaying == false)
        #expect(fix.host?.isInternalActive == true)
        #expect(fix.host?.controller.internalTarget != nil)
        fix.engine.stopBusInternal()
        #expect(fix.host?.controller.internalTarget == nil)
    }

    @Test("a pop that outlives the metronome keeps the stream until it ends")
    func popOutlivesMetronome() {
        let fix = BusEngineFixture(apps: [], mode: .bus)
        fix.processes.activeApps = []
        fix.settle()
        #expect(fix.engine.startBusInternal { mono, frames, _ in for i in 0..<frames { mono[i] = 0 } })
        #expect(pop(fix.engine, testClip(frames: 48_000)))
        fix.engine.stopBusInternal()
        #expect(fix.host?.controller.internalTarget != nil)
        runFeeder(fix, seconds: 1.6)
        #expect(fix.host?.hasOneShotsPlaying == false)
        #expect(fix.host?.controller.internalTarget == nil)
    }

    @Test("the legacy engine without a group plays on the default device; an engaged group takes the pop")
    func legacyRoutes() {
        let fix = BusEngineFixture(mode: .legacy)
        #expect(fix.engine.busHost == nil)
        #expect(fix.engine.feedbackPopRoute == .defaultDevice)
        #expect(!pop(fix.engine, testClip()))

        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")])
        #expect(fix.engine.activateOutputGroup(group.id))
        fix.settle()
        if fix.engine.isOutputGroupEngaged {
            #expect(fix.engine.feedbackPopRoute == .group)
        }
    }
}

// MARK: - Latency measurements (simulated clock and HAL, no sound)

@Suite("Feedback pop latency")
@MainActor
struct FeedbackPopLatencyTests {
    /// Sim-clock time from the pop request to the first audible sample on the clock member.
    private func busLatency(warm: Bool, flush: Bool) -> TimeInterval? {
        let fix = BusEngineFixture(apps: [], mode: .bus)
        fix.processes.activeApps = []
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")])
        #expect(fix.engine.activateOutputGroup(group.id))
        fix.settle()
        fix.host?.flushSilenceOnPop = flush

        var request: TimeInterval = .infinity
        var heard: TimeInterval?
        let ticker = fix.clock.addTicker(firstDue: fix.clock.now + 0.005, period: 0.005) { [weak fix] t in
            MainActor.assumeIsolated {
                guard let fix else { return }
                fix.host?.stepInternalFeeder()
                for a in fix.hal.liveAggregates {
                    if let p = a.lastPeak["spk"], p.peak > 0.01, p.time >= request, heard == nil { heard = p.time }
                }
            }
        }
        defer { fix.clock.remove(ticker) }
        let clip = testClip(frames: 2_400)
        if warm {
            _ = pop(fix.engine, clip)
            fix.run(0.16)  // past the cooldown, stream still up
        }
        heard = nil
        request = fix.clock.now
        _ = pop(fix.engine, clip)
        fix.run(0.3)
        return heard.map { $0 - request }
    }

    @Test("bus: a pop on a warm stream no longer waits behind queued silence")
    func busWarm() throws {
        let cold = try #require(busLatency(warm: false, flush: true))
        let before = try #require(busLatency(warm: true, flush: false))
        let after = try #require(busLatency(warm: true, flush: true))
        print("pop-latency bus (sim): cold \(cold * 1000) ms, warm before \(before * 1000) ms, warm after \(after * 1000) ms")
        #expect(after <= before)
        #expect(after < 0.02)
    }

    @Test("bus: the route and the enqueue cost the main thread microseconds")
    func busMainThreadCost() {
        let fix = BusEngineFixture(apps: [], mode: .bus)
        fix.processes.activeApps = []
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")])
        #expect(fix.engine.activateOutputGroup(group.id))
        fix.settle()
        let clip = testClip(frames: 2_400)
        let n = 200
        func perCall(_ body: () -> Void) -> Double {
            let t = ContinuousClock.now
            for _ in 0..<n { body() }
            return Double((ContinuousClock.now - t).components.attoseconds) / 1e15 / Double(n)
        }
        let route = perCall { _ = fix.engine.feedbackPopRoute }
        let enqueue = perCall { _ = fix.engine.playFeedbackPop(clip, route: .bus, fallback: {}) }
        let members = perCall { _ = fix.engine.engagedGroupOutputUIDs() }
        print("pop main-thread cost per key (bus): route \(route) ms, enqueue \(enqueue) ms (reading group members alone: \(members) ms)")
        #expect(route < 0.2)
        #expect(enqueue < 0.2)
    }

    // MARK: Legacy group aggregate

    nonisolated private final class FakeSession: GroupPopSession, @unchecked Sendable {
        let deviceUIDs: [String]
        init(_ uids: [String]) { deviceUIDs = uids }
        func applyLanes(_ map: [String: LaneSettings]) {}
        func destroy() {}
    }

    private let group = OutputGroup(name: "Desk", members: [GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")])
    private let members = ["spk", "hp"]

    private func makePlayer(buildMs: UInt32, idle: TimeInterval = 6) -> GroupPopPlayer {
        GroupPopPlayer(idleSeconds: idle, buildSession: { uids, _ in
            usleep(buildMs * 1000)
            return FakeSession(uids)
        })
    }

    private func waitUntil(_ limit: TimeInterval = 2, _ cond: () -> Bool) async -> TimeInterval {
        let start = ContinuousClock.now
        while !cond(), ContinuousClock.now - start < .seconds(limit) { try? await Task.sleep(for: .milliseconds(2)) }
        let d = ContinuousClock.now - start
        return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }

    @Test("legacy: the first pop waits for the aggregate; a key-down prewarm takes that wait away")
    func legacyFirstPop() async {
        let clip = testClip()
        let cold = makePlayer(buildMs: 120)
        cold.play(clip, gain: 1, members: members, group: group, engine: nil, fallback: {})
        let coldWait = await waitUntil { cold.isPlaying }

        let warm = makePlayer(buildMs: 120)
        warm.prewarm(members: members, group: group, engine: nil)
        _ = await waitUntil { warm.isReady(for: members) }   // the HUD and the write take this long
        warm.play(clip, gain: 1, members: members, group: group, engine: nil, fallback: {})
        let warmWait = warm.isPlaying ? 0 : await waitUntil { warm.isPlaying }

        print("pop-latency legacy first pop (fake 120 ms aggregate): cold \(coldWait * 1000) ms, prewarmed \(warmWait * 1000) ms")
        #expect(coldWait >= 0.1)
        #expect(warmWait < 0.01)
        cold.tearDown(); warm.tearDown()
    }

    @Test("legacy: a prewarm right before the pop is never slower than no prewarm")
    func legacyPrewarmThenPop() async {
        let clip = testClip()
        let player = makePlayer(buildMs: 80)
        player.prewarm(members: members, group: group, engine: nil)
        player.play(clip, gain: 1, members: members, group: group, engine: nil, fallback: {})
        let wait = await waitUntil { player.isPlaying }
        #expect(wait < 0.2, "one build serves both")
        player.tearDown()
    }

    @Test("legacy: key presses keep the aggregate alive; it lapses after the idle time")
    func legacyKeepAlive() async {
        let player = makePlayer(buildMs: 5, idle: 0.25)
        player.prewarm(members: members, group: group, engine: nil)
        _ = await waitUntil { player.isReady(for: members) }
        for _ in 0..<3 {
            try? await Task.sleep(for: .milliseconds(150))
            player.prewarm(members: members, group: group, engine: nil)
        }
        #expect(player.isReady(for: members), "450 ms of key presses on a 250 ms keep-alive")
        try? await Task.sleep(for: .milliseconds(400))
        #expect(!player.isReady(for: members))
    }
}

// FineTuneTests/MetronomeTests.swift
// BetterTune: metronome timing math, tap tempo, settings round-trip and URL parsing. No audio runs.

import Testing
import Foundation
import Synchronization
@testable import FineTune

private func ticks(
    _ sched: inout MetronomeScheduler, blocks: Int, frames: Int, params: @autoclosure () -> MetronomeParams
) -> [(frame: Int, tick: MetronomeTick)] {
    var out: [(Int, MetronomeTick)] = []
    for b in 0..<blocks {
        sched.process(frames: frames, params: params()) { offset, tick in out.append((b * frames + offset, tick)) }
    }
    return out
}

private func params(bpm: Int = 120, beats: Int = 4, subs: Int = 1, accent: Bool = true) -> MetronomeParams {
    MetronomeParams(bpm: bpm, beatsPerBar: beats, subdivision: subs, accent: accent)
}

@Suite("Metronome timing")
struct MetronomeTimingTests {

    @Test("beat interval in samples at 44.1, 48 and 96 kHz", arguments: [44_100.0, 48_000.0, 96_000.0])
    func beatInterval(rate: Double) {
        #expect(MetronomeScheduler.beatLength(bpm: 120, sampleRate: rate) == rate / 2)
        var sched = MetronomeScheduler(sampleRate: rate)
        let seconds = 10
        let t = ticks(&sched, blocks: Int(rate) * seconds / 512 + 1, frames: 512, params: params(bpm: 120))
        // 20 beats in 10 s, each exactly on the sample grid (no drift).
        for (i, e) in t.prefix(20).enumerated() {
            #expect(abs(Double(e.frame) - Double(i) * rate / 2) < 1)
        }
    }

    @Test("fractional intervals do not drift")
    func noDrift() {
        // 44100 * 60 / 143 is not an integer
        var sched = MetronomeScheduler(sampleRate: 44_100)
        let t = ticks(&sched, blocks: 44_100 * 60 / 256, frames: 256, params: params(bpm: 143))
        let beat = 44_100.0 * 60 / 143
        for (i, e) in t.enumerated() { #expect(abs(Double(e.frame) - Double(i) * beat) < 1.0) }
        #expect(t.count > 140)
    }

    @Test("block size does not change tick positions")
    func blockSizeIndependent() {
        var a = MetronomeScheduler(sampleRate: 48_000), b = MetronomeScheduler(sampleRate: 48_000)
        let ta = ticks(&a, blocks: 1000, frames: 100, params: params(bpm: 97, subs: 2))
        let tb = ticks(&b, blocks: 100, frames: 1000, params: params(bpm: 97, subs: 2))
        #expect(ta.map(\.frame) == tb.map(\.frame))
    }

    @Test("a BPM change lands on the next beat")
    func bpmChangeNextBeat() {
        var sched = MetronomeScheduler(sampleRate: 48_000)
        var out: [Int] = []
        var frame = 0
        for block in 0..<400 {
            // Switch to 60 BPM after tick 1 has fired (frame 24000 at 120 BPM), mid-beat.
            let p = block >= 60 ? params(bpm: 60) : params(bpm: 120)
            sched.process(frames: 512, params: p) { off, _ in out.append(frame + off) }
            frame += 512
        }
        #expect(out[0] == 0)
        #expect(out[1] == 24_000)          // 120 BPM beat
        #expect(out[2] == 48_000)          // already latched at 120: interval before the change stays
        #expect(abs(out[3] - out[2] - 48_000) <= 1)  // next beat uses 60 BPM
    }

    @Test("subdivisions split the beat evenly")
    func subdivisions() {
        for subs in 1...4 {
            var sched = MetronomeScheduler(sampleRate: 48_000)
            let t = ticks(&sched, blocks: 1000, frames: 256, params: params(bpm: 120, subs: subs))
            let step = 24_000.0 / Double(subs)
            for (i, e) in t.prefix(8).enumerated() {
                #expect(abs(Double(e.frame) - Double(i) * step) < 1)
                #expect(e.tick.sub == i % subs)
                #expect(e.tick.isSubdivision == (i % subs != 0))
            }
        }
    }

    @Test("accent only on beat 1, sub 0, and only when enabled")
    func accent() {
        var sched = MetronomeScheduler(sampleRate: 48_000)
        let t = ticks(&sched, blocks: 800, frames: 256, params: params(bpm: 240, beats: 3, subs: 2))
        for e in t {
            #expect(e.tick.isAccent == (e.tick.beat == 0 && e.tick.sub == 0))
        }
        #expect(t.map(\.tick.beat).prefix(8) == [0, 0, 1, 1, 2, 2, 0, 0])
        var off = MetronomeScheduler(sampleRate: 48_000)
        #expect(ticks(&off, blocks: 400, frames: 256, params: params(accent: false)).allSatisfy { !$0.tick.isAccent })
    }

    @Test("shrinking the bar wraps the beat counter")
    func barShrink() {
        var sched = MetronomeScheduler(sampleRate: 48_000)
        var beats: [Int] = []
        for block in 0..<200 {
            sched.process(frames: 512, params: params(bpm: 300, beats: block < 20 ? 8 : 2)) { _, t in beats.append(t.beat) }
        }
        #expect(beats.allSatisfy { $0 < 8 })
        #expect(beats.suffix(6).allSatisfy { $0 < 2 })
    }

    @Test("voice decays to silence and subdivisions are quieter")
    func voice() {
        var v = MetronomeVoice(sampleRate: 48_000)
        for sound in MetronomeSound.allCases {
            v.trigger(MetronomeTick(beat: 0, sub: 0, isAccent: true), sound: sound)
            var peak: Float = 0, n = 0
            while v.isSounding { peak = max(peak, abs(v.next())); n += 1 }
            #expect(peak > 0.3 && peak <= 1.001)
            #expect(n > 0 && n < 48_000 / 10)
            v.trigger(MetronomeTick(beat: 0, sub: 1, isAccent: false), sound: sound)
            var subPeak: Float = 0
            while v.isSounding { subPeak = max(subPeak, abs(v.next())) }
            #expect(subPeak < peak)
        }
    }
}

@Suite("Metronome settings")
@MainActor
struct MetronomeSettingsTests {

    @Test("round trip through SettingsManager.Settings")
    func roundTrip() throws {
        var s = SettingsManager.Settings()
        s.metronome.bpm = 144
        s.metronome.beatsPerBar = 7
        s.metronome.subdivision = .triplets
        s.metronome.sound = .wood
        s.metronome.accentEnabled = false
        s.metronome.volume = 0.25
        s.metronome.outputDeviceUID = "uid-1"
        s.metronome.showStrip = true
        let decoded = try JSONDecoder().decode(SettingsManager.Settings.self, from: JSONEncoder().encode(s))
        #expect(decoded.metronome == s.metronome)
        #expect(decoded.version == 19)
    }

    @Test("old files without the key get defaults; bad values are clamped")
    func defaultsAndClamp() throws {
        let old = try JSONDecoder().decode(SettingsManager.Settings.self, from: Data("{\"version\": 13}".utf8))
        #expect(old.metronome == MetronomeSettings())
        let bad = try JSONDecoder().decode(MetronomeSettings.self, from: Data("{\"bpm\": 9000, \"beatsPerBar\": 0, \"volume\": 4, \"sound\": 99}".utf8))
        #expect(bad.bpm == 300 && bad.beatsPerBar == 1 && bad.volume == 1 && bad.sound == .click)
        let partial = try JSONDecoder().decode(MetronomeSettings.self, from: Data("{\"bpm\": 90}".utf8))
        #expect(partial.bpm == 90 && partial.beatsPerBar == 4 && partial.accentEnabled)
    }

    @Test("controller edits persist without starting audio")
    func controllerPersists() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("metronome-\(UUID().uuidString)")
        let manager = SettingsManager(directory: dir)
        let controller = MetronomeController(settingsManager: manager)
        controller.setBPM(500)
        #expect(controller.settings.bpm == 300)
        controller.setBPM(10)
        #expect(controller.settings.bpm == 30)
        controller.apply(MetronomeURLCommand(power: .off, bpm: 88))
        #expect(manager.metronomeSettings.bpm == 88)
        #expect(!controller.isRunning)
    }
}

@Suite("Metronome URL")
struct MetronomeURLTests {
    private func items(_ query: String) -> [URLQueryItem] {
        URLComponents(string: "bettertune://metronome?\(query)")?.queryItems ?? []
    }

    @Test("on and bpm parse")
    func parse() {
        #expect(MetronomeURLCommand.parse(items("on=true")) == .init(power: .on, bpm: nil))
        #expect(MetronomeURLCommand.parse(items("on=false")) == .init(power: .off, bpm: nil))
        #expect(MetronomeURLCommand.parse(items("on=toggle&bpm=90")) == .init(power: .toggle, bpm: 90))
        #expect(MetronomeURLCommand.parse(items("ON=YES&BPM=300")) == .init(power: .on, bpm: 300))
        #expect(MetronomeURLCommand.parse(items("bpm=60")) == .init(power: nil, bpm: 60))
    }

    @Test("no parameters toggles")
    func bare() {
        #expect(MetronomeURLCommand.parse([]) == .init(power: .toggle, bpm: nil))
    }

    @Test("invalid values are rejected")
    func invalid() {
        #expect(MetronomeURLCommand.parse(items("on=maybe")) == nil)
        #expect(MetronomeURLCommand.parse(items("bpm=29")) == nil)
        #expect(MetronomeURLCommand.parse(items("bpm=301")) == nil)
        #expect(MetronomeURLCommand.parse(items("bpm=fast")) == nil)
    }

    @Test("shortcut action exists and does not repeat")
    func shortcut() {
        #expect(ShortcutAction.allCases.contains(.toggleMetronome))
        #expect(ShortcutAction.toggleMetronome.supportsRepeat == false)
        #expect(ShortcutAction.toggleMetronome.displayName(enLocale) == "Toggle Metronome")
    }
}

@Suite("Metronome bus restart")
struct MetronomeBusRestartTests {
    private func clickFrames(_ buf: [Float]) -> [Int] { buf.indices.filter { buf[$0] != 0 } }

    @Test("a restart on the bus path begins at beat 0 with an immediate click")
    func restartIsFresh() {
        let state = MetronomeRenderState()
        state.bpm.store(30, ordering: .relaxed)
        let renderer = MetronomeBusRenderer(state: state)
        var buf = [Float](repeating: 0, count: 24_000)
        // 1.5 s: click at 0 (beat 0), click at 2 s not yet; the stop lands mid-beat.
        buf.withUnsafeMutableBufferPointer { renderer.render(mono: $0.baseAddress!, frames: 24_000, sampleRate: 48_000) }
        #expect(clickFrames(buf).first == 0)

        renderer.reset()
        buf.withUnsafeMutableBufferPointer { renderer.render(mono: $0.baseAddress!, frames: 512, sampleRate: 48_000) }
        #expect(clickFrames(Array(buf[0..<512])).first == 0)
        #expect(state.lastBeat.load(ordering: .relaxed) == 0)
        #expect(state.beatSerial.load(ordering: .relaxed) == 1)
    }

    @Test("stopping the feeder drops the frames queued for the old run")
    func feederStopDrains() throws {
        let source = try #require(BusInternalSource(capacityFrames: 4096))
        let feeder = BusInternalFeeder(source: source)
        feeder.start(render: { mono, frames, _ in for i in 0..<frames { mono[i] = 0.1 } }, runsOnTimer: false)
        feeder.step()
        #expect(source.queuedFrames > 0)
        feeder.stop()
        #expect(source.queuedFrames == 0)
    }
}

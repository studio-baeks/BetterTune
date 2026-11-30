// FineTune/Audio/Metronome/MetronomeScheduler.swift
// BetterTune: sample-accurate beat timing, click synthesis and tap tempo. Pure value types with no
// allocation, locking or logging, so the render block can run them directly.
import Foundation

nonisolated struct MetronomeTick: Equatable, Sendable {
    /// 0-based beat within the bar.
    var beat: Int
    /// 0 = on the beat, 1... = subdivision.
    var sub: Int
    var isAccent: Bool
    var isSubdivision: Bool { sub > 0 }
}

nonisolated struct MetronomeParams: Equatable, Sendable {
    var bpm: Int
    var beatsPerBar: Int
    var subdivision: Int
    var accent: Bool
}

/// Decides where clicks land. BPM, bar length and subdivision are latched at the start of each beat,
/// so a change takes effect on the next beat. The fractional part of every interval is carried in
/// `untilNext`, so there is no drift over time.
nonisolated struct MetronomeScheduler: Sendable {
    var sampleRate: Double
    /// Frames from the start of the next block to the next tick.
    private(set) var untilNext: Double = 0
    private(set) var beat = 0
    private(set) var sub = 0
    private var beatLength: Double = 0
    private var latchedSubs = 1

    init(sampleRate: Double) { self.sampleRate = sampleRate }

    mutating func reset() {
        untilNext = 0; beat = 0; sub = 0; beatLength = 0; latchedSubs = 1
    }

    /// Frames in one beat at `bpm`.
    static func beatLength(bpm: Int, sampleRate: Double) -> Double {
        sampleRate * 60 / Double(max(bpm, 1))
    }

    /// Calls `onTick(frameOffset, tick)` for every tick that starts inside this block of `frames`.
    mutating func process(frames: Int, params: MetronomeParams, onTick: (Int, MetronomeTick) -> Void) {
        var t = untilNext
        let end = Double(frames)
        while t < end {
            if sub == 0 {
                beatLength = Self.beatLength(bpm: params.bpm, sampleRate: sampleRate)
                latchedSubs = max(1, params.subdivision)
                if beat >= params.beatsPerBar { beat = 0 }
            }
            onTick(Int(t), MetronomeTick(beat: beat, sub: sub, isAccent: params.accent && beat == 0 && sub == 0))
            t += beatLength / Double(latchedSubs)
            sub += 1
            if sub >= latchedSubs {
                sub = 0
                beat = (beat + 1) % max(1, params.beatsPerBar)
            }
        }
        untilNext = t - end
    }
}

/// One synthesized click voice (monophonic: a new tick restarts it).
nonisolated struct MetronomeVoice: Sendable {
    private var age = 0
    private var length = 0
    private var freq = 0.0
    private var gain = 0.0
    private var decay = 1.0
    private var env = 0.0
    private var sound: MetronomeSound = .click
    private var phase = 0.0
    private var phase2 = 0.0
    let sampleRate: Double

    init(sampleRate: Double) { self.sampleRate = sampleRate }

    var isSounding: Bool { age < length }

    mutating func trigger(_ tick: MetronomeTick, sound: MetronomeSound) {
        self.sound = sound
        age = 0
        phase = 0; phase2 = 0
        env = 1
        let accent = tick.isAccent
        gain = tick.isSubdivision ? 0.4 : (accent ? 1.0 : 0.75)
        let ms: Double
        switch sound {
        case .click: freq = accent ? 2000 : 1500; ms = 25
        case .wood: freq = accent ? 1000 : 750; ms = 45
        case .beep: freq = accent ? 1320 : 880; ms = 70
        }
        length = Int(sampleRate * ms / 1000)
        // Exponential tail reaching about -60 dB at the end (beep uses a flat body + linear release).
        decay = pow(0.001, 1 / Double(max(length, 1)))
    }

    mutating func next() -> Float {
        guard age < length else { return 0 }
        defer { age += 1 }
        let twoPi = 2 * Double.pi
        phase += twoPi * freq / sampleRate
        if phase > twoPi { phase -= twoPi }
        var s: Double
        switch sound {
        case .click:
            s = sin(phase) * env
            env *= decay
        case .wood:
            phase2 += twoPi * freq * 2.3 / sampleRate
            if phase2 > twoPi { phase2 -= twoPi }
            s = (sin(phase) + 0.5 * sin(phase2)) * 0.67 * env
            env *= decay
        case .beep:
            let attack = Int(sampleRate * 0.003)
            let release = length / 3
            var e = 1.0
            if age < attack { e = Double(age) / Double(max(attack, 1)) }
            if age > length - release { e = min(e, Double(length - age) / Double(max(release, 1))) }
            s = sin(phase) * e
        }
        s *= gain
        return Float(s)
    }
}

/// Tap tempo: average of the last 4 taps, history cleared after a 2 s pause.
nonisolated struct TapTempo: Sendable {
    static let maxTaps = 4
    static let resetInterval: TimeInterval = 2

    private(set) var taps: [TimeInterval] = []

    /// Registers a tap at `time` (seconds, monotonic). Returns the BPM once at least two taps exist.
    mutating func tap(at time: TimeInterval) -> Int? {
        if let last = taps.last, time - last > Self.resetInterval { taps.removeAll() }
        taps.append(time)
        if taps.count > Self.maxTaps { taps.removeFirst(taps.count - Self.maxTaps) }
        guard taps.count >= 2, let first = taps.first, let last = taps.last, last > first else { return nil }
        let interval = (last - first) / Double(taps.count - 1)
        return MetronomeSettings.clampBPM(Int((60 / interval).rounded()))
    }

    mutating func reset() { taps.removeAll() }
}

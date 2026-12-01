// FineTuneTests/TestSignalGeneratorTests.swift
// BetterTune: alignment test signals — click spacing, levels, fades, member routing, pink-noise
// level and spectrum, and the lane renderer. No audio hardware is used.

import AudioToolbox
import Testing
import Foundation
@testable import FineTune

@Suite("Test signal generator")
struct TestSignalGeneratorTests {

    private static let rate: Double = 48_000
    private static var level: Float { TestSignalGenerator.level }

    /// Renders `frames` frames in blocks of `block`, returning one array per member.
    private func render(_ generator: TestSignalGenerator, frames: Int, block: Int = 512) -> [[Float]] {
        let members = generator.memberCount
        var output = [[Float]](repeating: [], count: members)
        var planar = [Float](repeating: 0, count: members * block)
        var done = 0
        while done < frames {
            let n = min(block, frames - done)
            planar.withUnsafeMutableBufferPointer { generator.render(frames: n, into: $0.baseAddress!) }
            for m in 0..<members {
                output[m].append(contentsOf: planar[(m * n)..<(m * n + n)])
            }
            done += n
        }
        return output
    }

    /// Start frames of bursts: first sample above `threshold` after at least `gap` quiet frames.
    private func burstStarts(_ x: [Float], threshold: Float = 1e-3, gap: Int = 200) -> [Int] {
        var starts: [Int] = []
        var quiet = gap
        for (i, v) in x.enumerated() {
            if abs(v) > threshold {
                if quiet >= gap { starts.append(i) }
                quiet = 0
            } else {
                quiet += 1
            }
        }
        return starts
    }

    private func rms(_ x: ArraySlice<Float>) -> Float {
        let sum = x.reduce(Double(0)) { $0 + Double($1) * Double($1) }
        return Float((sum / Double(x.count)).squareRoot())
    }

    private func db(_ ratio: Float) -> Float { 20 * log10f(ratio) }

    // MARK: Layout

    @Test("derived timing at 48 kHz")
    func timing() {
        let g = TestSignalGenerator(kind: .clickTrain, memberCount: 2, sampleRate: Self.rate)
        #expect(g.periodFrames == 24_000)
        #expect(g.firstClickFrame == 4_800)
        #expect(g.clickFrames == 96)
        #expect(g.fadeFrames == 480)
    }

    @Test("level is -18 dBFS")
    func levelConstant() {
        #expect(abs(db(Self.level) + 18) < 1e-4)
    }

    // MARK: Click train

    @Test("clicks come twice a second, exactly one period apart", arguments: [44_100.0, 48_000.0, 96_000.0])
    func clickSpacing(rate: Double) {
        let g = TestSignalGenerator(kind: .clickTrain, memberCount: 1, sampleRate: rate)
        let seconds = 3
        let x = render(g, frames: Int(rate) * seconds)[0]
        let starts = burstStarts(x)
        #expect(starts.count == 6)
        for (a, b) in zip(starts, starts.dropFirst()) {
            #expect(b - a == g.periodFrames)
        }
        // First click begins after the 100 ms lead-in.
        #expect(starts[0] >= g.firstClickFrame)
        #expect(starts[0] < g.firstClickFrame + Int(rate / 2_000))
    }

    @Test("click peak is -18 dBFS and a click lasts about 2 ms")
    func clickLevelAndLength() {
        let g = TestSignalGenerator(kind: .clickTrain, memberCount: 1, sampleRate: Self.rate)
        let x = render(g, frames: 30_000)[0]
        let peak = x.map { abs($0) }.max() ?? 0
        #expect(abs(db(peak / Self.level)) < 0.01)

        let start = g.firstClickFrame
        let outside = x[0..<start] + x[(start + g.clickFrames)...(start + 10_000)]
        #expect((outside.map { abs($0) }.max() ?? 1) == 0)
    }

    @Test("a click train plays the same click on every member")
    func clickTrainAllMembers() {
        let g = TestSignalGenerator(kind: .clickTrain, memberCount: 3, sampleRate: Self.rate)
        let out = render(g, frames: 30_000)
        #expect(out[0] == out[1])
        #expect(out[1] == out[2])
        #expect(out[0].contains { $0 != 0 })
    }

    @Test("output does not depend on the block size", arguments: [64, 480, 511, 4_096])
    func blockSizeIndependence(block: Int) {
        let reference = render(TestSignalGenerator(kind: .alternatingClicks, memberCount: 2, sampleRate: Self.rate), frames: 60_000, block: 60_000)
        let blocked = render(TestSignalGenerator(kind: .alternatingClicks, memberCount: 2, sampleRate: Self.rate), frames: 60_000, block: block)
        #expect(reference == blocked)
    }

    // MARK: Alternating clicks

    @Test("alternating clicks visit the members in turn")
    func alternating() {
        let g = TestSignalGenerator(kind: .alternatingClicks, memberCount: 3, sampleRate: Self.rate)
        let out = render(g, frames: Int(Self.rate) * 3)
        let starts = out.map { burstStarts($0) }
        // Clicks at 0.1, 0.6, 1.1, 1.6, 2.1, 2.6 s go to members 0, 1, 2, 0, 1, 2.
        #expect(starts[0].count == 2)
        #expect(starts[1].count == 2)
        #expect(starts[2].count == 2)
        #expect(starts[1][0] - starts[0][0] == g.periodFrames)
        #expect(starts[2][0] - starts[1][0] == g.periodFrames)
        #expect(starts[0][1] - starts[2][0] == g.periodFrames)
        // Never two members at once.
        for i in 0..<out[0].count {
            let active = (0..<3).filter { out[$0][i] != 0 }.count
            #expect(active <= 1)
        }
    }

    @Test("click-to-member mapping wraps")
    func memberMapping() {
        let g = TestSignalGenerator(kind: .alternatingClicks, memberCount: 2, sampleRate: Self.rate)
        #expect(g.member(forClick: 0) == 0)
        #expect(g.member(forClick: 1) == 1)
        #expect(g.member(forClick: 2) == 0)
        let all = TestSignalGenerator(kind: .clickTrain, memberCount: 2, sampleRate: Self.rate)
        #expect(all.member(forClick: 5) == nil)
    }

    // MARK: Fades

    @Test("the signal fades in over 10 ms")
    func fadeIn() {
        let g = TestSignalGenerator(kind: .pinkNoise, memberCount: 1, sampleRate: Self.rate)
        let x = render(g, frames: 4_800)[0]
        #expect(abs(x[0]) < 0.001)
        let early = rms(x[0..<48])
        let settled = rms(x[2_400..<4_800])
        #expect(early < settled * 0.1)
        // Envelope is non-decreasing over the fade, measured in 48-sample slices.
        var last: Float = 0
        for slice in 0..<8 {
            let level = rms(x[(slice * 48)..<((slice + 1) * 48)])
            #expect(level >= last * 0.5)  // noise is random; the trend must be upward
            last = level
        }
    }

    @Test("requestStop fades out over 10 ms and then reports finished")
    func fadeOut() {
        let g = TestSignalGenerator(kind: .pinkNoise, memberCount: 1, sampleRate: Self.rate)
        _ = render(g, frames: 9_600)
        #expect(!g.isFinished)
        g.requestStop()
        let tail = render(g, frames: 2_400)[0]
        #expect(g.isFinished)
        #expect(tail[0..<24].contains { $0 != 0 })
        #expect(tail[(g.fadeFrames + 8)...].allSatisfy { abs($0) < 1e-9 })
        // Still silent afterwards.
        #expect(render(g, frames: 512)[0].allSatisfy { $0 == 0 })
    }

    // MARK: Pink noise

    @Test("pink noise RMS is -18 dBFS", arguments: [44_100.0, 48_000.0])
    func noiseLevel(rate: Double) {
        let g = TestSignalGenerator(kind: .pinkNoise, memberCount: 1, sampleRate: rate)
        let x = render(g, frames: Int(rate) * 8)[0]
        let measured = rms(x[Int(rate / 10)...])
        #expect(abs(db(measured / Self.level)) < 0.5)
        #expect((x.map { abs($0) }.max() ?? 0) < 1)
    }

    @Test("noise is mono: every member gets the same samples")
    func noiseMono() {
        let g = TestSignalGenerator(kind: .pinkNoise, memberCount: 3, sampleRate: Self.rate)
        let out = render(g, frames: 9_600)
        #expect(out[0] == out[1] && out[1] == out[2])
    }

    @Test("noise is deterministic")
    func noiseDeterministic() {
        let a = render(TestSignalGenerator(kind: .pinkNoise, memberCount: 1, sampleRate: Self.rate), frames: 9_600)
        let b = render(TestSignalGenerator(kind: .pinkNoise, memberCount: 1, sampleRate: Self.rate), frames: 9_600)
        #expect(a == b)
    }

    @Test("pink noise falls 3 dB per octave")
    func noiseSpectrum() {
        let g = TestSignalGenerator(kind: .pinkNoise, memberCount: 1, sampleRate: Self.rate)
        let x = render(g, frames: Int(Self.rate) * 12)[0]
        let psd = Self.welchPSD(x.dropFirst(4_800).map(Double.init), segment: 8_192, rate: Self.rate)

        // Octave band power per hertz at 250 Hz … 8 kHz centres.
        let centres = [250.0, 500, 1_000, 2_000, 4_000, 8_000]
        var perHzDB: [Double] = []
        for fc in centres {
            let low = fc / 2.0.squareRoot(), high = fc * 2.0.squareRoot()
            var power = 0.0
            var bins = 0
            for (bin, p) in psd.enumerated() {
                let f = Double(bin) * Self.rate / 8_192
                if f >= low && f < high { power += p; bins += 1 }
            }
            perHzDB.append(10 * log10(power / Double(bins)))
        }

        // Linear regression of dB against log2(frequency): slope in dB per octave.
        let xs = (0..<centres.count).map(Double.init)
        let meanX = xs.reduce(0, +) / Double(xs.count)
        let meanY = perHzDB.reduce(0, +) / Double(perHzDB.count)
        let slope = zip(xs, perHzDB).reduce(0.0) { $0 + ($1.0 - meanX) * ($1.1 - meanY) }
            / xs.reduce(0.0) { $0 + ($1 - meanX) * ($1 - meanX) }
        #expect(abs(slope + 3) < 0.3, "slope was \(slope) dB/octave")

        // Octave band energy is flat (that is what -3 dB/oct means).
        for (i, fc) in centres.enumerated() {
            let bandDB = perHzDB[i] + 10 * log10(fc * (2.0.squareRoot() - 1 / 2.0.squareRoot()))
            let reference = perHzDB[0] + 10 * log10(centres[0] * (2.0.squareRoot() - 1 / 2.0.squareRoot()))
            #expect(abs(bandDB - reference) < 1.5, "band \(fc) Hz off by \(bandDB - reference) dB")
        }
    }

    // MARK: Pink source

    @Test("pink source gain brings its RMS to the target")
    func pinkGain() {
        let gain = PinkNoiseSource.gain(forRMS: 0.1)
        var source = PinkNoiseSource()
        for _ in 0..<4_096 { _ = source.next() }
        var sum = 0.0
        let count = 1 << 16
        for _ in 0..<count {
            let v = Double(source.next() * gain)
            sum += v * v
        }
        #expect(abs((sum / Double(count)).squareRoot() - 0.1) < 0.005)
    }

    @Test("a zero seed still produces noise")
    func zeroSeed() {
        var source = PinkNoiseSource(seed: 0)
        let values = (0..<256).map { _ in source.next() }
        #expect(values.contains { $0 != 0 })
    }

    // MARK: Welch PSD (test helper)

    /// Averaged periodogram with a Hann window; returns `segment / 2` bins.
    private static func welchPSD(_ x: [Double], segment: Int, rate: Double) -> [Double] {
        let window = (0..<segment).map { 0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(segment)) }
        let windowPower = window.reduce(0) { $0 + $1 * $1 }
        var accumulated = [Double](repeating: 0, count: segment / 2)
        var segments = 0
        var start = 0
        while start + segment <= x.count {
            var re = (0..<segment).map { x[start + $0] * window[$0] }
            var im = [Double](repeating: 0, count: segment)
            fft(&re, &im)
            for k in 0..<(segment / 2) {
                accumulated[k] += (re[k] * re[k] + im[k] * im[k]) / (windowPower * rate)
            }
            segments += 1
            start += segment
        }
        return accumulated.map { $0 / Double(max(1, segments)) }
    }

    /// In-place radix-2 FFT.
    private static func fft(_ re: inout [Double], _ im: inout [Double]) {
        let n = re.count
        var j = 0
        for i in 1..<n {
            var bit = n >> 1
            while j & bit != 0 { j ^= bit; bit >>= 1 }
            j ^= bit
            if i < j { re.swapAt(i, j); im.swapAt(i, j) }
        }
        var len = 2
        while len <= n {
            let angle = -2 * Double.pi / Double(len)
            let wr = cos(angle), wi = sin(angle)
            var i = 0
            while i < n {
                var cr = 1.0, ci = 0.0
                for k in 0..<(len / 2) {
                    let a = i + k, b = i + k + len / 2
                    let tr = re[b] * cr - im[b] * ci
                    let ti = re[b] * ci + im[b] * cr
                    re[b] = re[a] - tr; im[b] = im[a] - ti
                    re[a] += tr; im[a] += ti
                    let next = cr * wr - ci * wi
                    ci = cr * wi + ci * wr
                    cr = next
                }
                i += len
            }
            len <<= 1
        }
    }
}

// MARK: - Renderer through lanes

@Suite("Test signal renderer")
@MainActor
struct TestSignalRendererTests {

    private static let rate: Double = 48_000

    /// Two stereo devices, one buffer each.
    private func makeRenderer(kind: TestSignalKind, delays: [Double], gains: [Float] = [1, 1], channelModes: [LaneChannelMode] = [.stereo, .stereo]) -> TestSignalRenderer {
        let layout = LaneLayout(
            lanes: [
                LaneLayout.Lane(deviceUID: "a", bufferIndex: 0, bufferChannels: 2, leftChannel: 0, rightChannel: 1),
                LaneLayout.Lane(deviceUID: "b", bufferIndex: 1, bufferChannels: 2, leftChannel: 0, rightChannel: 1),
            ],
            outputBufferCount: 2
        )
        let uids = ["a", "b"]
        let lanes = LaneSet(layout: layout, sampleRate: Self.rate, settings: { uid in
            let index = uids.firstIndex(of: uid) ?? 0
            var s = LaneSettings()
            s.delayMs = delays[index]
            s.gain = gains[index]
            s.channelMode = channelModes[index]
            return s
        }, maxFrames: 1_024)
        let generator = TestSignalGenerator(kind: kind, memberCount: 2, sampleRate: Self.rate)
        return TestSignalRenderer(generator: generator, lanes: lanes)
    }

    /// Runs `cycles` IO cycles of `frames` frames; returns interleaved stereo per device.
    private func run(_ renderer: TestSignalRenderer, cycles: Int, frames: Int) -> [[Float]] {
        let bufferCount = 2
        let listSize = MemoryLayout<AudioBufferList>.size + (bufferCount - 1) * MemoryLayout<AudioBuffer>.size
        let raw = UnsafeMutableRawPointer.allocate(byteCount: listSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        let list = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        list.pointee.mNumberBuffers = UInt32(bufferCount)

        var storage = [[Float]](repeating: [Float](repeating: 7, count: frames * 2), count: bufferCount)  // 7 = garbage the renderer must clear
        var result = [[Float]](repeating: [], count: bufferCount)
        for _ in 0..<cycles {
            let buffers = UnsafeMutableAudioBufferListPointer(list)
            var pointers: [UnsafeMutablePointer<Float>] = []
            for i in 0..<bufferCount {
                let p = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
                p.initialize(repeating: 7, count: frames * 2)
                pointers.append(p)
                buffers[i] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 2 * MemoryLayout<Float>.size), mData: p)
            }
            renderer.render(into: list)
            for i in 0..<bufferCount {
                storage[i] = Array(UnsafeBufferPointer(start: pointers[i], count: frames * 2))
                result[i].append(contentsOf: storage[i])
                pointers[i].deallocate()
            }
        }
        return result
    }

    private func firstNonZeroFrame(_ x: [Float]) -> Int? {
        stride(from: 0, to: x.count, by: 2).first { abs(x[$0]) > 1e-4 }.map { $0 / 2 }
    }

    @Test("a click lands on both devices, and a member delay shifts only its own lane")
    func delayShiftsLane() {
        let renderer = makeRenderer(kind: .clickTrain, delays: [0, 5])
        let out = run(renderer, cycles: 20, frames: 512)  // 10 240 frames, past the first click
        let a = firstNonZeroFrame(out[0])
        let b = firstNonZeroFrame(out[1])
        #expect(a != nil && b != nil)
        // 5 ms at 48 kHz is exactly 240 frames.
        #expect((b ?? 0) - (a ?? 0) == 240)
        #expect((a ?? 0) >= 4_800)
    }

    @Test("the renderer clears buffers and writes both channels of a stereo lane")
    func clearsAndFillsBothChannels() {
        let renderer = makeRenderer(kind: .pinkNoise, delays: [0, 0])
        let out = run(renderer, cycles: 40, frames: 512)
        #expect(!out[0].contains(7))
        #expect(!out[1].contains(7))
        let tail = Array(out[0].suffix(2_000))
        for i in stride(from: 0, to: tail.count, by: 2) { #expect(tail[i] == tail[i + 1]) }
        #expect(tail.contains { $0 != 0 })
    }

    @Test("alternating clicks reach one lane at a time")
    func alternatingLanes() {
        let renderer = makeRenderer(kind: .alternatingClicks, delays: [0, 0])
        let out = run(renderer, cycles: 120, frames: 512)  // 61 440 frames: clicks at 0.1 s and 0.6 s, then 1.1 s
        let a = firstNonZeroFrame(out[0])
        let b = firstNonZeroFrame(out[1])
        #expect(a != nil && b != nil)
        #expect((b ?? 0) - (a ?? 0) == 24_000)
    }

    @Test("a muted lane stays silent, trim scales the other")
    func gainAndMute() {
        let gain = powf(10, -6 / 20)
        let renderer = makeRenderer(kind: .clickTrain, delays: [0, 0], gains: [0, gain])
        let out = run(renderer, cycles: 20, frames: 512)
        #expect(out[0].allSatisfy { $0 == 0 })
        let peak = out[1].map { abs($0) }.max() ?? 0
        #expect(abs(peak - TestSignalGenerator.level * gain) < 0.002)
    }

    @Test("single-channel modes put the click on both channels of the lane")
    func monoChannelMode() {
        let renderer = makeRenderer(kind: .clickTrain, delays: [0, 0], channelModes: [.leftOnly, .rightOnly])
        let out = run(renderer, cycles: 20, frames: 512)
        for lane in out {
            for i in stride(from: 0, to: lane.count, by: 2) { #expect(lane[i] == lane[i + 1]) }
        }
    }

    @Test("an empty buffer list renders nothing and does not crash")
    func emptyList() {
        let renderer = makeRenderer(kind: .clickTrain, delays: [0, 0])
        let raw = UnsafeMutableRawPointer.allocate(byteCount: MemoryLayout<AudioBufferList>.size, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        let list = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        list.pointee.mNumberBuffers = 0
        renderer.render(into: list)
    }
}

@Suite("TestSignalPlayer membership")
struct TestSignalMembershipTests {
    @Test("an aggregate member is compared as itself, not as its sub-devices")
    func aggregateMemberIsStable() {
        #expect(!TestSignalPlayer.membershipChanged(connected: ["AGG", "spk"], sessionMembers: ["spk", "AGG"]))
        #expect(TestSignalPlayer.membershipChanged(connected: ["spk"], sessionMembers: ["spk", "AGG"]))
    }
}

@Suite("TestSignalPlayer deferred bus stop")
struct TestSignalDeferredStopTests {
    @Test("a stop scheduled before a newer bus tone started is dropped")
    func staleStopDropped() {
        #expect(!TestSignalPlayer.deferredBusStopApplies(scheduled: 0, current: 1, busActive: true))
        #expect(!TestSignalPlayer.deferredBusStopApplies(scheduled: 0, current: 1, busActive: false))
        #expect(!TestSignalPlayer.deferredBusStopApplies(scheduled: 1, current: 1, busActive: true))
        #expect(TestSignalPlayer.deferredBusStopApplies(scheduled: 1, current: 1, busActive: false))
    }
}

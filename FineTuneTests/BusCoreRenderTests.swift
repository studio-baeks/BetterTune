// FineTuneTests/BusCoreRenderTests.swift
// BetterTune: offline renders through the whole bus graph with synthetic tap buffers (S4).
import AudioToolbox
import Foundation
import Testing
@testable import FineTune

@Suite("BusCore render")
@MainActor
struct BusCoreRenderTests {
    private typealias T = BusTest

    private func stereoSines(_ abl: BusTestABL, start: Int, tapFrequencies: [Double]) {
        for (tap, f) in tapFrequencies.enumerated() {
            let n = abl.frames
            T.setTap(abl, tap: tap, left: T.sine(n, frequency: f, from: start),
                     right: T.sine(n, frequency: f, amplitude: 0.1, from: start))
        }
    }

    // MARK: Sum and slot mapping

    @Test("N sines sum to the reference within 1e-6, hardware input buffers ignored")
    func sumCorrectness() {
        let store = BusParamStore()
        let core = T.makeCore(store: store, apps: ["a", "b", "c"])
        let total = 4096
        let out = T.run(core, tapChannels: [2, 1, 2], total: total, block: 256) { start, abl in
            let n = abl.frames
            T.setTap(abl, tap: 0, left: T.sine(n, frequency: 440, from: start), right: T.sine(n, frequency: 440, amplitude: 0.1, from: start))
            T.setTap(abl, tap: 1, left: T.sine(n, frequency: 880, amplitude: 0.1, from: start))
            T.setTap(abl, tap: 2, left: T.sine(n, frequency: 1320, from: start), right: T.sine(n, frequency: 1320, amplitude: 0.05, from: start))
        }
        var expectedL = [Float](repeating: 0, count: total)
        var expectedR = expectedL
        for i in 0..<total {
            let a = T.sine(1, frequency: 440, from: i)[0]
            let a2 = T.sine(1, frequency: 440, amplitude: 0.1, from: i)[0]
            let b = T.sine(1, frequency: 880, amplitude: 0.1, from: i)[0]
            let c = T.sine(1, frequency: 1320, from: i)[0]
            let c2 = T.sine(1, frequency: 1320, amplitude: 0.05, from: i)[0]
            expectedL[i] = a + b + c
            expectedR[i] = a2 + b + c2
        }
        #expect(T.maxAbsDifference(out.left[0], expectedL) < 1e-6)
        #expect(T.maxAbsDifference(out.right[0], expectedR) < 1e-6)
    }

    @Test("tap buffers are the trailing buffers of the input list, with and without hardware inputs")
    func trailingBufferMapping() {
        for hardware in [[Int](), [2], [2, 2, 1]] {
            let store = BusParamStore()
            let core = T.makeCore(store: store, apps: ["a", "b"])
            let out = T.run(core, tapChannels: [2, 2], total: 512, block: 128, hardware: hardware) { _, abl in
                let base = hardware.count
                abl.write([Float](repeating: 0.1, count: abl.frames), buffer: base, channel: 0)
                abl.write([Float](repeating: 0.1, count: abl.frames), buffer: base, channel: 1)
                abl.write([Float](repeating: 0.25, count: abl.frames), buffer: base + 1, channel: 0)
                abl.write([Float](repeating: 0.25, count: abl.frames), buffer: base + 1, channel: 1)
            }
            #expect(out.left[0].allSatisfy { abs($0 - 0.35) < 1e-6 }, "hardware layout \(hardware)")
        }
    }

    @Test("a buffer list shorter than the tap count, a NULL buffer and a short buffer degrade to silence")
    func malformedInput() {
        let store = BusParamStore()
        let core = T.makeCore(store: store, apps: ["a", "b"])

        // Too few buffers: nothing is mapped, nothing crashes.
        let short = T.run(core, tapChannels: [2], total: 256, block: 128, hardware: []) { _, abl in
            abl.write([Float](repeating: 0.3, count: abl.frames), buffer: 0, channel: 0)
        }
        #expect(short.left[0].allSatisfy { $0 == 0 })

        // NULL data on tap 0, valid tap 1.
        let nullInput = T.inputList(tapChannels: [2, 2], frames: 256)
        nullInput.write([Float](repeating: 0.3, count: 256), buffer: 3, channel: 0)
        nullInput.write([Float](repeating: 0.3, count: 256), buffer: 3, channel: 1)
        nullInput.setNull(buffer: 2)
        let output = BusTestABL(channels: [2], frames: 256, fill: 7)
        core.render(input: UnsafePointer(nullInput.list), output: output.list, frames: 256)
        #expect(output.read(buffer: 0, channel: 0).allSatisfy { abs($0 - 0.3) < 1e-6 })

        // A tap buffer that holds only 100 of 256 frames: the rest counts as silence.
        let half = T.inputList(tapChannels: [2, 2], frames: 256)
        half.write([Float](repeating: 0.2, count: 256), buffer: 2, channel: 0)
        half.write([Float](repeating: 0.2, count: 256), buffer: 2, channel: 1)
        half.setByteSize(buffer: 2, 100 * 2 * 4)
        let out2 = BusTestABL(channels: [2], frames: 256, fill: 7)
        core.render(input: UnsafePointer(half.list), output: out2.list, frames: 256)
        let l = out2.read(buffer: 0, channel: 0)
        #expect(l[..<100].allSatisfy { abs($0 - 0.2) < 1e-6 })
        #expect(l[100...].allSatisfy { $0 == 0 })
    }

    @Test("a nil input list renders silence and zeroes every output buffer")
    func nilInput() {
        let store = BusParamStore()
        let core = T.makeCore(store: store, apps: ["a"])
        let output = BusTestABL(channels: [2, 2], frames: 128, fill: 7)
        core.render(input: nil, output: output.list, frames: 128)
        #expect(output.read(buffer: 0, channel: 0).allSatisfy { $0 == 0 })
        #expect(output.read(buffer: 1, channel: 1).allSatisfy { $0 == 0 })
    }

    @Test("more than two channels fold to stereo, mono feeds both sides")
    func channelFolding() {
        let store = BusParamStore()
        let core = T.makeCore(store: store, apps: ["mono", "six"])
        let out = T.run(core, tapChannels: [1, 6], total: 256, block: 128) { _, abl in
            let n = abl.frames
            abl.write([Float](repeating: 0.1, count: n), buffer: 2, channel: 0)
            for ch in 0..<6 { abl.write([Float](repeating: ch % 2 == 0 ? 0.2 : 0.4, count: n), buffer: 3, channel: ch) }
        }
        #expect(out.left[0].allSatisfy { abs($0 - 0.3) < 1e-6 })
        #expect(out.right[0].allSatisfy { abs($0 - 0.5) < 1e-6 })
    }

    @Test("the rest strip mixes in with its own gain")
    func restStrip() {
        let store = BusParamStore()
        let core = T.makeCore(store: store, apps: ["a"], rest: true)
        store.updateApp(BusParamStore.restIdentity) { $0.volume = 0.5 }
        // The rest strip starts at its published target only after the ramp; render long enough.
        let out = T.run(core, tapChannels: [2, 2], total: 48_000, block: 512) { _, abl in
            let n = abl.frames
            T.setTap(abl, tap: 0, left: [Float](repeating: 0.1, count: n))
            T.setTap(abl, tap: 1, left: [Float](repeating: 0.4, count: n))
        }
        #expect(abs(out.left[0].last! - 0.3) < 1e-6)
        #expect(core.restStrip != nil)
    }

    // MARK: Gain, balance, EQ

    @Test("volume changes ramp exponentially without steps and settle exactly")
    func gainRamp() {
        let store = BusParamStore()
        let core = T.makeCore(store: store, apps: ["a"])
        let out = T.run(core, tapChannels: [2], total: 48_000, block: 256, before: { start in
            if start == 1024 { store.updateApp(BusAppIdentity("a")) { $0.volume = 0.5 } }
        }) { _, abl in
            T.setTap(abl, tap: 0, left: [Float](repeating: 0.2, count: abl.frames))
        }
        let y = out.left[0]
        #expect(y[1023] == 0.2)
        var worstStep: Float = 0
        for i in 1025..<y.count { worstStep = max(worstStep, abs(y[i] - y[i - 1])) }
        #expect(worstStep < 7.5e-5, "first step is 0.1 * (1 - exp(-1 / (rate * 0.03)))")
        #expect(y[1100] < 0.2 && y[1100] > 0.1)
        #expect(zip(y[1024...], y[1025...]).allSatisfy { $0 >= $1 })
        #expect(abs(y.last! - 0.1) == 0)
    }

    @Test("mute and gate ramp to silence and the strip stops costing")
    func muteAndGate() {
        let store = BusParamStore()
        let core = T.makeCore(store: store, apps: ["a"])
        let out = T.run(core, tapChannels: [2], total: 48_000, block: 256, before: { start in
            if start == 0 { store.updateApp(BusAppIdentity("a")) { $0.isMuted = true } }
        }) { _, abl in
            T.setTap(abl, tap: 0, left: T.sine(abl.frames, frequency: 300))
        }
        #expect(out.left[0].suffix(4000).allSatisfy { $0 == 0 })
        #expect((core.strip(for: BusAppIdentity("a"))?.blocksSkipped ?? 0) > 50, "a muted strip is skipped even with loud input")

        let strip = core.strip(for: BusAppIdentity("a"))!
        store.updateApp(BusAppIdentity("a")) { $0.isMuted = false }
        strip.setGate(0)
        let gated = T.run(core, tapChannels: [2], total: 24_000, block: 256) { _, abl in
            T.setTap(abl, tap: 0, left: [Float](repeating: 0.2, count: abl.frames))
        }
        #expect(gated.left[0].last! == 0, "gate 0 silences the strip")
        strip.setGate(1)
        let open = T.run(core, tapChannels: [2], total: 48_000, block: 256) { _, abl in
            T.setTap(abl, tap: 0, left: [Float](repeating: 0.2, count: abl.frames))
        }
        #expect(abs(open.left[0].last! - 0.2) < 1e-6)
    }

    @Test("balance follows the cosine taper and is exactly unity at centre")
    func balanceLaw() {
        for (balance, expectedL, expectedR): (Float, Float, Float) in
            [(0, 1, 1), (0.5, Float(cos(Double.pi / 4)), 1), (-0.5, 1, Float(cos(Double.pi / 4))), (1, 0, 1), (-1, 1, 0)] {
            let store = BusParamStore()
            store.updateApp(BusAppIdentity("a")) { $0.balance = balance }
            let core = T.makeCore(store: store, apps: ["a"])
            let out = T.run(core, tapChannels: [2], total: 4096, block: 256) { _, abl in
                T.setTap(abl, tap: 0, left: [Float](repeating: 0.4, count: abl.frames), right: [Float](repeating: 0.4, count: abl.frames))
            }
            #expect(abs(out.left[0].last! - 0.4 * expectedL) < 1e-6, "balance \(balance) left")
            #expect(abs(out.right[0].last! - 0.4 * expectedR) < 1e-6, "balance \(balance) right")
        }
    }

    @Test("a balance change ramps instead of stepping")
    func balanceRamp() {
        let store = BusParamStore()
        let core = T.makeCore(store: store, apps: ["a"])
        let out = T.run(core, tapChannels: [2], total: 24_000, block: 256, before: { start in
            if start == 2048 { store.updateApp(BusAppIdentity("a")) { $0.balance = 1 } }
        }) { _, abl in
            T.setTap(abl, tap: 0, left: [Float](repeating: 0.4, count: abl.frames))
        }
        let l = out.left[0]
        var worst: Float = 0
        for i in 1..<l.count { worst = max(worst, abs(l[i] - l[i - 1])) }
        #expect(worst < 1e-3)
        #expect(l.last! == 0)
    }

    @Test("app EQ boosts its band by the set gain; a flat EQ is bit-exact")
    func eqEffect() {
        let store = BusParamStore()
        var gains = [Float](repeating: 0, count: 10)
        gains[5] = 12
        store.updateApp(BusAppIdentity("a")) { $0.eq = EQSettings(bandGains: gains, isEnabled: true) }
        store.updateApp(BusAppIdentity("flat")) { $0.eq = EQSettings(bandGains: [Float](repeating: 0, count: 10), isEnabled: true) }
        let core = T.makeCore(store: store, apps: ["a", "flat"])
        let total = 48_000
        let hot = T.run(core, tapChannels: [2, 2], total: total, block: 512) { start, abl in
            T.setTap(abl, tap: 0, left: T.sine(abl.frames, frequency: 1000, amplitude: 0.05, from: start))
        }
        let input = T.sine(total, frequency: 1000, amplitude: 0.05)
        let gainDB = 20 * log10(T.rms(hot.left[0][24_000...]) / T.rms(input[24_000...]))
        #expect(abs(gainDB - 12) < 0.5, "measured \(gainDB) dB")

        // The flat strip alone passes the signal untouched.
        let store2 = BusParamStore()
        store2.updateApp(BusAppIdentity("flat")) { $0.eq = EQSettings(bandGains: [Float](repeating: 0, count: 10), isEnabled: true) }
        let core2 = T.makeCore(store: store2, apps: ["flat"])
        let flat = T.run(core2, tapChannels: [2], total: 4096, block: 512) { start, abl in
            T.setTap(abl, tap: 0, left: T.sine(abl.frames, frequency: 1000, from: start))
        }
        #expect(flat.left[0] == T.sine(4096, frequency: 1000))
    }

    @Test("master gain, mute and group volume apply once to the mix")
    func masterChain() {
        let store = BusParamStore()
        store.updateMaster { $0.volume = 0.5; $0.groupVolume = 0.5 }
        let core = T.makeCore(store: store, apps: ["a", "b"])
        let out = T.run(core, tapChannels: [2, 2], total: 4096, block: 256) { _, abl in
            T.setTap(abl, tap: 0, left: [Float](repeating: 0.4, count: abl.frames))
            T.setTap(abl, tap: 1, left: [Float](repeating: 0.4, count: abl.frames))
        }
        #expect(abs(out.left[0].last! - 0.2) < 1e-6, "(0.4 + 0.4) x 0.25")
        store.updateMaster { $0.isMuted = true }
        let muted = T.run(core, tapChannels: [2, 2], total: 8192, block: 256) { _, abl in
            T.setTap(abl, tap: 0, left: [Float](repeating: 0.4, count: abl.frames))
        }
        #expect(muted.left[0].last! == 0)
    }

    @Test("the generation gate fades the whole bus")
    func busGate() {
        let store = BusParamStore()
        let core = T.makeCore(store: store, apps: ["a"])
        core.setGate(0)
        let out = T.run(core, tapChannels: [2], total: 8192, block: 256) { _, abl in
            T.setTap(abl, tap: 0, left: [Float](repeating: 0.4, count: abl.frames))
        }
        #expect(out.left[0].last! == 0)
        core.setGate(1)
        let live = T.run(core, tapChannels: [2], total: 8192, block: 256) { _, abl in
            T.setTap(abl, tap: 0, left: [Float](repeating: 0.4, count: abl.frames))
        }
        #expect(abs(live.left[0].last! - 0.4) < 1e-6)
    }

    @Test("a core gated before its first block starts silent, also after a transplant from a live core")
    func gatedGenerationStartsSilent() {
        let store = BusParamStore()
        func constant(_ core: BusCore, total: Int) -> [Float] {
            T.run(core, tapChannels: [2], total: total, block: 256) { _, abl in
                T.setTap(abl, tap: 0, left: [Float](repeating: 0.5, count: abl.frames))
            }.left[0]
        }
        let fresh = T.makeCore(store: store, apps: ["a"])
        fresh.setGate(0)
        let first = constant(fresh, total: 256)
        #expect(first.map { abs($0) }.max()! < 1e-3)

        let old = T.makeCore(store: store, apps: ["a"])
        _ = constant(old, total: 2048)
        let next = T.makeCore(store: store, apps: ["a"])
        next.setGate(0)
        next.transplant(from: old)
        let block = constant(next, total: 256)
        #expect(block.map { abs($0) }.max()! < 1e-3)
        next.setGate(1)
        #expect(abs(constant(next, total: 8192).last! - 0.5) < 1e-6)
    }

    @Test("a gated new core is silent from its first sample, also after a transplant")
    func gatedFirstBlockSilent() {
        func loud(_ core: BusCore) -> [Float] {
            T.run(core, tapChannels: [2], total: 256, block: 256) { _, abl in
                T.setTap(abl, tap: 0, left: [Float](repeating: 0.4, count: abl.frames))
            }.left[0]
        }
        let store = BusParamStore()
        let fresh = T.makeCore(store: store, apps: ["a"])
        fresh.setGate(0, snap: true)
        #expect((loud(fresh).map { abs($0) }.max() ?? 1) == 0)

        let live = T.makeCore(store: store, apps: ["a"])
        _ = loud(live)
        let next = T.makeCore(store: store, apps: ["a"])
        next.setGate(0, snap: true)
        next.transplant(from: live)
        #expect((loud(next).map { abs($0) }.max() ?? 1) == 0)
    }

    // MARK: Lanes

    @Test("lane delays are sample-accurate for odd block sizes and lanes route to their own buffers")
    func laneDelays() {
        let store = BusParamStore()
        store.updateLane("a") { $0.settings.delayMs = 10 }
        store.updateLane("b") { $0.settings.delayMs = 2.5 }
        let core = T.makeCore(store: store, apps: ["x"], lanes: ["a", "b"])
        let out = T.run(core, tapChannels: [2], total: 4000, block: 173, outputBuffers: [2, 2, 2]) { start, abl in
            if start == 0 { T.setTap(abl, tap: 0, left: T.impulse(abl.frames, at: 0)) }
        }
        func firstNonZero(_ x: [Float]) -> Int? { x.firstIndex { abs($0) > 1e-6 } }
        #expect(firstNonZero(out.left[0]) == 480)
        #expect(firstNonZero(out.right[0]) == 480)
        #expect(firstNonZero(out.left[1]) == 120)
        #expect(out.left[0][480] == 0.5 && out.left[1][120] == 0.5)
        #expect(out.left[2].allSatisfy { $0 == 0 } && out.right[2].allSatisfy { $0 == 0 }, "an unrouted buffer is zeroed and never written")
    }

    @Test("lane balance, polarity and channel mode act on the device only")
    func laneParameters() {
        let store = BusParamStore()
        store.updateLane("a") { $0.balance = -1; $0.settings.invertPolarity = true }
        let core = T.makeCore(store: store, apps: ["x"], lanes: ["a", "b"])
        let out = T.run(core, tapChannels: [2], total: 4096, block: 256, outputBuffers: [2, 2]) { _, abl in
            T.setTap(abl, tap: 0, left: [Float](repeating: 0.3, count: abl.frames))
        }
        #expect(abs(out.left[0].last! + 0.3) < 1e-6)
        #expect(out.right[0].last! == 0, "balance -1 silences the right side of lane a")
        #expect(abs(out.left[1].last! - 0.3) < 1e-6 && abs(out.right[1].last! - 0.3) < 1e-6)
    }

    // MARK: Block structure

    @Test("rendering in 4096-frame callbacks equals 17-frame callbacks and 128-frame sub-blocks")
    func blockSizeIndependence() {
        func render(block: Int, maxFrames: Int) -> [Float] {
            let store = BusParamStore()
            var gains = [Float](repeating: 0, count: 10)
            gains[3] = 6
            gains[8] = -5
            store.updateApp(BusAppIdentity("a")) {
                $0.eq = EQSettings(bandGains: gains, isEnabled: true)
                $0.balance = 0.25
                $0.leveler.enabled = true
            }
            store.updateLane("dev") { $0.settings.delayMs = 3 }
            let core = T.makeCore(store: store, apps: ["a", "b"], maxFrames: maxFrames)
            return T.run(core, tapChannels: [2, 2], total: 8192, block: block, before: { start in
                if start == 0 { store.updateApp(BusAppIdentity("b")) { $0.volume = 0.5 } }
            }) { start, abl in
                T.setTap(abl, tap: 0, left: T.sine(abl.frames, frequency: 330, from: start))
                T.setTap(abl, tap: 1, left: T.sine(abl.frames, frequency: 1900, amplitude: 0.1, from: start))
            }.left[0]
        }
        let reference = render(block: 4096, maxFrames: 4096)
        #expect(T.maxAbsDifference(reference, render(block: 17, maxFrames: 4096)) < 1e-5)
        #expect(T.maxAbsDifference(reference, render(block: 4096, maxFrames: 128)) < 1e-5)
    }

    @Test("a non-finite tap sample is contained and does not poison later blocks")
    func nonFiniteInput() {
        let store = BusParamStore()
        var gains = [Float](repeating: 0, count: 10)
        gains[5] = 6
        store.updateApp(BusAppIdentity("a")) { $0.eq = EQSettings(bandGains: gains, isEnabled: true) }
        let core = T.makeCore(store: store, apps: ["a", "b"])
        let out = T.run(core, tapChannels: [2, 2], total: 2048, block: 256) { start, abl in
            var bad = T.sine(abl.frames, frequency: 500, from: start)
            if start == 512 { bad[10] = .nan; bad[20] = .infinity }
            T.setTap(abl, tap: 0, left: bad)
            T.setTap(abl, tap: 1, left: T.sine(abl.frames, frequency: 700, from: start))
        }
        #expect(out.left[0].allSatisfy { $0.isFinite })
        #expect(out.right[0].allSatisfy { $0.isFinite })
        #expect(T.rms(out.left[0][1536...]) > 0.05, "the stream recovers")
    }

    @Test("the IO entry enables flush-to-zero and reports a load")
    func floatEnvironmentAndLoad() {
        let store = BusParamStore()
        let core = T.makeCore(store: store, apps: ["a"])
        let saved = RTFloatEnvironment.enableFlushToZero()
        defer { RTFloatEnvironment.restore(saved) }
        RTFloatEnvironment.restore(saved)
        _ = T.run(core, tapChannels: [2], total: 1024, block: 256) { _, _ in }
        #expect(RTFloatEnvironment.isFlushToZeroEnabled)
        #expect(core.loadMeter.blocks == 4)
        #expect(core.loadMeter.load >= 0)
    }

    // MARK: Silent-strip skipping

    @Test("silent strips are skipped but the lane delay line keeps running sample-accurately")
    func silentSkipKeepsDelayLinesFed() {
        let store = BusParamStore()
        store.updateLane("dev") { $0.settings.delayMs = 14.58 }   // 700 frames
        store.updateApp(BusAppIdentity("a")) { $0.leveler.enabled = true }
        let core = T.makeCore(store: store, apps: ["a"])
        let total = 20_000
        let out = T.run(core, tapChannels: [2], total: total, block: 256) { start, abl in
            if start == 0 { T.setTap(abl, tap: 0, left: T.impulse(abl.frames, at: 0)) }
            if start == 9984 { T.setTap(abl, tap: 0, left: T.impulse(abl.frames, at: 16)) }   // frame 10_000
        }
        let strip = core.strip(for: BusAppIdentity("a"))!
        #expect(strip.blocksSkipped > 40, "skipped \(strip.blocksSkipped) of \(strip.blocksSkipped + strip.blocksProcessed)")
        let hits = out.left[0].enumerated().filter { abs($0.element) > 1e-6 }.map(\.offset)
        #expect(hits.count >= 2)
        #expect(hits.first == 700)
        #expect(hits.contains(10_700))
        // The leveler is at unity gain with such a quiet signal, so the pulses keep their size.
        #expect(abs(out.left[0][700] - 0.5) < 0.05)
    }

    @Test("a strip that resumes after being skipped renders exactly like one that never stopped")
    func resumeAfterSkip() {
        func render(block: Int) -> [Float] {
            let store = BusParamStore()
            var gains = [Float](repeating: 0, count: 10)
            gains[4] = 9
            store.updateApp(BusAppIdentity("a")) { $0.eq = EQSettings(bandGains: gains, isEnabled: true) }
            let core = T.makeCore(store: store, apps: ["a"])
            return T.run(core, tapChannels: [2], total: 16_000, block: block) { start, abl in
                // Sine burst, a long pause (skipped), another burst.
                for i in 0..<abl.frames {
                    let n = start + i
                    let active = n < 2000 || (n >= 12_000 && n < 14_000)
                    if active { abl.write([T.sine(1, frequency: 500, from: n)[0]], buffer: 2, channel: 0, at: i) }
                }
            }.left[0]
        }
        let a = render(block: 256)
        #expect(T.rms(a[12_500..<14_000]) > 0.1)
        #expect(a[6000..<11_000].allSatisfy { abs($0) < 1e-6 })
        // Block size changes where skipping starts; the audible parts agree.
        #expect(T.maxAbsDifference(Array(a[12_000..<14_000]), Array(render(block: 100)[12_000..<14_000])) < 1e-4)
    }
}

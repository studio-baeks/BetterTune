// FineTuneTests/AUChainTests.swift
// BetterTune: rendering known signals through Apple's effects via the C shim (design 9.3, 6.4).
import AudioToolbox
import Foundation
import Testing
@testable import FineTune

@Suite("AUChain with Apple units", .serialized)
struct AUChainTests {
    private func chain(maxFrames: Int = AUTest.maxFrames) -> AUChain {
        AUChain(sampleRate: AUTest.rate, maxFrames: maxFrames)
    }

    // MARK: Single units

    @Test("AUDelay delays an impulse by exactly the configured time")
    func delayOffset() async throws {
        let host = try await AUTest.host(AUTest.delayID)
        AUTest.setParameter(host, address: 0, 100)      // wet/dry: fully wet
        AUTest.setParameter(host, address: 1, 0.01)     // 10 ms = 480 frames
        AUTest.setParameter(host, address: 2, 0)        // no feedback
        AUTest.setParameter(host, address: 3, 24_000)   // lowpass wide open
        let chain = chain()
        try chain.append(AUTest.slot(host))

        let input = AUTest.impulse(count: 4096, at: 100)
        let output = AUTest.render(chain, left: input, right: input)
        let peak = AUTest.peakIndex(output.left)
        #expect(abs(peak - (100 + 480)) <= 1, "impulse arrived at \(peak), expected 580")
        #expect(output.left[peak] > 0.5)
        // Nothing earlier than the delay: the dry impulse is gone (fully wet).
        #expect(output.left[0..<570].allSatisfy { abs($0) < 1e-3 })
        // Both channels carry it.
        #expect(AUTest.peakIndex(output.right) == peak)
    }

    @Test("a longer delay time moves the echo accordingly")
    func delayTimeScales() async throws {
        let host = try await AUTest.host(AUTest.delayID)
        AUTest.setParameter(host, address: 0, 100)
        AUTest.setParameter(host, address: 1, 0.05)     // 2400 frames
        AUTest.setParameter(host, address: 2, 0)
        AUTest.setParameter(host, address: 3, 24_000)
        let chain = chain()
        try chain.append(AUTest.slot(host))
        let output = AUTest.render(chain, left: AUTest.impulse(count: 8192, at: 0),
                                   right: AUTest.impulse(count: 8192, at: 0))
        #expect(abs(AUTest.peakIndex(output.left) - 2400) <= 1)
    }

    @Test("AULowpass attenuates a high frequency and passes a low one")
    func lowpass() async throws {
        let host = try await AUTest.host(AUTest.lowpassID)
        AUTest.setParameter(host, address: 0, 1_000)    // cutoff 1 kHz
        AUTest.setParameter(host, address: 1, 0)        // no resonance
        let chain = chain()
        try chain.append(AUTest.slot(host))

        let low = AUTest.sine(count: 24_000, frequency: 100)
        let high = AUTest.sine(count: 24_000, frequency: 10_000)
        let lowOut = AUTest.render(chain, left: low, right: low)
        let highOut = AUTest.render(chain, left: high, right: high)
        let lowGain = AUTest.rms(lowOut.left[12_000...]) / AUTest.rms(low[12_000...])
        let highGain = AUTest.rms(highOut.left[12_000...]) / AUTest.rms(high[12_000...])
        #expect(abs(20 * log10(lowGain)) < 1.0, "100 Hz changed by \(20 * log10(lowGain)) dB")
        #expect(20 * log10(highGain) < -30, "10 kHz only attenuated by \(20 * log10(highGain)) dB")
    }

    @Test("AUPeakLimiter's reported latency matches its impulse delay")
    func limiterLatency() async throws {
        let host = try await AUTest.host(AUTest.limiterID)
        let reported = host.latencyFrames
        #expect(reported == 96)
        let chain = chain()
        try chain.append(AUTest.slot(host))
        #expect(chain.latencyFrames == reported)

        let input = AUTest.sine(count: 9_600, frequency: 1_000, amplitude: 0.1)
        let output = AUTest.render(chain, left: input, right: input)
        // Below the threshold the limiter is a pure lookahead delay: find the offset that
        // best aligns the output with the delayed input.
        var best = 0
        var bestError = Float.greatestFiniteMagnitude
        for lag in 0..<256 {
            var error: Float = 0
            for i in 2_000..<4_000 { error += abs(output.left[i] - input[i - lag]) }
            if error < bestError { bestError = error; best = lag }
        }
        #expect(abs(best - reported) <= 1, "measured delay \(best), reported \(reported)")
    }

    @Test("bypass passes the input through unchanged when the plugin has no latency")
    func bypassPassesThrough() async throws {
        let host = try await AUTest.host(AUTest.lowpassID)
        AUTest.setParameter(host, address: 0, 200)
        let chain = chain()
        let slot = try AUTest.slot(host, bypassed: true)
        try chain.append(slot)
        let input = AUTest.sine(count: 8_192, frequency: 5_000)
        let output = AUTest.render(chain, left: input, right: input)
        #expect(output.left == input)
        #expect(output.right == input)
        #expect(slot.health.renderedBlocks == 0, "a bypassed plugin does not render")
    }

    @Test("a bypassed slot with latency delays the dry signal by that latency")
    func bypassKeepsLatency() async throws {
        let host = try await AUTest.host(AUTest.limiterID)
        let chain = chain()
        try chain.append(AUTest.slot(host, bypassed: true))
        #expect(chain.latencyFrames == 96, "design 6.4: bypass keeps latency in the budget")
        let output = AUTest.render(chain, left: AUTest.impulse(count: 2_048, at: 10),
                                   right: AUTest.impulse(count: 2_048, at: 10))
        #expect(AUTest.peakIndex(output.left) == 106)
        #expect(output.left[106] == 1)
        #expect(output.left.enumerated().allSatisfy { $0.offset == 106 || $0.element == 0 })
    }

    @Test("toggling bypass on a latency plugin does not step the signal")
    func bypassToggleIsSeamless() async throws {
        let host = try await AUTest.host(AUTest.limiterID)
        let chain = chain()
        let slot = try AUTest.slot(host)
        try chain.append(slot)
        let signal = AUTest.sine(count: 48_000, frequency: 440, amplitude: 0.1)
        var interleaved = [Float](repeating: 0, count: signal.count * 2)
        for i in 0..<signal.count { interleaved[2 * i] = signal[i]; interleaved[2 * i + 1] = signal[i] }
        var rendered = [Float](repeating: 0, count: signal.count)
        interleaved.withUnsafeMutableBufferPointer { buffer in
            var position = 0
            var toggles = 0
            while position < signal.count {
                if position % 4_800 == 0 && position > 0 { slot.setBypass(toggles % 2 == 0); toggles += 1 }
                let n = min(480, signal.count - position)
                chain.render(interleaved: buffer.baseAddress! + 2 * position, frames: n)
                position += n
            }
        }
        for i in 0..<signal.count { rendered[i] = interleaved[2 * i] }
        // A 440 Hz sine at 0.1 changes by at most ~0.0058 per sample. Allow generous
        // headroom, but a click (a step of the signal amplitude) would be far above it.
        #expect(AUTest.maxStep(rendered[2_000...]) < 0.012, "step \(AUTest.maxStep(rendered[2_000...]))")
        #expect(rendered.allSatisfy { $0.isFinite })
    }

    // MARK: Chains

    @Test("two plugins run in order")
    func order() async throws {
        let delay = try await AUTest.host(AUTest.delayID)
        AUTest.setParameter(delay, address: 0, 100)
        AUTest.setParameter(delay, address: 1, 0.01)
        AUTest.setParameter(delay, address: 2, 0)
        AUTest.setParameter(delay, address: 3, 24_000)
        let limiter = try await AUTest.host(AUTest.limiterID)
        let chain = chain()
        try chain.append(AUTest.slot(delay))
        try chain.append(AUTest.slot(limiter))
        #expect(chain.latencyFrames == 96)

        let input = AUTest.impulse(count: 4_096, at: 0, amplitude: 0.1)
        let output = AUTest.render(chain, left: input, right: input)
        // 480 (delay) + 96 (limiter lookahead).
        #expect(abs(AUTest.peakIndex(output.left) - 576) <= 1)
    }

    @Test("reordering changes the signal path but not the latency total")
    func reorder() async throws {
        let lowpass = try await AUTest.host(AUTest.lowpassID)
        AUTest.setParameter(lowpass, address: 0, 500)
        let limiter = try await AUTest.host(AUTest.limiterID)
        let chain = chain()
        let a = try AUTest.slot(lowpass)
        let b = try AUTest.slot(limiter)
        try chain.append(a)
        try chain.append(b)
        #expect(chain.slots.map(\.id) == [a.id, b.id])
        let before = chain.latencyFrames

        try chain.move(id: b.id, to: 0)
        #expect(chain.slots.map(\.id) == [b.id, a.id])
        #expect(chain.latencyFrames == before)
        try chain.move(id: b.id, to: 99)
        #expect(chain.slots.map(\.id) == [a.id, b.id])
        try chain.move(id: a.id, to: -5)
        #expect(chain.slots.map(\.id) == [a.id, b.id])
        #expect(throws: AUChainError.slotNotFound) { try chain.move(id: UUID(), to: 0) }

        // Still renders after moves.
        let tone = AUTest.sine(count: 4_096, frequency: 8_000, amplitude: 0.1)
        let out = AUTest.render(chain, left: tone, right: tone)
        #expect(out.left.allSatisfy { $0.isFinite })
        #expect(AUTest.rms(out.left[2_000...]) < AUTest.rms(tone[2_000...]) * 0.2)
    }

    @Test("bypassing one of two slots keeps the other working and the latency budget intact")
    func partialBypass() async throws {
        let lowpass = try await AUTest.host(AUTest.lowpassID)
        AUTest.setParameter(lowpass, address: 0, 500)
        let limiter = try await AUTest.host(AUTest.limiterID)
        let chain = chain()
        let a = try AUTest.slot(lowpass)
        let b = try AUTest.slot(limiter)
        try chain.append(a)
        try chain.append(b)
        try chain.setBypass(id: a.id, true)
        #expect(a.isBypassed)
        #expect(chain.latencyFrames == 96)

        let tone = AUTest.sine(count: 9_600, frequency: 8_000, amplitude: 0.1)
        let out = AUTest.render(chain, left: tone, right: tone)
        // Lowpass bypassed: the 8 kHz tone survives, delayed by the limiter.
        #expect(AUTest.rms(out.left[4_000...]) > AUTest.rms(tone[4_000...]) * 0.8)
        #expect(throws: AUChainError.slotNotFound) { try chain.setBypass(id: UUID(), true) }
    }

    @Test("removing a slot drops its latency and the audio thread stops using it")
    func removal() async throws {
        let limiter = try await AUTest.host(AUTest.limiterID)
        let chain = chain()
        let slot = try AUTest.slot(limiter)
        try chain.append(slot)
        #expect(chain.latencyFrames == 96)
        let removed = chain.remove(id: slot.id)
        #expect(removed?.id == slot.id)
        #expect(chain.latencyFrames == 0)
        #expect(chain.count == 0)
        #expect(chain.remove(id: slot.id) == nil)
        #expect(chain.retiredCount == 0, "nothing renders, so the slot is released at once")

        let input = AUTest.sine(count: 1_024, frequency: 300)
        let out = AUTest.render(chain, left: input, right: input)
        #expect(out.left == input)
    }

    @Test("an empty chain and a chain of inert slots leave the buffer untouched")
    func inertFastPath() async throws {
        let chain = chain()
        let input = AUTest.sine(count: 1_000, frequency: 440)
        #expect(AUTest.render(chain, left: input, right: input).left == input)

        let lowpass = try await AUTest.host(AUTest.lowpassID)
        let slot = try AUTest.slot(lowpass, bypassed: true)
        try chain.append(slot)
        #expect(slot.isInert)
        let stereoL = AUTest.sine(count: 1_000, frequency: 440)
        let stereoR = AUTest.sine(count: 1_000, frequency: 660)
        let out = AUTest.render(chain, left: stereoL, right: stereoR)
        #expect(out.left == stereoL)
        #expect(out.right == stereoR)
    }

    @Test("a chain holds at most eight slots")
    func capacity() throws {
        let chain = chain()
        for _ in 0..<AUChain.maxSlots { try chain.append(AUTest.slot(block: AUTest.gainBlock(1))) }
        #expect(throws: AUChainError.chainFull) { try chain.append(AUTest.slot(block: AUTest.gainBlock(1))) }
        #expect(chain.count == 8)
    }

    @Test("the same slot cannot be added twice, and mismatched formats are refused")
    func validation() throws {
        let chain = chain()
        let id = UUID()
        try chain.append(AUTest.slot(block: AUTest.gainBlock(1), id: id))
        #expect(throws: AUChainError.duplicateSlot) { try chain.append(AUTest.slot(block: AUTest.gainBlock(1), id: id)) }
        #expect(throws: AUChainError.formatMismatch) {
            try chain.append(AUTest.slot(block: AUTest.gainBlock(1), rate: 44_100))
        }
        #expect(throws: AUChainError.formatMismatch) {
            try chain.append(AUTest.slot(block: AUTest.gainBlock(1), maxFrames: 128))
        }
        #expect(chain.count == 1)
    }

    @Test("a slot cannot be built from an unallocated host")
    func unallocatedHost() async throws {
        let host = try await AUHost.instantiate(component: AUTest.lowpassID, mode: .inProcess)
        #expect(throws: AUHostError.notAllocated) {
            _ = try AUChainSlot(host: host, state: AUSlotState(component: AUTest.lowpassID))
        }
    }

    // MARK: Block handling

    @Test("output does not depend on the block size, including odd sizes and blocks above maxFrames")
    func blockSizeIndependence() async throws {
        let signalL = AUTest.sine(count: 20_000, frequency: 700, amplitude: 0.2)
        let signalR = AUTest.sine(count: 20_000, frequency: 1_900, amplitude: 0.2)
        var results: [[Float]] = []
        for block in [512, 17, 1, 4_096, 5_000, 20_000] {
            let host = try await AUTest.host(AUTest.lowpassID)
            AUTest.setParameter(host, address: 0, 3_000)
            let chain = chain()
            try chain.append(AUTest.slot(host))
            results.append(AUTest.render(chain, left: signalL, right: signalR, block: block).left)
        }
        for result in results.dropFirst() {
            var worst: Float = 0
            for i in 0..<result.count { worst = max(worst, abs(result[i] - results[0][i])) }
            #expect(worst < 1e-5, "block-size dependence \(worst)")
        }
    }

    @Test("the planar entry point matches the interleaved one")
    func planarMatchesInterleaved() async throws {
        let l = AUTest.sine(count: 3_000, frequency: 1_000)
        let r = AUTest.sine(count: 3_000, frequency: 2_000)
        let hostA = try await AUTest.host(AUTest.lowpassID)
        AUTest.setParameter(hostA, address: 0, 1_500)
        let chainA = chain()
        try chainA.append(AUTest.slot(hostA))
        let interleaved = AUTest.render(chainA, left: l, right: r, block: 600)

        let hostB = try await AUTest.host(AUTest.lowpassID)
        AUTest.setParameter(hostB, address: 0, 1_500)
        let chainB = chain()
        try chainB.append(AUTest.slot(hostB))
        var planarL = l
        var planarR = r
        planarL.withUnsafeMutableBufferPointer { left in
            planarR.withUnsafeMutableBufferPointer { right in
                var position = 0
                while position < 3_000 {
                    chainB.renderPlanar(left: left.baseAddress! + position, right: right.baseAddress! + position, frames: 600)
                    position += 600
                }
            }
        }
        #expect(planarL == interleaved.left)
        #expect(planarR == interleaved.right)
    }

    @Test("a zero-frame render is harmless")
    func zeroFrames() throws {
        let chain = chain()
        try chain.append(AUTest.slot(block: AUTest.gainBlock(0.5)))
        var sample: [Float] = [1, 1]
        sample.withUnsafeMutableBufferPointer { chain.render(interleaved: $0.baseAddress!, frames: 0) }
        #expect(sample == [1, 1])
    }

    // MARK: Insert fade

    @Test("a live-inserted plugin fades in over about 10 ms, a restored one does not")
    func insertFade() throws {
        let chain = chain()
        let live = AUTest.slot(block: AUTest.gainBlock(0), settled: false)
        try chain.append(live)
        let ones = [Float](repeating: 1, count: 2_400)
        let out = AUTest.render(chain, left: ones, right: ones, block: 240)
        #expect(out.left[0] > 0.9, "starts dry")
        #expect(out.left[2_399] == 0, "ends fully wet (gain 0)")
        #expect(abs(out.left[240] - 0.5) < 0.05, "halfway through the 480-frame fade")
        #expect(AUTest.maxStep(out.left[...]) < 0.01, "no step during the fade")

        let settled = chain
        settled.remove(id: live.id)
        try settled.append(AUTest.slot(block: AUTest.gainBlock(0), settled: true))
        let direct = AUTest.render(settled, left: ones, right: ones, block: 240)
        #expect(direct.left[0] == 0)
    }

    // MARK: States

    @Test("captureStates returns the live parameters and rebuilds an equal chain")
    func captureAndRebuild() async throws {
        let host = try await AUTest.host(AUTest.delayID)
        AUTest.setParameter(host, address: 1, 0.2)
        let chain = chain()
        let slot = try AUTest.slot(host)
        try chain.append(slot)
        slot.setBypass(true)

        let captured = chain.captureStates()
        #expect(captured.slots.count == 1)
        #expect(captured.slots[0].isBypassed)
        #expect(captured.slots[0].fullState != nil)
        let decoded = try JSONDecoder().decode(AUChainState.self, from: JSONEncoder().encode(captured))
        #expect(decoded == captured)

        // Rebuild from the persisted state on a fresh instance.
        let clone = try await AUHost.instantiate(component: AUTest.delayID, mode: .inProcess)
        try clone.restoreState(try #require(decoded.slots[0].fullState))
        try clone.allocate(sampleRate: AUTest.rate, maxFrames: AUTest.maxFrames)
        #expect(abs((AUTest.parameter(clone, address: 1) ?? 0) - 0.2) < 1e-4)
        let restored = try AUChainSlot(host: clone, state: decoded.slots[0], startSettled: true)
        #expect(restored.isBypassed)
        #expect(restored.id == slot.id)
    }

    @Test("a placeholder passes audio delayed by the latency it last reported")
    func placeholder() throws {
        let chain = chain()
        var state = AUSlotState(component: AUComponentID(type: "aufx", subType: "gone", manufacturer: "Acme"), name: "Missing")
        state.latencyFrames = 64
        state.fullState = Data([1, 2, 3])
        let placeholder = AUChainSlot(placeholder: state, sampleRate: AUTest.rate, maxFrames: AUTest.maxFrames)
        try chain.append(placeholder)
        #expect(!placeholder.hasPlugin)
        #expect(chain.latencyFrames == 64)
        let out = AUTest.render(chain, left: AUTest.impulse(count: 512, at: 5), right: AUTest.impulse(count: 512, at: 5))
        #expect(AUTest.peakIndex(out.left) == 69)
        #expect(placeholder.captureState().fullState == Data([1, 2, 3]), "state is kept, never dropped")
    }

    @Test("a single settled AU renders bit-exactly what a direct AUAudioUnit render produces")
    func bitExactAgainstDirectRender() async throws {
        let chainHost = try await AUTest.host(AUTest.lowpassID)
        let directHost = try await AUTest.host(AUTest.lowpassID)
        for host in [chainHost, directHost] {
            AUTest.setParameter(host, address: 0, 2_500)
            AUTest.setParameter(host, address: 1, 6)
        }
        let count = 8_192
        let left = AUTest.sine(count: count, frequency: 613, amplitude: 0.4)
        let right = AUTest.sine(count: count, frequency: 1_777, amplitude: 0.3)

        let chain = chain()
        try chain.append(AUTest.slot(chainHost))
        let viaChain = AUTest.render(chain, left: left, right: right, block: 512)

        let render = directHost.audioUnit.renderBlock
        var directL = [Float](repeating: 0, count: count)
        var directR = directL
        let block = 512
        var position = 0
        var sampleTime = 0.0
        while position < count {
            var inL = Array(left[position..<position + block])
            var inR = Array(right[position..<position + block])
            var outL = [Float](repeating: 0, count: block)
            var outR = outL
            inL.withUnsafeMutableBufferPointer { il in
                inR.withUnsafeMutableBufferPointer { ir in
                    outL.withUnsafeMutableBufferPointer { ol in
                        outR.withUnsafeMutableBufferPointer { orr in
                            nonisolated(unsafe) let pl = il.baseAddress!
                            nonisolated(unsafe) let pr = ir.baseAddress!
                            let pull: AURenderPullInputBlock = { _, _, frames, _, data in
                                let list = UnsafeMutableAudioBufferListPointer(data)
                                for (i, source) in [pl, pr].enumerated() where i < list.count {
                                    if let dst = list[i].mData { memcpy(dst, source, Int(frames) * 4) }
                                    else { list[i].mData = UnsafeMutableRawPointer(source) }
                                    list[i].mDataByteSize = frames * 4
                                }
                                return noErr
                            }
                            let storage = UnsafeMutableRawPointer.allocate(
                                byteCount: MemoryLayout<AudioBufferList>.size + MemoryLayout<AudioBuffer>.stride, alignment: 16)
                            defer { storage.deallocate() }
                            let abl = storage.bindMemory(to: AudioBufferList.self, capacity: 1)
                            abl.pointee.mNumberBuffers = 2
                            let list = UnsafeMutableAudioBufferListPointer(abl)
                            list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(block * 4), mData: ol.baseAddress)
                            list[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(block * 4), mData: orr.baseAddress)
                            var flags = AudioUnitRenderActionFlags()
                            var ts = AudioTimeStamp()
                            ts.mSampleTime = sampleTime
                            ts.mFlags = .sampleTimeValid
                            let status = render(&flags, &ts, AUAudioFrameCount(block), 0, abl, pull)
                            #expect(status == noErr)
                        }
                    }
                }
            }
            directL.replaceSubrange(position..<position + block, with: outL)
            directR.replaceSubrange(position..<position + block, with: outR)
            position += block
            sampleTime += Double(block)
        }
        #expect(viaChain.left == directL, "chain output differs from a direct render")
        #expect(viaChain.right == directR)
        #expect(viaChain.left.contains { abs($0) > 0.01 }, "the comparison is not of silence")
    }

    @Test("refreshLatencies follows a plugin whose latency changes")
    func refreshLatency() async throws {
        let host = try await AUTest.host(AUTest.limiterID)
        let chain = chain()
        let slot = try AUTest.slot(host)
        try chain.append(slot)
        #expect(chain.latencyFrames == 96)
        AUTest.setParameter(host, address: 0, 0.004) // attack time 4 ms
        chain.refreshLatencies()
        #expect(chain.latencyFrames == host.latencyFrames)
        #expect(slot.state.latencyFrames == host.latencyFrames)
    }
}

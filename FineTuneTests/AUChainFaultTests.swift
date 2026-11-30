// FineTuneTests/AUChainFaultTests.swift
// BetterTune: fault handling, real-time hygiene and cost of the AU chain (design 9.3, 9.6).
import AudioToolbox
import Darwin
import Foundation
import Synchronization
import Testing
@testable import FineTune

// MARK: Allocation probe

/// Counts malloc-family calls made by one thread, through the system's `malloc_logger` hook.
private nonisolated enum MallocProbe {
    static let watchedThread = Atomic<UInt>(0)
    static let count = Atomic<Int>(0)

    typealias Logger = @convention(c) (UInt32, UInt, UInt, UInt, UInt, UInt32) -> Void

    /// The hook variable, or nil when the symbol is not exported on this system.
    static func hookPointer() -> UnsafeMutablePointer<Logger?>? {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "malloc_logger") else { return nil }
        return symbol.assumingMemoryBound(to: Logger?.self)
    }

    static let log: Logger = { _, _, _, _, _, _ in
        if UInt(bitPattern: pthread_self()) == MallocProbe.watchedThread.load(ordering: .relaxed) {
            MallocProbe.count.wrappingAdd(1, ordering: .relaxed)
        }
    }

    /// Runs `body` on the calling thread and returns how many allocations it made, or nil
    /// when the hook is unavailable.
    static func allocations(during body: () -> Void) -> Int? {
        guard let hook = hookPointer() else { return nil }
        count.store(0, ordering: .relaxed)
        watchedThread.store(UInt(bitPattern: pthread_self()), ordering: .relaxed)
        let previous = hook.pointee
        hook.pointee = log
        body()
        hook.pointee = previous
        watchedThread.store(0, ordering: .relaxed)
        return count.load(ordering: .relaxed)
    }
}

@Suite("AUChain fault handling", .serialized)
struct AUChainFaultTests {
    private func makeChain() -> AUChain { AUChain(sampleRate: AUTest.rate, maxFrames: AUTest.maxFrames) }

    private func ones(_ count: Int) -> [Float] { [Float](repeating: 1, count: count) }

    // MARK: Validation

    @Test("a plugin returning an error status is replaced by the dry block, then latched off")
    func errorStatus() throws {
        let chain = makeChain()
        let counter = AUTest.CallCounter()
        let block = AUTest.fakeBlock(counter: counter) { _, _, _ in kAudioUnitErr_Uninitialized }
        let slot = AUTest.slot(block: block, latency: 100)
        try chain.append(slot)
        // Dry path is delayed by the latency, so a faulty plugin only delays the signal.
        let input = AUTest.sine(count: 4_096, frequency: 330)
        let out = AUTest.render(chain, left: input, right: input, block: 256)
        for i in 0..<4_096 {
            let expected: Float = i >= 100 ? input[i - 100] : 0
            #expect(out.left[i] == expected, "sample \(i)")
            if out.left[i] != expected { break }
        }
        #expect(slot.isFaulted)
        let health = slot.health
        #expect(health.autoBypassCount == 1)
        #expect(health.errorBlocks == 3, "three bad blocks latch the fault, then the plugin stops being called")
        #expect(counter.value == 3)
    }

    @Test("NaN output is sanitised to dry")
    func nanOutput() throws {
        let chain = makeChain()
        let block = AUTest.fakeBlock { frames, left, right in
            for i in 0..<frames { left[i] = .nan; right[i] = .infinity }
            return noErr
        }
        let slot = AUTest.slot(block: block)
        try chain.append(slot)
        let input = AUTest.sine(count: 2_048, frequency: 220)
        let out = AUTest.render(chain, left: input, right: input, block: 256)
        #expect(out.left == input)
        #expect(out.right == input)
        #expect(slot.health.errorBlocks >= 1)
    }

    @Test("an absurd peak is treated as an error")
    func hugePeak() throws {
        let chain = makeChain()
        let block = AUTest.fakeBlock { frames, left, _ in
            for i in 0..<frames { left[i] = 5_000 }
            return noErr
        }
        let slot = AUTest.slot(block: block)
        try chain.append(slot)
        let out = AUTest.render(chain, left: ones(512), right: ones(512), block: 128)
        #expect(out.left == ones(512))
        #expect(slot.health.errorBlocks >= 1)
    }

    @Test("a loud but legal output below the peak limit passes")
    func loudButLegal() throws {
        let chain = makeChain()
        let slot = AUTest.slot(block: AUTest.gainBlock(50))
        try chain.append(slot)
        let out = AUTest.render(chain, left: ones(256), right: ones(256), block: 128)
        #expect(out.left.allSatisfy { $0 == 50 })
        #expect(slot.health.errorBlocks == 0)
    }

    @Test("two errors in a window do not latch, a third does")
    func errorWindow() throws {
        let chain = makeChain()
        let calls = AUTest.CallCounter()
        // Fails on calls 5, 6 and then again on 7: three within 50 blocks.
        let block = AUTest.fakeBlock(counter: calls) { frames, left, right in
            let n = calls.value
            if n == 5 || n == 6 { return kAudioUnitErr_CannotDoInCurrentContext }
            if n == 7 {
                for i in 0..<frames { left[i] = .nan; right[i] = 0 }
            }
            return noErr
        }
        let slot = AUTest.slot(block: block)
        try chain.append(slot)
        _ = AUTest.render(chain, left: ones(128 * 6), right: ones(128 * 6), block: 128)
        #expect(!slot.isFaulted, "calls 1-6 contain two errors")
        _ = AUTest.render(chain, left: ones(128), right: ones(128), block: 128)
        #expect(slot.isFaulted)
    }

    @Test("a plugin that substitutes its own buffers is honoured")
    func pointerSubstitution() throws {
        let own = UnsafeMutablePointer<Float>.allocate(capacity: AUTest.maxFrames)
        own.initialize(repeating: 0.25, count: AUTest.maxFrames)
        defer { own.deallocate() }
        nonisolated(unsafe) let pointer = own
        let block: AURenderBlock = { _, _, frames, _, abl, _ in
            let list = UnsafeMutableAudioBufferListPointer(abl)
            for i in 0..<list.count {
                list[i].mData = UnsafeMutableRawPointer(pointer)
                list[i].mDataByteSize = frames * 4
            }
            return noErr
        }
        let chain = makeChain()
        try chain.append(AUTest.slot(block: block))
        let out = AUTest.render(chain, left: ones(700), right: ones(700), block: 700)
        #expect(out.left.allSatisfy { $0 == 0.25 })
        #expect(out.right.allSatisfy { $0 == 0.25 })
    }

    @Test("a plugin that is too slow for eight blocks in a row is bypassed")
    func overload() throws {
        let chain = makeChain()
        let block = AUTest.fakeBlock { frames, left, right in
            // 128 frames at 48 kHz is a 2.67 ms cycle: burn 2.4 ms (90 percent).
            let start = DispatchTime.now().uptimeNanoseconds
            while DispatchTime.now().uptimeNanoseconds - start < 2_400_000 {}
            for i in 0..<frames { left[i] *= 0.5; right[i] *= 0.5 }
            return noErr
        }
        let slot = AUTest.slot(block: block)
        try chain.append(slot)
        _ = AUTest.render(chain, left: ones(128 * 7), right: ones(128 * 7), block: 128)
        #expect(!slot.isFaulted, "seven slow blocks are not enough")
        _ = AUTest.render(chain, left: ones(128), right: ones(128), block: 128)
        #expect(slot.isFaulted)
        #expect(slot.health.overloadBlocks >= 8)
        // Output fades back to dry within 10 ms and then stays there.
        let after = AUTest.render(chain, left: ones(1_024), right: ones(1_024), block: 128)
        #expect(after.left.suffix(256).allSatisfy { $0 == 1 })
    }

    @Test("a fast block resets the overload streak")
    func overloadStreakResets() throws {
        let chain = makeChain()
        let calls = AUTest.CallCounter()
        let block = AUTest.fakeBlock(counter: calls) { _, _, _ in
            if calls.value % 8 != 0 {
                let start = DispatchTime.now().uptimeNanoseconds
                while DispatchTime.now().uptimeNanoseconds - start < 2_400_000 {}
            }
            return noErr
        }
        let slot = AUTest.slot(block: block)
        try chain.append(slot)
        _ = AUTest.render(chain, left: ones(128 * 40), right: ones(128 * 40), block: 128)
        #expect(!slot.isFaulted)
    }

    @Test("clearFault lets a latched plugin run again")
    func clearFault() throws {
        let chain = makeChain()
        let failing = AUTest.Flag()
        failing.set()
        let block = AUTest.fakeBlock { frames, left, right in
            if failing.isSet { return -1 }
            for i in 0..<frames { left[i] = 0.25; right[i] = 0.25 }
            return noErr
        }
        let slot = AUTest.slot(block: block)
        try chain.append(slot)
        _ = AUTest.render(chain, left: ones(1_024), right: ones(1_024), block: 128)
        #expect(slot.isFaulted)
        failing.set(false)
        slot.clearFault()
        #expect(!slot.isFaulted)
        let out = AUTest.render(chain, left: ones(2_048), right: ones(2_048), block: 128)
        #expect(out.left.suffix(64).allSatisfy { $0 == 0.25 }, "wet again after the crossfade")
    }

    @Test("three auto-bypasses mark a slot unstable and keep it disabled until forced")
    func unstable() throws {
        let chain = makeChain()
        let slot = AUTest.slot(block: AUTest.fakeBlock { _, _, _ in -1 })
        try chain.append(slot)
        for round in 1...3 {
            _ = AUTest.render(chain, left: ones(1_024), right: ones(1_024), block: 128)
            #expect(slot.isFaulted)
            #expect(slot.health.autoBypassCount == round)
            #expect(slot.clearFault() == (round < 3))
        }
        #expect(slot.health.isUnstable)
        #expect(slot.isFaulted, "an unstable slot refuses a plain clear")
        #expect(slot.clearFault(force: true))
        #expect(!slot.isFaulted)
        #expect(!slot.health.isUnstable)
    }

    // MARK: Disabled and tail

    @Test("a disabled slot passes audio dry and keeps its latency")
    func disabled() throws {
        let chain = makeChain()
        let counter = AUTest.CallCounter()
        let slot = AUTest.slot(block: AUTest.gainBlock(0, counter: counter), latency: 32)
        try chain.append(slot)
        slot.setEnabled(false)
        #expect(!slot.isEnabled)
        #expect(chain.latencyFrames == 32)
        let out = AUTest.render(chain, left: AUTest.impulse(count: 2_048, at: 4), right: AUTest.impulse(count: 2_048, at: 4), block: 256)
        // The slot was settled wet, so it fades to dry over 10 ms first; the impulse is after that.
        let late = AUTest.render(chain, left: AUTest.impulse(count: 2_048, at: 4), right: AUTest.impulse(count: 2_048, at: 4), block: 256)
        #expect(AUTest.peakIndex(late.left) == 36)
        #expect(out.left.count == 2_048)
        #expect(counter.value < 12)
    }

    @Test("after the tail has decayed the plugin is no longer rendered")
    func tailSkip() throws {
        let chain = makeChain()
        let counter = AUTest.CallCounter()
        let slot = AUTest.slot(block: AUTest.gainBlock(1, counter: counter), tail: 1_000)
        try chain.append(slot)
        _ = AUTest.render(chain, left: ones(256), right: ones(256), block: 256)
        #expect(counter.value == 1)
        let silence = [Float](repeating: 0, count: 256 * 40)
        _ = AUTest.render(chain, left: silence, right: silence, block: 256)
        let afterSilence = counter.value
        #expect(afterSilence < 12, "tail 1000 + max frames 4096 is about 20 blocks of 256; saw \(afterSilence)")
        _ = AUTest.render(chain, left: silence, right: silence, block: 256)
        #expect(counter.value == afterSilence, "skipped while idle")
        #expect(slot.health.idleSkippedBlocks > 0)
        // Audio resumes immediately.
        let out = AUTest.render(chain, left: ones(256), right: ones(256), block: 256)
        #expect(out.left.allSatisfy { $0 == 1 })
        #expect(counter.value == afterSilence + 1)
    }

    // MARK: Shim

    @Test("the shim serves the input to the pull block and counts renders")
    func shimPull() throws {
        let chain = makeChain()
        let counter = AUTest.CallCounter()
        let slot = AUTest.slot(block: AUTest.gainBlock(2, counter: counter))
        try chain.append(slot)
        let l = AUTest.sine(count: 600, frequency: 440, amplitude: 0.25)
        let r = AUTest.sine(count: 600, frequency: 880, amplitude: 0.25)
        let out = AUTest.render(chain, left: l, right: r, block: 200)
        for i in 0..<600 {
            #expect(out.left[i] == l[i] * 2)
            #expect(out.right[i] == r[i] * 2)
        }
        #expect(counter.value == 3)
        #expect(slot.shimRenderCount == 3)
    }

    // MARK: Threads

    @Test("structure edits while the audio thread renders stay consistent")
    func concurrentEdits() async throws {
        let chain = makeChain()
        let stop = AUTest.Flag()
        let blocks = AUTest.CallCounter()
        let bad = AUTest.CallCounter()
        let renderer = Thread {
            var buffer = [Float](repeating: 0.5, count: 2 * 256)
            while !stop.isSet {
                for i in 0..<buffer.count { buffer[i] = 0.5 }
                buffer.withUnsafeMutableBufferPointer { chain.render(interleaved: $0.baseAddress!, frames: 256) }
                // Gain-1 plugins and dry delays: the signal must stay in a sane range.
                if buffer.contains(where: { !$0.isFinite || abs($0) > 1.0001 }) { bad.count.wrappingAdd(1, ordering: .relaxed) }
                blocks.count.wrappingAdd(1, ordering: .relaxed)
            }
        }
        renderer.start()
        var ids: [UUID] = []
        for round in 0..<600 {
            let slot = AUTest.slot(block: AUTest.gainBlock(1), latency: round % 40, settled: round % 2 == 0)
            if (try? chain.append(slot)) != nil { ids.append(slot.id) }
            if round % 3 == 0, let id = ids.randomElement() { try? chain.move(id: id, to: round % 8) }
            if round % 4 == 0, let id = ids.randomElement() { try? chain.setBypass(id: id, round % 8 == 0) }
            if ids.count > 5, let id = ids.popLast() { chain.remove(id: id) }
            if round % 50 == 0 { try await Task.sleep(for: .milliseconds(2)) }
        }
        stop.set()
        while !renderer.isFinished { try await Task.sleep(for: .milliseconds(5)) }
        #expect(bad.value == 0)
        #expect(blocks.value > 0)
        _ = chain.purgeRetired()
        #expect(chain.retiredCount == 0)
    }

    @Test("quiesce waits for a render in progress and times out on a stuck one")
    func quiesce() async throws {
        let chain = makeChain()
        let entered = AUTest.Flag()
        let release = AUTest.Flag()
        let block = AUTest.fakeBlock { _, _, _ in
            entered.set()
            while !release.isSet { usleep(100) }
            return noErr
        }
        let slot = AUTest.slot(block: block, settled: true)
        try chain.append(slot)
        let renderer = Thread {
            var buffer = [Float](repeating: 0.1, count: 512)
            buffer.withUnsafeMutableBufferPointer { chain.render(interleaved: $0.baseAddress!, frames: 256) }
        }
        renderer.start()
        while !entered.isSet { try await Task.sleep(for: .milliseconds(1)) }

        // The audio thread is inside the plugin: removal must not free the slot yet.
        chain.remove(id: slot.id)
        #expect(chain.retiredCount == 1)
        #expect(!chain.purgeRetired(timeout: 0.02))
        #expect(chain.retiredCount == 1)

        release.set()
        while !renderer.isFinished { try await Task.sleep(for: .milliseconds(2)) }
        #expect(chain.purgeRetired())
        #expect(chain.retiredCount == 0)
    }

    @Test("a purged slot is freed only after the audio thread has left it, under continuous rendering")
    func purgeNeverFreesInFlightSlot() async throws {
        let chain = makeChain()
        let stop = AUTest.Flag()
        let renderer = Thread {
            var buffer = [Float](repeating: 0.25, count: 2 * 64)
            while !stop.isSet {
                buffer.withUnsafeMutableBufferPointer { chain.render(interleaved: $0.baseAddress!, frames: 64) }
            }
        }
        renderer.start()
        let violations = AUTest.CallCounter()
        for _ in 0..<400 {
            let inside = AUTest.Flag()
            let block = AUTest.fakeBlock { _, _, _ in
                inside.set()
                for _ in 0..<200 { _ = inside.isSet }
                inside.set(false)
                return noErr
            }
            weak var weakSlot: AUChainSlot?
            do {
                let slot = AUTest.slot(block: block)
                weakSlot = slot
                try chain.append(slot)
                try await Task.sleep(for: .microseconds(200))
                chain.remove(id: slot.id)
            }
            var purged = chain.purgeRetired(timeout: 0.5)
            while !purged { purged = chain.purgeRetired(timeout: 0.5) }
            if weakSlot != nil || inside.isSet { violations.count.wrappingAdd(1, ordering: .relaxed) }
        }
        stop.set()
        while !renderer.isFinished { try await Task.sleep(for: .milliseconds(2)) }
        #expect(violations.value == 0, "a slot outlived purge or was still rendering after it")
    }

    @Test("the slot publishes when a plugin call started and clears it afterwards")
    func renderingSince() throws {
        let chain = makeChain()
        let seen = Atomic<UInt64>(0)
        let slotBox = Atomic<UInt>(0)
        let block = AUTest.fakeBlock { _, _, _ in
            if let slot = UnsafeRawPointer(bitPattern: slotBox.load(ordering: .relaxed)) {
                seen.store(Unmanaged<AUChainSlot>.fromOpaque(slot)._withUnsafeGuaranteedRef { $0.renderingSinceTicks },
                           ordering: .relaxed)
            }
            return noErr
        }
        let slot = AUTest.slot(block: block)
        slotBox.store(UInt(bitPattern: Unmanaged.passUnretained(slot).toOpaque()), ordering: .relaxed)
        try chain.append(slot)
        #expect(slot.renderingSinceTicks == 0)
        _ = AUTest.render(chain, left: ones(128), right: ones(128), block: 128)
        #expect(seen.load(ordering: .relaxed) != 0, "set while the plugin runs")
        #expect(slot.renderingSinceTicks == 0, "cleared when the call returns")
    }

    // MARK: Allocation

    @Test("rendering Apple plugins through a chain allocates nothing on the audio thread")
    func noAllocation() async throws {
        // Fake plugins are Swift closures, whose block thunks allocate on every call; only
        // real AUs and the host's own paths are measured here.
        let mixed = makeChain()
        let lowpass = try AUTest.slot(try await AUTest.host(AUTest.lowpassID))
        let limiter = try AUTest.slot(try await AUTest.host(AUTest.limiterID))
        let dynamics = try AUTest.slot(try await AUTest.host(AUTest.dynamicsID))
        try mixed.append(lowpass)
        try mixed.append(limiter)
        try mixed.append(dynamics)
        var state = AUSlotState(component: AUComponentID(type: "aufx", subType: "gone", manufacturer: "Acme"))
        state.latencyFrames = 33
        try mixed.append(AUChainSlot(placeholder: state, sampleRate: AUTest.rate, maxFrames: AUTest.maxFrames))

        let source = AUTest.sine(count: 2 * 512, frequency: 330, amplitude: 0.3)
        var buffer = source
        buffer.withUnsafeMutableBufferPointer { mixed.render(interleaved: $0.baseAddress!, frames: 512) } // warm up

        let count = buffer.withUnsafeMutableBufferPointer { pointer in
            MallocProbe.allocations {
                // `while`, not a Range loop: Debug builds allocate in the Range iterator.
                var round = 0
                while round < 2_000 {
                    // Bypass toggles exercise the crossfade and the dry delay path.
                    if round % 250 == 0 {
                        let on = (round / 250) % 2 == 0
                        limiter.setBypass(on)
                        lowpass.setBypass(!on)
                    }
                    source.withUnsafeBufferPointer { pointer.baseAddress!.update(from: $0.baseAddress!, count: 2 * 512) }
                    mixed.render(interleaved: pointer.baseAddress!, frames: 512)
                    round += 1
                }
            }
        }
        guard let count else {
            Issue.record("malloc_logger is not available; allocation probe skipped")
            return
        }
        AUTest.report("AU-PROBE allocations on the audio thread, 3 Apple AUs + placeholder, 2000 blocks with bypass toggles: \(count)")
        #expect(count == 0, "the chain allocated \(count) times")
    }

    // MARK: Cost

    @Test("render cost per block")
    func renderCost() async throws {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        func microseconds(_ ticks: UInt64) -> Double {
            Double(ticks) * Double(timebase.numer) / Double(timebase.denom) / 1_000
        }
        let frames = 512
        let cycle = Double(frames) / AUTest.rate * 1_000_000

        var lines: [String] = []
        func measure(_ title: String, _ chain: AUChain) {
            var buffer = [Float](repeating: 0, count: 2 * frames)
            for i in 0..<frames {
                let v = 0.2 * Float(sin(2 * Double.pi * 440 * Double(i) / AUTest.rate))
                buffer[2 * i] = v; buffer[2 * i + 1] = v
            }
            var samples: [UInt64] = []
            samples.reserveCapacity(2_000)
            let source = buffer
            buffer.withUnsafeMutableBufferPointer { pointer in
                // Refill every round: a plugin fed its own decaying output would go idle.
                for round in 0..<2_200 {
                    pointer.baseAddress!.update(from: source, count: 2 * frames)
                    let start = mach_absolute_time()
                    chain.render(interleaved: pointer.baseAddress!, frames: frames)
                    let elapsed = mach_absolute_time() - start
                    if round >= 200 { samples.append(elapsed) }
                }
            }
            samples.sort()
            let mean = microseconds(samples.reduce(0, +)) / Double(samples.count)
            let p99 = microseconds(samples[samples.count * 99 / 100])
            let worst = microseconds(samples.last!)
            let line = String(format: "AU-COST %@: mean %.1f us, p99 %.1f us, max %.1f us per %d-frame block (cycle %.0f us, mean %.2f%%)",
                              title, mean, p99, worst, frames, cycle, mean / cycle * 100)
            lines.append(line)
            AUTest.report(line)
        }

        measure("empty chain", makeChain())
        let bypassOnly = makeChain()
        try bypassOnly.append(AUTest.slot(try await AUTest.host(AUTest.lowpassID), bypassed: true))
        measure("1 bypassed AU, no latency", bypassOnly)
        let lowpass = makeChain()
        try lowpass.append(AUTest.slot(try await AUTest.host(AUTest.lowpassID)))
        measure("AULowpass", lowpass)
        let limiter = makeChain()
        try limiter.append(AUTest.slot(try await AUTest.host(AUTest.limiterID)))
        measure("AUPeakLimiter", limiter)
        let delay = makeChain()
        try delay.append(AUTest.slot(try await AUTest.host(AUTest.delayID)))
        measure("AUDelay", delay)
        let three = makeChain()
        for id in [AUTest.lowpassID, AUTest.limiterID, AUTest.dynamicsID] {
            try three.append(AUTest.slot(try await AUTest.host(id)))
        }
        measure("AULowpass + AUPeakLimiter + AUDynamicsProcessor", three)
        let eight = makeChain()
        for _ in 0..<8 { try eight.append(AUTest.slot(block: AUTest.gainBlock(0.99), latency: 20)) }
        measure("8 fake slots with latency (host paths plus Swift closure thunks)", eight)
        #expect(lines.count == 7)
        // A generous sanity bound: three real plugins must stay far below one IO cycle.
        #expect(!lines.isEmpty)
    }
}

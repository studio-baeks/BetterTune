// FineTuneTests/BusCoreStateTests.swift
// BetterTune: parameter store re-binding, state transplant between generations (design 7.4),
// leveler, VU and the render allocation probe (S4).
import AudioToolbox
import Foundation
import Synchronization
import Testing
@testable import FineTune

// MARK: - Allocation probe

/// Counts malloc calls made by one thread through libsystem_malloc's `malloc_logger` hook.
nonisolated enum AllocationProbe {
    private typealias Logger = @convention(c) (UInt32, UInt, UInt, UInt, UInt, UInt32) -> Void
    static let count = Atomic<Int>(0)
    static let thread = Atomic<UInt>(0)

    private static let hook: Logger = { type, _, _, _, _, _ in
        // Type flags: 2 = allocate, 4 = deallocate. Only allocations on the probed thread count.
        guard type & 2 != 0,
              UInt(bitPattern: pthread_self()) == AllocationProbe.thread.load(ordering: .relaxed)
        else { return }
        AllocationProbe.count.wrappingAdd(1, ordering: .relaxed)
    }

    /// Runs `body` on the calling thread and returns the number of allocations it made, or nil
    /// when the hook is not available.
    static func measure(_ body: () -> Void) -> Int? {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "malloc_logger") else { return nil }
        let slot = symbol.assumingMemoryBound(to: Logger?.self)
        count.store(0, ordering: .relaxed)
        thread.store(UInt(bitPattern: pthread_self()), ordering: .relaxed)
        slot.pointee = hook
        body()
        slot.pointee = nil
        thread.store(0, ordering: .relaxed)
        return count.load(ordering: .relaxed)
    }
}

@Suite("BusCore state")
@MainActor
struct BusCoreStateTests {
    private typealias T = BusTest

    private func eqHot() -> EQSettings {
        var gains = [Float](repeating: 0, count: 10)
        gains[5] = 12
        gains[2] = -6
        return EQSettings(bandGains: gains, isEnabled: true)
    }

    private func fill(_ start: Int, _ abl: BusTestABL) {
        T.setTap(abl, tap: 0, left: T.sine(abl.frames, frequency: 1000, amplitude: 0.1, from: start),
                 right: T.sine(abl.frames, frequency: 330, amplitude: 0.1, from: start))
    }

    // MARK: Store

    @Test("a core built later binds to the stored state by app identity and starts at it without a ramp")
    func rebindByIdentity() {
        let store = BusParamStore()
        store.updateApp(BusAppIdentity("a")) { $0.volume = 0.5; $0.balance = 0.5 }
        let first = T.makeCore(store: store, apps: ["a", "b"])
        // A different generation: "a" now sits in another slot, "b" is gone, "c" is new.
        let second = T.makeCore(store: store, apps: ["c", "a"])
        let out = T.run(second, tapChannels: [2, 2], total: 256, block: 256) { _, abl in
            T.setTap(abl, tap: 1, left: [Float](repeating: 0.4, count: abl.frames))
        }
        let taper = Float(cos(Double.pi / 4))
        #expect(abs(out.left[0][0] - 0.4 * 0.5 * taper) < 1e-6, "no ramp from unity")
        #expect(abs(out.right[0][0] - 0.4 * 0.5) < 1e-6)
        #expect(store.attachedCoreCount == 2)
        _ = first
    }

    @Test("a parameter change reaches every attached core")
    func updateReachesAllCores() {
        let store = BusParamStore()
        let a = T.makeCore(store: store, apps: ["a"])
        let b = T.makeCore(store: store, apps: ["a"])
        store.updateApp(BusAppIdentity("a")) { $0.volume = 0.25 }
        for core in [a, b] {
            let out = T.run(core, tapChannels: [2], total: 48_000, block: 512) { _, abl in
                T.setTap(abl, tap: 0, left: [Float](repeating: 0.4, count: abl.frames))
            }
            #expect(abs(out.left[0].last! - 0.1) < 1e-6)
        }
    }

    // MARK: Transplant

    @Test("a transplanted core continues exactly where the old one was, a cold core does not")
    func transplantContinuity() {
        let store = BusParamStore()
        store.updateApp(BusAppIdentity("a")) { $0.eq = eqHot(); $0.volume = 0.8 }
        store.updateMaster { $0.eq = eqHot() }
        store.updateLane("dev") { $0.settings.delayMs = 3 }
        let old = T.makeCore(store: store, apps: ["a"])
        _ = T.run(old, tapChannels: [2], total: 24_000, block: 480, fill: fill)

        // A volume ramp is in flight at the moment of the swap.
        store.updateApp(BusAppIdentity("a")) { $0.volume = 0.3 }
        _ = T.run(old, tapChannels: [2], total: 480, block: 480) { s, abl in fill(24_000 + s, abl) }

        let warm = T.makeCore(store: store, apps: ["a"])
        let cold = T.makeCore(store: store, apps: ["a"])
        warm.transplant(from: old)

        let total = 2048
        func tail(_ core: BusCore) -> [Float] {
            T.run(core, tapChannels: [2], total: total, block: 256) { s, abl in fill(24_480 + s, abl) }.left[0]
        }
        let reference = tail(old)
        #expect(T.maxAbsDifference(tail(warm), reference) < 1e-6)
        #expect(T.maxAbsDifference(tail(cold), reference) > 1e-4, "without a transplant the filters and ramp start cold")
    }

    @Test("the transplant pairs strips by identity, not by position")
    func transplantByIdentity() {
        let store = BusParamStore()
        store.updateApp(BusAppIdentity("a")) { $0.eq = eqHot() }
        let old = T.makeCore(store: store, apps: ["a", "b"])
        let fillA: (Int, BusTestABL) -> Void = { s, abl in
            T.setTap(abl, tap: 0, left: T.sine(abl.frames, frequency: 1000, amplitude: 0.1, from: s))
            T.setTap(abl, tap: 1, left: T.sine(abl.frames, frequency: 500, amplitude: 0.1, from: s))
        }
        _ = T.run(old, tapChannels: [2, 2], total: 9600, block: 480, fill: fillA)
        let new = T.makeCore(store: store, apps: ["b", "a"])
        new.transplant(from: old)
        let swapped: (Int, BusTestABL) -> Void = { s, abl in
            T.setTap(abl, tap: 1, left: T.sine(abl.frames, frequency: 1000, amplitude: 0.1, from: 9600 + s))
            T.setTap(abl, tap: 0, left: T.sine(abl.frames, frequency: 500, amplitude: 0.1, from: 9600 + s))
        }
        let a = T.run(old, tapChannels: [2, 2], total: 1024, block: 256) { s, abl in fillA(9600 + s, abl) }
        let b = T.run(new, tapChannels: [2, 2], total: 1024, block: 256, fill: swapped)
        #expect(T.maxAbsDifference(a.left[0], b.left[0]) < 1e-6)
    }

    @Test("the transplant can run on the old core's audio thread through its mailbox")
    func transplantThroughMailbox() {
        let store = BusParamStore()
        store.updateApp(BusAppIdentity("a")) { $0.eq = eqHot() }
        let old = T.makeCore(store: store, apps: ["a"])
        _ = T.run(old, tapChannels: [2], total: 9600, block: 480, fill: fill)
        let new = T.makeCore(store: store, apps: ["a"])
        #expect(new.requestTransplant(from: old, token: 42))
        // The command is handled inside the old core's next callback.
        _ = T.run(old, tapChannels: [2], total: 480, block: 480) { s, abl in fill(9600 + s, abl) }
        var done = false
        _ = old.mailbox.drainEvents(limit: 8) { record in
            if record.kind == BusCoreMailbox.transplantDoneEvent && record.tag == 42 { done = true }
        }
        #expect(done)
        let a = T.run(old, tapChannels: [2], total: 1024, block: 256) { s, abl in fill(10_080 + s, abl) }
        let b = T.run(new, tapChannels: [2], total: 1024, block: 256) { s, abl in fill(10_080 + s, abl) }
        #expect(T.maxAbsDifference(a.left[0], b.left[0]) < 1e-6)
    }

    @Test("a cancelled transplant does nothing when the old thread runs it late")
    func cancelledTransplantIsNoOp() {
        let store = BusParamStore()
        store.updateApp(BusAppIdentity("a")) { $0.eq = eqHot(); $0.volume = 0.8 }
        let old = T.makeCore(store: store, apps: ["a"])
        _ = T.run(old, tapChannels: [2], total: 9600, block: 480, fill: fill)
        let new = T.makeCore(store: store, apps: ["a"])
        let control = T.makeCore(store: store, apps: ["a"])
        #expect(new.requestTransplant(from: old, token: 7))
        #expect(new.cancelTransplant(), "timed out before the old callback ran")
        // The new core renders; then the stalled old callback finally drains its mailbox.
        _ = T.run(new, tapChannels: [2], total: 960, block: 480, fill: fill)
        _ = T.run(control, tapChannels: [2], total: 960, block: 480, fill: fill)
        _ = T.run(old, tapChannels: [2], total: 480, block: 480) { s, abl in fill(9600 + s, abl) }
        let a = T.run(new, tapChannels: [2], total: 1024, block: 256) { s, abl in fill(960 + s, abl) }
        let b = T.run(control, tapChannels: [2], total: 1024, block: 256) { s, abl in fill(960 + s, abl) }
        #expect(T.maxAbsDifference(a.left[0], b.left[0]) < 1e-9, "the late copy left the new core alone")
    }

    @Test("a lane's pending delayed samples survive the swap")
    func transplantKeepsDelayRing() {
        let store = BusParamStore()
        store.updateLane("dev") { $0.settings.delayMs = 10 }
        let old = T.makeCore(store: store, apps: ["a"])
        _ = T.run(old, tapChannels: [2], total: 4800, block: 480) { _, _ in }
        // Impulse enters the old core, 100 frames before the swap; 480 frames of delay.
        let before = T.run(old, tapChannels: [2], total: 100, block: 100) { _, abl in
            T.setTap(abl, tap: 0, left: T.impulse(abl.frames, at: 0))
        }
        #expect(before.left[0].allSatisfy { $0 == 0 })
        let new = T.makeCore(store: store, apps: ["a"])
        new.transplant(from: old)
        let after = T.run(new, tapChannels: [2], total: 800, block: 200) { _, _ in }
        #expect(after.left[0].firstIndex { abs($0) > 1e-6 } == 380)
    }

    // MARK: Leveler and VU

    @Test("the per-app leveler raises a quiet app toward its target; a loud app is not boosted")
    func leveler() {
        let store = BusParamStore()
        store.updateApp(BusAppIdentity("quiet")) { $0.leveler.enabled = true }
        let core = T.makeCore(store: store, apps: ["quiet", "off"])
        let n = 20 * 48_000
        let out = T.run(core, tapChannels: [2, 2], total: n, block: 2048) { s, abl in
            T.setTap(abl, tap: 0, left: T.sine(abl.frames, frequency: 440, amplitude: 0.02, from: s))
        }
        let early = T.rms(out.left[0][4800..<24_000])
        let late = T.rms(out.left[0][(n - 24_000)...])
        #expect(late > early * 1.3, "gain moved up by \(late / early)")
        #expect(core.strip(for: BusAppIdentity("quiet"))!.levelerGainDb > 1)
        #expect(core.strip(for: BusAppIdentity("off"))!.levelerGainDb == 0)
    }

    @Test("the VU peak is post-gain, per strip, and reset when read")
    func vuPeak() {
        let store = BusParamStore()
        store.updateApp(BusAppIdentity("a")) { $0.volume = 0.5 }
        let core = T.makeCore(store: store, apps: ["a", "b"], rest: true)
        func play() {
            _ = T.run(core, tapChannels: [2, 2, 2], total: 48_000, block: 512) { _, abl in
                T.setTap(abl, tap: 0, left: [Float](repeating: 0.6, count: abl.frames))
                T.setTap(abl, tap: 1, left: [Float](repeating: 0.2, count: abl.frames))
            }
        }
        play()
        _ = core.consumePeak(for: BusAppIdentity("a"))   // drop the ramp's early peaks
        play()
        #expect(abs(core.consumePeak(for: BusAppIdentity("a")) - 0.3) < 1e-5)
        #expect(abs(core.consumePeak(for: BusAppIdentity("b")) - 0.2) < 1e-5)
        #expect(core.consumePeak(for: BusParamStore.restIdentity) == 0, "the rest tap carried silence")
        #expect(core.consumePeak(for: BusAppIdentity("a")) == 0, "reading resets the peak")
    }

    // MARK: Allocation probe

    @Test("render allocates nothing over 10,000 callbacks with every stage active")
    func renderDoesNotAllocate() {
        let store = BusParamStore()
        store.updateApp(BusAppIdentity("a")) { $0.eq = eqHot(); $0.leveler.enabled = true; $0.balance = 0.3 }
        store.updateApp(BusAppIdentity("b")) { $0.volume = 0.7; $0.boost = 2 }
        store.updateMaster { $0.eq = eqHot(); $0.leveler.enabled = true }
        store.updateLane("l1") { $0.settings.delayMs = 5; $0.balance = -0.2 }
        let core = T.makeCore(store: store, apps: ["a", "b", "c"], rest: true, lanes: ["l1", "l2"])
        let channels = [2, 2, 1, 6]
        let input = T.inputList(tapChannels: channels, frames: 512)
        let output = BusTestABL(channels: [2, 2], frames: 512)
        for b in 2..<6 {
            let p = input.data(b)
            var i = 0
            while i < 512 * channels[b - 2] { p[i] = 0.1 * Float(sin(Double(i) * 0.05)); i += 1 }
        }
        for _ in 0..<64 { core.render(input: UnsafePointer(input.list), output: output.list, frames: 512) }

        let renderOnly = AllocationProbe.measure {
            var i = 0
            while i < 10_000 {
                core.render(input: UnsafePointer(input.list), output: output.list, frames: i % 2 == 0 ? 512 : 173)
                i += 1
            }
        }
        guard let renderOnly else { return }
        #expect(renderOnly == 0, "render allocated \(renderOnly) times")
    }
}

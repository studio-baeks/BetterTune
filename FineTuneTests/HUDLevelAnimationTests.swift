// FineTuneTests/HUDLevelAnimationTests.swift
// The level bar's motion model: a continuous ease-out sweep that retargets from the value on
// screen (measured on BetterDisplay's HUD, see HUDLevelAnimation).

import Testing
import Foundation
@testable import FineTune

@Suite("HUD level animation")
struct HUDLevelAnimationTests {
    private let d = HUDLevelAnimation.duration

    @Test("sweeps monotonically from the old to the new value and lands exactly")
    func sweep() {
        var a = HUDLevelAnimation(value: 0.2)
        a.retarget(to: 0.5, at: 10)
        #expect(a.value(at: 10) == 0.2)
        var last = 0.2
        for i in 1...100 {
            let v = a.value(at: 10 + d * Double(i) / 100)
            #expect(v >= last)
            #expect(v <= 0.5 + 1e-12)
            last = v
        }
        #expect(abs(a.value(at: 10 + d + 1e-9) - 0.5) < 1e-12)
        #expect(a.value(at: 99) == 0.5)
        #expect(a.isSettled(at: 10 + d + 1e-9))
        #expect(!a.isSettled(at: 10 + d / 2))
    }

    @Test("moves downward the same way")
    func sweepDown() {
        var a = HUDLevelAnimation(value: 0.8)
        a.retarget(to: 0.3, at: 0)
        var last = 0.8
        for i in 1...50 {
            let v = a.value(at: d * Double(i) / 50)
            #expect(v <= last)
            last = v
        }
        #expect(abs(a.value(at: d + 1e-9) - 0.3) < 1e-12)
    }

    @Test("ease-out: more than half of a step is done in the first third of the time")
    func easesOut() {
        var a = HUDLevelAnimation(value: 0)
        a.retarget(to: 1, at: 0)
        #expect(a.value(at: d / 3) > 0.6)
    }

    @Test("a retarget in flight starts from the value on screen: no jump, no backlog")
    func retargetWithoutJump() {
        var a = HUDLevelAnimation(value: 0)
        a.retarget(to: 0.0625, at: 0)
        let mid = a.value(at: 0.05)
        a.retarget(to: 0.125, at: 0.05)
        #expect(abs(a.value(at: 0.05) - mid) < 1e-12)
        var last = mid
        for i in 1...40 {
            let v = a.value(at: 0.05 + d * Double(i) / 40)
            #expect(v >= last)
            last = v
        }
        #expect(abs(a.value(at: 0.05 + d + 1e-9) - 0.125) < 1e-12)
    }

    @Test("a held key (a step every 60 ms) never shows a value more than one step behind")
    func heldKeyDoesNotLag() {
        let step = 1.0 / 16
        var a = HUDLevelAnimation(value: 0)
        var target = 0.0
        var t = 0.0
        var shown = 0.0
        for _ in 0..<40 {
            target += step
            a.retarget(to: target, at: t)
            // Just before the next key lands, the bar is within one step of the newest target.
            t += 0.06
            let v = a.value(at: t - 1e-9)
            #expect(v >= shown - 1e-9)
            #expect(target - v <= step + 1e-9)
            shown = v
        }
        #expect(abs(a.value(at: t + d + 1e-9) - target) < 1e-12)
    }

    @Test("retargeting to the current target changes nothing; snap jumps without motion")
    func idempotentAndSnap() {
        var a = HUDLevelAnimation(value: 0.4)
        a.retarget(to: 0.4, at: 3)
        #expect(a.isSettled(at: 3))
        a.retarget(to: 0.9, at: 3)
        let before = a
        a.retarget(to: 0.9, at: 3.05)
        #expect(a == before)
        a.snap(to: 0.1)
        #expect(a.value(at: 3.05) == 0.1)
        #expect(a.isSettled(at: 3.05))
    }
}

@Suite("HUD level model")
@MainActor
struct HUDLevelModelTests {
    @Test("the first frame of a key already moves the bar and the model reads the same clock")
    func startsInTheKeysFrame() {
        var now = 100.0
        let model = HUDLevelModel(value: 0.25, clock: { now })
        model.setTarget(0.3125)
        #expect(model.isAnimating)
        #expect(model.displayValue() == 0.25)
        now += 0.033
        let v = model.displayValue()
        #expect(v > 0.25 && v < 0.3125)
        now += 1
        #expect(model.displayValue() == 0.3125)
    }

    @Test("the HUD's first value is placed directly, later ones sweep")
    func firstValueSnaps() {
        var now = 100.0
        let model = HUDLevelModel(clock: { now })
        model.setTarget(0.4)
        #expect(!model.isAnimating)
        #expect(model.displayValue() == 0.4)
        model.setTarget(0.4625)
        #expect(model.isAnimating)
        now += 1
        #expect(model.displayValue() == 0.4625)
    }

    @Test("an unanimated target jumps and does not animate")
    func unanimated() {
        let model = HUDLevelModel(value: 0, clock: { 0 })
        model.setTarget(0.7, animated: false)
        #expect(model.displayValue() == 0.7)
        #expect(!model.isAnimating)
    }
}

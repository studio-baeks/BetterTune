import AppKit
import Testing
@testable import FineTune

@Suite("ScrollClaimGate")
struct ScrollClaimGateTests {
    typealias P = NSEvent.Phase

    private func m(_ g: inout ScrollClaimGate, _ mom: P, _ t: TimeInterval) -> ScrollClaimGate.Decision {
        g.decide(phase: [], momentumPhase: mom, timestamp: t)
    }

    private func d(_ g: inout ScrollClaimGate, _ phase: P, _ t: TimeInterval) -> ScrollClaimGate.Decision {
        g.decide(phase: phase, momentumPhase: [], timestamp: t)
    }

    private func wheel(_ g: inout ScrollClaimGate, _ t: TimeInterval) -> ScrollClaimGate.Decision {
        g.decide(phase: [], momentumPhase: [], timestamp: t)
    }

    @Test("gesture started elsewhere crossing the slider passes, with its momentum")
    func gestureFromElsewhere() {
        var g = ScrollClaimGate(priorScrollTime: 1.0)
        #expect(d(&g, .changed, 1.1) == .pass)
        #expect(d(&g, .changed, 1.2) == .pass)
        #expect(d(&g, .ended, 1.3) == .pass)
        #expect(m(&g, .began, 1.4) == .pass)
        #expect(m(&g, .changed, 1.5) == .pass)
        #expect(m(&g, .ended, 1.6) == .pass)
    }

    @Test("gesture started on the slider is consumed through momentum end")
    func gestureOnSlider() {
        var g = ScrollClaimGate(priorScrollTime: nil)
        #expect(d(&g, .mayBegin, 1.0) == .consume)
        #expect(d(&g, .began, 1.01) == .consume)
        #expect(d(&g, .changed, 1.1) == .consume)
        #expect(d(&g, .ended, 1.2) == .consume)
        #expect(m(&g, .began, 1.3) == .consume)
        #expect(m(&g, .changed, 1.4) == .consume)
        #expect(m(&g, .ended, 1.5) == .consume)
        #expect(!g.claimedGesture)
        // Momentum of some other gesture passes; a new gesture on the slider is claimed.
        #expect(m(&g, .changed, 1.6) == .pass)
        #expect(d(&g, .began, 2.0) == .consume)
    }

    @Test("cancelled gesture releases the claim")
    func cancelled() {
        var g = ScrollClaimGate(priorScrollTime: nil)
        #expect(d(&g, .began, 1.0) == .consume)
        #expect(d(&g, .cancelled, 1.1) == .consume)
        #expect(d(&g, .changed, 1.2) == .pass)
    }

    @Test("wheel already turning when the slider arrives passes")
    func wheelDuringListScroll() {
        var g = ScrollClaimGate(priorScrollTime: 1.0)
        #expect(wheel(&g, 1.1) == .pass)
        #expect(wheel(&g, 1.25) == .pass)
        #expect(wheel(&g, 1.4) == .pass)
        #expect(!g.claimedWheel)
    }

    @Test("wheel after a pause adjusts and keeps adjusting")
    func wheelAfterPause() {
        var g = ScrollClaimGate(priorScrollTime: 1.0)
        #expect(wheel(&g, 1.1) == .pass)
        #expect(wheel(&g, 1.5) == .consume)
        #expect(wheel(&g, 1.6) == .consume)
        #expect(wheel(&g, 3.0) == .consume)
    }

    @Test("wheel with no earlier scroll adjusts at once")
    func wheelFresh() {
        var g = ScrollClaimGate(priorScrollTime: nil)
        #expect(wheel(&g, 5.0) == .consume)
    }

    @Test("wheel last turned long before hover adjusts")
    func wheelStale() {
        var g = ScrollClaimGate(priorScrollTime: 1.0)
        #expect(wheel(&g, 2.0) == .consume)
    }

    @Test("trackpad gesture does not touch wheel state")
    func independence() {
        var g = ScrollClaimGate(priorScrollTime: nil)
        #expect(d(&g, .began, 1.0) == .consume)
        #expect(d(&g, .ended, 1.1) == .consume)
        #expect(!g.claimedWheel)
    }
}

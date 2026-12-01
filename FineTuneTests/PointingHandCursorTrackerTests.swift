// FineTuneTests/PointingHandCursorTrackerTests.swift
// BetterTune: cursor push/pop stays balanced.

import Testing
@testable import FineTune

@Suite("PointingHandCursorTracker")
struct PointingHandCursorTrackerTests {
    private final class Count { var pushes = 0; var pops = 0 }

    @Test("enter then disappear pops once")
    func disappearPops() {
        let c = Count()
        var t = PointingHandCursorTracker()
        t.hoverChanged(true, push: { c.pushes += 1 }, pop: { c.pops += 1 })
        t.disappeared(pop: { c.pops += 1 })
        #expect(c.pushes == 1 && c.pops == 1)
    }

    @Test("a second enter does not push again")
    func doubleEnter() {
        let c = Count()
        var t = PointingHandCursorTracker()
        t.hoverChanged(true, push: { c.pushes += 1 }, pop: { c.pops += 1 })
        t.hoverChanged(true, push: { c.pushes += 1 }, pop: { c.pops += 1 })
        #expect(c.pushes == 1)
    }

    @Test("an exit with no enter does not pop")
    func strayExit() {
        let c = Count()
        var t = PointingHandCursorTracker()
        t.hoverChanged(false, push: { c.pushes += 1 }, pop: { c.pops += 1 })
        t.disappeared(pop: { c.pops += 1 })
        #expect(c.pops == 0)
    }
}

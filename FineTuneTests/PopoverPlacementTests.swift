// FineTuneTests/PopoverPlacementTests.swift
// BetterTune: dropdown panels stay on screen.

import Testing
import AppKit
@testable import FineTune

@Suite("PopoverPlacement")
struct PopoverPlacementTests {
    private let visible = NSRect(x: 0, y: 80, width: 1440, height: 800)
    private let size = NSSize(width: 220, height: 220)

    @Test("room below keeps the panel under the trigger")
    func below() {
        let trigger = NSRect(x: 100, y: 600, width: 200, height: 30)
        let o = PopoverPlacement.panelOrigin(trigger: trigger, size: size, visible: visible)
        #expect(o == NSPoint(x: 100, y: 600 - 220 - 4))
    }

    @Test("a trigger near the bottom flips the panel above it")
    func flipsAbove() {
        let trigger = NSRect(x: 100, y: 150, width: 200, height: 30)
        let o = PopoverPlacement.panelOrigin(trigger: trigger, size: size, visible: visible)
        #expect(NSRect(origin: o, size: size).minY >= visible.minY)
        #expect(o.y == trigger.maxY + 4)
    }

    @Test("no room on either side clamps into the visible frame")
    func clamps() {
        let short = NSRect(x: 0, y: 0, width: 1440, height: 200)
        let trigger = NSRect(x: 1400, y: 100, width: 200, height: 30)
        let o = PopoverPlacement.panelOrigin(trigger: trigger, size: size, visible: short)
        #expect(o.y == short.minY)
        #expect(o.x == short.maxX - size.width)
    }
}

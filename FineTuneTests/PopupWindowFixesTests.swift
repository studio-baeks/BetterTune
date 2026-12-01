// FineTuneTests/PopupWindowFixesTests.swift
// BetterTune: popup placement, dismissal gate, event monitor start and plugin window cascade.
import AppKit
import Foundation
import Testing
@testable import FineTune

@Suite("Popup placement")
struct PopupPlacementTests {
    private let item = CGRect(x: 1200, y: 863, width: 30, height: 24)
    private let visible = CGRect(x: 0, y: 70, width: 1440, height: 793)

    @Test("a popup taller than the room below the menu bar is shortened, not cut off")
    func verticalClamp() {
        let frame = PopupPlacement.frame(statusItemFrame: item, size: CGSize(width: 510, height: 860),
                                         alignment: -1, reverse: true, visibleFrame: visible, border: 2)
        #expect(frame.minY >= visible.minY)
        #expect(frame.maxY == item.minY)
    }

    @Test("a popup that fits keeps its size and sits under the item")
    func fits() {
        let frame = PopupPlacement.frame(statusItemFrame: item, size: CGSize(width: 510, height: 500),
                                         alignment: -1, reverse: true, visibleFrame: visible, border: 2)
        #expect(frame.size == CGSize(width: 510, height: 500))
        #expect(frame.origin.y == item.origin.y - 500)
    }
}

@Suite("Popup dismiss gate")
struct PopupDismissGateTests {
    @Test("a second dismissal while one runs is ignored")
    func idempotent() {
        var gate = PopupDismissGate()
        let first = gate.begin()
        let second = gate.begin()
        #expect(first != nil)
        #expect(second == nil)
    }

    @Test("a show during a fade makes the old completion stale")
    func showCancels() throws {
        var gate = PopupDismissGate()
        let began = gate.begin()
        let token = try #require(began)
        gate.cancel()
        let stale = gate.finish(token)
        let next = gate.begin()
        #expect(stale == false)
        #expect(next != nil)
    }

    @Test("the current completion finishes once")
    func finishOnce() throws {
        var gate = PopupDismissGate()
        let began = gate.begin()
        let token = try #require(began)
        let first = gate.finish(token)
        let second = gate.finish(token)
        #expect(first)
        #expect(second == false)
    }
}

@Suite("Event monitor")
struct EventMonitorTests {
    @Test("starting twice removes the first token instead of leaking it")
    func startTwice() {
        var added = 0
        var removed: [Int] = []
        let monitor = GlobalEventMonitor(mask: .leftMouseDown, handler: { _ in },
                                         add: { _, _ in added += 1; return added },
                                         remove: { removed.append($0 as! Int) })
        monitor.start()
        monitor.start()
        #expect(removed == [1])
        monitor.stop()
        #expect(removed == [1, 2])
    }
}

@Suite("Plugin windows")
@MainActor
struct PluginWindowCascadeTests {
    private final class Session: EffectsEditingSession {
        var latencyFrames = 0
        var audioUnit: AUAudioUnit? { nil }
        func saveState() async throws -> Data { Data() }
        func close() {}
    }

    @Test("two windows of the same plugin do not open on top of each other")
    func cascade() {
        let windows = PluginWindowController()
        let a = UUID(), b = UUID()
        let name = "BetterTune.Plugin.test-\(UUID().uuidString)"
        windows.present(session: Session(), slotID: a, title: "A", frameName: name)
        windows.present(session: Session(), slotID: b, title: "B", frameName: name)
        let first = windows.frame(forSlot: a)
        let second = windows.frame(forSlot: b)
        #expect(first != nil && second != nil)
        #expect(first?.origin != second?.origin)
        windows.dismiss(slotID: a)
        windows.dismiss(slotID: b)
    }
}

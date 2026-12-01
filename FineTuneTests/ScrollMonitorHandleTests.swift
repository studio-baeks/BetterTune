// FineTuneTests/ScrollMonitorHandleTests.swift
// BetterTune: the scroll monitor lifecycle never orphans a token.

import Testing
import Foundation
import AppKit
@testable import FineTune

@MainActor
@Suite("ScrollMonitorHandle")
struct ScrollMonitorHandleTests {
    private final class Counter { var adds = 0; var removes = 0 }

    private func makeHandle(_ c: Counter) -> ScrollMonitorHandle {
        ScrollMonitorHandle(
            add: { _ in c.adds += 1; return c.adds as Any },
            remove: { _ in c.removes += 1 }
        )
    }

    @Test("a second install without an exit adds no second monitor")
    func doubleInstall() {
        let c = Counter()
        let handle = makeHandle(c)
        handle.install { $0 }
        handle.install { $0 }
        #expect(c.adds == 1)
        handle.uninstall()
        #expect(c.removes == 1)
        #expect(!handle.isInstalled)
    }

    @Test("uninstall without install removes nothing; reinstall works")
    func uninstallIdle() {
        let c = Counter()
        let handle = makeHandle(c)
        handle.uninstall()
        #expect(c.removes == 0)
        handle.install { $0 }
        handle.uninstall()
        handle.install { $0 }
        #expect(c.adds == 2)
        #expect(c.removes == 1)
    }

    @Test("the repeat loop stops once the mouse button is up")
    func repeatPolicy() {
        #expect(RepeatPolicy.shouldContinue(isCancelled: false, primaryButtonDown: true))
        #expect(!RepeatPolicy.shouldContinue(isCancelled: false, primaryButtonDown: false))
        #expect(!RepeatPolicy.shouldContinue(isCancelled: true, primaryButtonDown: true))
    }

    @Test("only the visible owner window's events are consumed")
    func ownerWindowGate() {
        let rect = NSRect(x: 0, y: 0, width: 100, height: 100)
        let popup = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: true)
        let settings = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: true)
        popup.isReleasedWhenClosed = false
        settings.isReleasedWhenClosed = false
        settings.orderFrontRegardless()
        popup.orderOut(nil)
        defer { settings.orderOut(nil) }
        // Stale popup monitor, scroll lands in the visible Settings window.
        #expect(!ScrollMonitorHandle.shouldConsume(eventWindow: settings, ownerWindow: popup))
        // Hidden owner never consumes, even for its own events.
        #expect(!ScrollMonitorHandle.shouldConsume(eventWindow: popup, ownerWindow: popup))
        #expect(ScrollMonitorHandle.shouldConsume(eventWindow: settings, ownerWindow: settings))
        #expect(!ScrollMonitorHandle.shouldConsume(eventWindow: nil, ownerWindow: settings))
        #expect(!ScrollMonitorHandle.shouldConsume(eventWindow: settings, ownerWindow: nil))
    }
}

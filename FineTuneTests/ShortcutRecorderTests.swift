// FineTuneTests/ShortcutRecorderTests.swift
// Reproduces the Settings › Shortcuts recorder in a real window: focus it, queue a real
// key-down (⌘P) through the event queue so local event monitors see it, and check that the
// shortcut is stored.
import AppKit
import Carbon.HIToolbox
import KeyboardShortcuts
import Testing
@testable import FineTune

@Suite("Shortcut recorder", .serialized)
@MainActor
struct ShortcutRecorderTests {
    private func pump(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
        }
    }

    @Test("a focused recorder stores ⌘P")
    func recordsCommandP() throws {
        let name = KeyboardShortcuts.Name("test.recorder.\(UUID().uuidString)")
        defer { KeyboardShortcuts.reset(name) }

        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 320, height: 80),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let recorder = KeyboardShortcuts.RecorderCocoa(for: name)
        recorder.frame = NSRect(x: 20, y: 24, width: 200, height: 24)
        window.contentView?.addSubview(recorder)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        pump(0.2)
        #expect(window.makeFirstResponder(recorder))
        pump(0.1)

        let down = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: "p", charactersIgnoringModifiers: "p",
            isARepeat: false, keyCode: UInt16(kVK_ANSI_P)))
        NSApp.postEvent(down, atStart: false)
        pump(0.3)

        let stored = KeyboardShortcuts.getShortcut(for: name)
        #expect(stored == KeyboardShortcuts.Shortcut(.p, modifiers: [.command]), "stored: \(String(describing: stored)), key window: \(String(describing: NSApp.keyWindow)), first responder: \(String(describing: window.firstResponder))")
    }
}

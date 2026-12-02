// Test-only snapshot harness for the first-run Starter. Skipped unless SNAPSHOT_DIR is set
// (TEST_RUNNER_SNAPSHOT_DIR); SNAPSHOT_LOCALE=ko with `-testLanguage ko -testRegion KR` renders Korean.
// Writes starter-<step>[-state]-<light|dark>-<en|ko>.png.

import Testing
import Foundation
import AppKit
import SwiftUI
@testable import FineTune

@Suite("Starter snapshots")
@MainActor
struct StarterSnapshotTests {
    nonisolated(unsafe) static let outputDir = ProcessInfo.processInfo.environment["SNAPSHOT_DIR"]
    nonisolated(unsafe) static let localeID = ProcessInfo.processInfo.environment["SNAPSHOT_LOCALE"] ?? "en"

    private func render(_ view: some View, dark: Bool, to url: URL) async throws {
        let scene = view
            .environment(\.colorScheme, dark ? .dark : .light)
            .environment(\.locale, Locale(identifier: Self.localeID))
        let host = NSHostingView(rootView: scene)
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let size = NSSize(width: StarterMetrics.width, height: StarterMetrics.height)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = host.appearance
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.orderBack(nil)
        for _ in 0..<4 { try await Task.sleep(for: .milliseconds(100)) }
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])!.write(to: url)
        window.orderOut(nil)
    }

    @Test("render the Starter steps to PNG", .enabled(if: StarterSnapshotTests.outputDir != nil))
    func renderSteps() async throws {
        let dir = URL(fileURLWithPath: Self.outputDir!)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let settings = SettingsManager(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("BTStarter-\(UUID().uuidString)"))
        let permission = AudioRecordingPermission()
        let accessibility = AccessibilityPermissionService()

        var summary = FineTuneImportSummary()
        summary.appCount = 12
        summary.deviceCount = 4
        summary.presetCount = 3
        summary.appSettingsImported = true

        // (label, step index, permission status, import state)
        typealias Case = (String, Int, AudioCapturePermissionStatus, StarterFlow.ImportState)
        let cases: [Case] = [
            ("1-welcome", 0, .unknown, .ready),
            ("2-permission", 1, .unknown, .ready),
            ("2-permission-granted", 1, .authorized, .ready),
            ("2-permission-denied", 1, .denied, .ready),
            ("3-import", 2, .authorized, .ready),
            ("3-import-already", 2, .authorized, .alreadyDone),
            ("3-import-done", 2, .authorized, .done(lines: summary.lines(enLocale))),
            ("4-options", 3, .authorized, .ready),
            ("5-done", 4, .authorized, .ready),
        ]
        for (label, index, status, importState) in cases {
            for dark in [false, true] {
                let flow = StarterFlow(importAvailable: true)
                for _ in 0..<index { flow.next() }
                flow.importState = importState
                permission.status = status
                let view = StarterView(flow: flow, settings: settings, permission: permission,
                                       accessibility: accessibility, onFinish: {})
                try await render(view, dark: dark,
                                 to: dir.appendingPathComponent("starter-\(label)-\(dark ? "dark" : "light")-\(Self.localeID).png"))
            }
        }
        // Without FineTune settings the import step is absent.
        for dark in [false, true] {
            let flow = StarterFlow(importAvailable: false)
            for _ in 0..<2 { flow.next() }
            permission.status = .authorized
            let view = StarterView(flow: flow, settings: settings, permission: permission,
                                   accessibility: accessibility, onFinish: {})
            try await render(view, dark: dark,
                             to: dir.appendingPathComponent("starter-4-options-noimport-\(dark ? "dark" : "light")-\(Self.localeID).png"))
        }
    }
}

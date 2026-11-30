// Test-only snapshot of the Tahoe volume HUD's layout. Skipped unless SNAPSHOT_DIR is set
// (TEST_RUNNER_SNAPSHOT_DIR for xcodebuild). The Liquid Glass is AppKit's and is not drawn
// offscreen, so a dark rounded plate stands in for it.
import AppKit
import SwiftUI
import Testing
@testable import FineTune

@Suite("HUD snapshot")
@MainActor
struct HUDSnapshotTests {
    nonisolated(unsafe) static let outputDir = ProcessInfo.processInfo.environment["SNAPSHOT_DIR"]

    @Test("render the Tahoe HUD to PNG", .enabled(if: HUDSnapshotTests.outputDir != nil))
    func render() throws {
        let dir = URL(fileURLWithPath: Self.outputDir!)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (label, fraction, mute) in [("mid", Float(0.62), false), ("muted", Float(0.4), true), ("full", Float(1), false)] {
            let view = TahoeStyleHUD(sliderFraction: fraction, mute: mute, deviceName: "Desk")
                .background(Capsule().fill(Color(white: 0.2)))
                .padding(20)
                .background(Color(white: 0.12))
                .environment(\.colorScheme, .dark)
            let host = NSHostingView(rootView: view)
            host.appearance = NSAppearance(named: .darkAqua)
            host.frame = NSRect(x: 0, y: 0, width: TahoeStyleHUD.frameWidth + 40, height: TahoeStyleHUD.frameHeight + 40)
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
            host.cacheDisplay(in: host.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])!.write(to: dir.appendingPathComponent("hud-\(label).png"))
        }
    }
}

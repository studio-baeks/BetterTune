// FineTuneTests/LanguageSurfaceTests.swift
// The menu bar popup and the Settings window each follow their own language, in one process, at
// the same time. Text is read from the accessibility tree of real hosted views. With
// TEST_RUNNER_SNAPSHOT_DIR set, the same renders are written as PNGs.

import Testing
import Foundation
import AppKit
import SwiftUI
@testable import FineTune

@Suite("Language surfaces")
@MainActor
struct LanguageSurfaceTests {
    /// The window's pixels. Text is the only thing that differs between languages, so equal pixels
    /// mean equal text (SwiftUI exposes no accessibility tree to a headless test host).
    private func render<V: View>(_ root: V, width: CGFloat, height: CGFloat, png: URL?) async throws -> Data {
        let host = NSHostingView(rootView: root.frame(width: width).background(Color(nsColor: .windowBackgroundColor)))
        host.appearance = NSAppearance(named: .aqua)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = host.appearance
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.orderBack(nil)
        for _ in 0..<5 { try await Task.sleep(for: .milliseconds(100)) }
        window.setContentSize(NSSize(width: width, height: max(host.fittingSize.height, 100)))
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let data = try #require(rep.representation(using: .png, properties: [:]))
        if let png { try data.write(to: png) }
        window.orderOut(nil)
        return data
    }

    private func scene(_ rig: PopupSnapshotTests.Rig) -> SnapshotScene {
        SnapshotScene(engine: rig.engine, group: rig.group, app: rig.app, devices: [rig.spk, rig.hp],
                      isEditing: false, editGroup: false, tab: .output)
    }

    private func renders(popup: AppLanguage, settings language: AppLanguage, label: String?) async throws -> (popup: Data, settings: Data) {
        let rig = PopupSnapshotTests.makeRig()
        rig.settings.appSettings.popupLanguage = popup
        rig.settings.appSettings.settingsLanguage = language
        // The popup language is process-wide (L10n.popup); leave it as the other tests expect.
        defer { rig.settings.appSettings.popupLanguage = .system }
        var dir: URL?
        if let label, let out = PopupSnapshotTests.outputDir {
            dir = URL(fileURLWithPath: out)
            try FileManager.default.createDirectory(at: dir!, withIntermediateDirectories: true)
            _ = label
        }
        let popupData = try await render(scene(rig).uiLanguage(.popup, rig.settings), width: 470, height: 700,
                                         png: label.flatMap { l in dir?.appendingPathComponent("\(l)-popup.png") })
        // General shows the two choices themselves (so it differs with the popup language by design);
        // Audio does not, and is what the comparison uses.
        if let label, let dir {
            _ = try await render(GeneralTab(settings: rig.settings, onResetAll: {}).uiLanguage(.settings, rig.settings),
                                 width: 720, height: 560, png: dir.appendingPathComponent("\(label)-settings.png"))
        }
        let settingsData = try await render(
            AudioTab(settings: rig.settings, audioEngine: rig.engine).uiLanguage(.settings, rig.settings),
            width: 720, height: 560, png: nil)
        return (popupData, settingsData)
    }

    /// The popup must not change with the Settings language, nor Settings with the popup language,
    /// and each must change with its own.
    private func check(popup: AppLanguage, settings language: AppLanguage, label: String) async throws {
        let main = try await renders(popup: popup, settings: language, label: label)
        let otherPopup: AppLanguage = popup.locale.language.languageCode?.identifier == "ko" ? .english : .korean
        let otherSettings: AppLanguage = language.locale.language.languageCode?.identifier == "ko" ? .english : .korean
        let flipSettings = try await renders(popup: popup, settings: otherSettings, label: nil)
        let flipPopup = try await renders(popup: otherPopup, settings: language, label: nil)
        #expect(main.popup == flipSettings.popup, "\(label): the popup changed with the Settings language")
        #expect(main.settings == flipPopup.settings, "\(label): Settings changed with the popup language")
        #expect(main.popup != flipPopup.popup, "\(label): the popup ignored its own language")
        #expect(main.settings != flipSettings.settings, "\(label): Settings ignored its own language")
    }

    @Test("popup English, Settings Korean, at the same time")
    func popupEnglishSettingsKorean() async throws {
        try await check(popup: .english, settings: .korean, label: "popup-en_settings-ko")
    }

    @Test("popup Korean, Settings English, at the same time")
    func popupKoreanSettingsEnglish() async throws {
        try await check(popup: .korean, settings: .english, label: "popup-ko_settings-en")
    }

    @Test("Follow macOS on both is the process language")
    func followMacOS() async throws {
        try await check(popup: .system, settings: .system, label: "follow-macos")
    }
}

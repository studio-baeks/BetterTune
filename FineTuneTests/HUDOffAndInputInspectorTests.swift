// FineTuneTests/HUDOffAndInputInspectorTests.swift
// HUD style "Off" and the input-device inspector.

import Testing
import Foundation
import AppKit
@testable import FineTune

@Suite("HUD style off")
@MainActor
struct HUDOffTests {

    private func makeController(style: HUDStyle) -> HUDWindowController {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let settings = SettingsManager(directory: dir)
        var app = settings.appSettings
        app.hudStyle = style
        settings.updateAppSettings(app)
        let hud = HUDWindowController(
            settingsManager: settings,
            mediaKeyStatus: MediaKeyStatus(),
            popupVisibility: PopupVisibilityService()
        )
        hud.frameProvider = { NSRect(x: 0, y: 23, width: 1440, height: 877) }
        return hud
    }

    @Test("off: show() is counted but never builds a panel")
    func offShowsNothing() {
        let hud = makeController(style: .off)
        hud.show(sliderFraction: 0.5, mute: false, deviceName: "Desk")
        #expect(hud.showCallCount == 1)
        #expect(hud.showDidUpdatePanel == false)
    }

    @Test("off: per-app HUDs are suppressed too")
    func offSuppressesPerApp() {
        let hud = makeController(style: .off)
        hud.showPerAppNotControlledHUD(displayName: "App", bundleID: nil, icon: nil)
        #expect(hud.showDidUpdatePanel == false)
    }

    @Test("off position math falls back to bottom-center")
    func offPosition() {
        let frame = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let off = HUDWindowController.computePosition(
            style: .off, size: NSSize(width: 200, height: 200), visibleFrame: frame, suppressionDegraded: false
        )
        let classic = HUDWindowController.computePosition(
            style: .classic, size: NSSize(width: 200, height: 200), visibleFrame: frame, suppressionDegraded: false
        )
        #expect(off == classic)
    }
}

@Suite("Input device inspector")
struct InputInspectorTests {

    @Test("Software-volume toggle is output-only")
    func toggleHiddenForInput() {
        #expect(DeviceDetailSheet.shouldShowToggle(autoTier: .hardware, isInputDevice: true) == false)
        #expect(DeviceDetailSheet.shouldShowToggle(autoTier: .ddc, isInputDevice: true) == false)
        #expect(DeviceDetailSheet.shouldShowToggle(autoTier: .hardware, isInputDevice: false) == true)
        #expect(DeviceDetailSheet.shouldShowToggle(autoTier: .software, isInputDevice: false) == false)
        #expect(DeviceDetailSheet.shouldShowToggle(autoTier: .hardware) == true)
    }
}

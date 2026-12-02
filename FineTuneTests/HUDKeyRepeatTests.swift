// FineTuneTests/HUDKeyRepeatTests.swift
// What is left between a key repeat and the HUD's pixels: the main-thread cost of one
// `HUDWindowController.show` (real fullscreen check, real hosting view) and whether the
// HUD value can ever trail or step backwards while a key is held over slow devices.

import Testing
import Foundation
import AppKit
import AudioToolbox
import os
@testable import FineTune

@Suite("HUD — main-thread cost of one key repeat")
@MainActor
struct HUDShowCostTests {
    private func makeController(style: HUDStyle, realFullscreenCheck: Bool) -> HUDWindowController {
        let settings = SettingsManager(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString))
        var app = settings.appSettings
        app.hudStyle = style
        settings.updateAppSettings(app)
        let hud = HUDWindowController(settingsManager: settings, mediaKeyStatus: MediaKeyStatus(), popupVisibility: PopupVisibilityService())
        hud.frameProvider = { NSRect(x: 0, y: 23, width: 1440, height: 877) }
        if !realFullscreenCheck { hud.isFullscreenProvider = { false } }
        hud.hideDelayOverride = .seconds(30)
        return hud
    }

    private func ms(_ d: Duration) -> Double {
        Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
    }

    /// Per-repeat cost of `show` (the first call, the grow-in, is not counted), with the real
    /// foreground-window fullscreen check.
    private func bench(_ style: HUDStyle, realFullscreen: Bool = true) async -> (median: Double, max: Double) {
        let hud = makeController(style: style, realFullscreenCheck: realFullscreen)
        hud.show(sliderFraction: 0.05, mute: false, deviceName: "Speakers")
        var costs: [Double] = []
        for step in 2...40 {
            let t = ContinuousClock.now
            hud.show(sliderFraction: Double(step) / 40, mute: false, deviceName: "Speakers")
            costs.append(ms(ContinuousClock.now - t))
            try? await Task.sleep(for: .milliseconds(33))   // lets the runloop render, as a held key does
        }
        hud.shutdown()
        costs.sort()
        return (costs[costs.count / 2], costs.last ?? 0)
    }

    @Test("the first show after launch is cheaper once the panel is prewarmed")
    func firstShowPrewarmed() {
        func firstShow(prewarm: Bool) -> Double {
            let hud = makeController(style: .tahoe, realFullscreenCheck: false)
            if prewarm { hud.prewarm() }
            let t = ContinuousClock.now
            hud.show(sliderFraction: 0.5, mute: false, deviceName: "Speakers")
            let cost = ms(ContinuousClock.now - t)
            hud.shutdown()
            return cost
        }
        _ = firstShow(prewarm: false)   // the process-wide first use of SwiftUI and glass is not the measure
        // Medians of interleaved runs: one sample each flipped whenever the machine was busy.
        var colds: [Double] = [], warms: [Double] = []
        for _ in 0..<5 {
            colds.append(firstShow(prewarm: false))
            warms.append(firstShow(prewarm: true))
        }
        let cold = colds.sorted()[2]
        let warm = warms.sorted()[2]
        print("hud first show: cold \(cold) ms, prewarmed \(warm) ms")
        #expect(warm <= cold)
    }

    @Test("show() on a repeat stays far below one key-repeat interval")
    func repeatCost() async {
        let tahoe = await bench(.tahoe)
        let classic = await bench(.classic)
        let noFS = await bench(.tahoe, realFullscreen: false)
        print("hud-show bench without fullscreen check: tahoe median \(noFS.median) ms max \(noFS.max) ms")
        print("hud-show bench: tahoe median \(tahoe.median) ms max \(tahoe.max) ms, classic median \(classic.median) ms max \(classic.max) ms")
        // show() now also commits the HUD's pixels (displayIfNeeded + CATransaction.flush) before the
        // key handler goes on to the write and the pop; that render used to happen after all of it.
        // Budget: a quarter of the ~33 ms key-repeat interval, so repeats never back up. The flush
        // commits every pending layer change in the process, so in the full suite (many windows
        // left by earlier UI tests) it measures 3–5 ms against ~1–2.5 ms alone; 4 ms was too tight.
        #expect(tahoe.median < 8, "tahoe repeat costs \(tahoe.median) ms")
        #expect(classic.median < 8, "classic repeat costs \(classic.median) ms")
    }
}

@Suite("Volume keys — HUD value while a key is held")
@MainActor
struct HeldKeyHUDValueTests {
    private final class RecordingHUD: MediaKeyHUDPresenting {
        var shows: [Double] = []
        func show(sliderFraction: Double, mute: Bool, deviceName: String) { shows.append(sliderFraction) }
        func swallowObserved() {}
    }

    private func makeMonitor(hud: RecordingHUD) -> MediaKeyMonitor {
        let settings = SettingsManager(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString))
        var app = settings.appSettings
        app.mediaKeyControlEnabled = true
        settings.updateAppSettings(app)
        let deviceMonitor = MockAudioDeviceMonitor()
        let engine = AudioEngine(
            permission: AudioRecordingPermission(),
            settingsManager: settings,
            autoEQProfileManager: AutoEQProfileManager(),
            deviceProvider: deviceMonitor,
            deviceVolumeMonitor: MockDeviceVolumeProviding(deviceMonitor: deviceMonitor),
            startMonitorsAutomatically: false
        )
        return MediaKeyMonitor(
            decoder: StubMediaKeyDecoder(),
            audioEngine: engine,
            settingsManager: settings,
            accessibility: MockAccessibilityTrustProviding(isTrusted: true),
            hudController: hud,
            popupVisibility: PopupVisibilityService(),
            mediaKeyStatus: MediaKeyStatus()
        )
    }

    /// Holds volume-up over a slow device (20 ms per HAL write) at the 33 ms repeat cadence,
    /// with HAL echoes arriving the way the listener delivers them: late, carrying whatever
    /// the device holds at that moment, and ignored while a write is queued (as
    /// DeviceVolumeMonitor does). The cache is read for every next step, as the key path does.
    @Test("the HUD shows exactly the requested value at once and never steps back")
    func heldKeyNeverGoesBackwards() async {
        let hud = RecordingHUD()
        let monitor = makeMonitor(hud: hud)
        let device = OSAllocatedUnfairLock(initialState: Float(0))
        let writer = HardwareVolumeWriter(write: { _, v in
            Thread.sleep(forTimeInterval: 0.020)
            device.withLock { $0 = v }
            return true
        }, onIdle: { _, _ in })
        var cache: Float = 0
        var perEventMs: [Double] = []
        let delta = Float(SettingsManager(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)).appSettings.volumeHotkeyStep.sliderDelta)
        var expected: [Double] = []
        var slider = Float(0)
        for press in 0..<20 {
            slider = min(1, slider + delta)
            expected.append(Double(slider))
            let t = ContinuousClock.now
            monitor.handleCore(
                event: .volumeUp(isRepeat: press > 0),
                deviceID: 1, tier: .hardware, deviceName: "Slow",
                currentVolume: cache, currentMute: false,
                setVolume: { _, v in cache = v; writer.enqueue(1, v) },
                setMute: { _, _ in }
            )
            perEventMs.append(Double((ContinuousClock.now - t).components.attoseconds) / 1e15)
            // A late echo in the middle of the interval: adopted only when the device is idle.
            try? await Task.sleep(for: .milliseconds(16))
            if !writer.isBusy(1) { cache = device.withLock { $0 } }
            try? await Task.sleep(for: .milliseconds(17))
        }
        #expect(hud.shows.count == 20)
        for (shown, want) in zip(hud.shows, expected) {
            #expect(abs(shown - want) < 0.001, "HUD showed \(shown), requested \(want)")
        }
        #expect(zip(hud.shows, hud.shows.dropFirst()).allSatisfy { $0 <= $1 }, "HUD went backwards: \(hud.shows)")
        let worst = perEventMs.max() ?? 0
        print("held-key HUD value: 20 repeats over a 20 ms device, key path max \(worst) ms/event")
        #expect(worst < 3, "key path took \(worst) ms for one repeat")
    }
}


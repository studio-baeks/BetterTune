// FineTuneTests/VolumeKeyLatencyTests.swift
// The HUD lagged behind held volume keys: every key repeat did one blocking HAL write per
// group member on the main thread (measured on this Mac: USB DAC 15 ms median / 146 ms
// worst, wired headphones 3.5 ms, speakers 1.2 ms), so repeats queued up and the HUD only
// caught up after the backlog drained. Fakes only: no device is touched and nothing plays.

import Testing
import Foundation
import AppKit
import AudioToolbox
import os
@testable import FineTune

// MARK: - HardwareVolumeWriter

@Suite("HardwareVolumeWriter — off-main, last value wins")
struct HardwareVolumeWriterTests {

    /// Thread-safe log of what the "HAL" received.
    private nonisolated final class FakeHAL: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock(initialState: [(id: AudioDeviceID, volume: Float, onMain: Bool)]())
        let latency: TimeInterval
        var ok = true
        init(latency: TimeInterval) { self.latency = latency }
        nonisolated func write(_ id: AudioDeviceID, _ volume: Float) -> Bool {
            Thread.sleep(forTimeInterval: latency)
            lock.withLock { $0.append((id, volume, Thread.isMainThread)) }
            return ok
        }
        var writes: [(id: AudioDeviceID, volume: Float, onMain: Bool)] { lock.withLock { $0 } }
    }

    @MainActor
    private func waitIdle(_ idle: IdleBox, count: Int = 1, timeout: TimeInterval = 5) async {
        let deadline = Date().addingTimeInterval(timeout)
        while idle.events.count < count && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @MainActor
    final class IdleBox: @unchecked Sendable {
        var events: [(id: AudioDeviceID, failed: Bool)] = []
    }

    @MainActor
    @Test("enqueue returns at once even when every HAL write takes 20 ms")
    func enqueueDoesNotBlockMainThread() async {
        let hal = FakeHAL(latency: 0.020)
        let idle = IdleBox()
        let writer = HardwareVolumeWriter(write: hal.write, onIdle: { id, failed in
            MainActor.assumeIsolated { idle.events.append((id, failed)) }
        })
        let start = ContinuousClock.now
        for step in 1...100 { writer.enqueue(7, Float(step) / 100) }
        let elapsed = ContinuousClock.now - start
        // 100 blocking writes would take 2 s on the main thread; queuing them takes microseconds.
        #expect(elapsed < .milliseconds(20), "100 enqueues took \(elapsed)")
        #expect(writer.isBusy(7))
        await waitIdle(idle)
        #expect(!writer.isBusy(7))
        let writes = hal.writes
        #expect(writes.last?.volume == 1.0, "the last requested value must be the last one written")
        #expect(writes.count < 10, "overtaken values are skipped: \(writes.count) writes for 100 requests")
        #expect(writes.allSatisfy { !$0.onMain })
        #expect(zip(writes, writes.dropFirst()).allSatisfy { $0.volume <= $1.volume }, "writes of one device stay in order")
    }

    @MainActor
    @Test("a slow device does not delay another one")
    func devicesAreIndependent() async {
        let hal = FakeHAL(latency: 0.010)
        let idle = IdleBox()
        let slow = OSAllocatedUnfairLock(initialState: false)
        let writer = HardwareVolumeWriter(write: { id, v in
            if id == 1 { slow.withLock { $0 = true }; Thread.sleep(forTimeInterval: 0.3) }
            return hal.write(id, v)
        }, onIdle: { id, failed in
            MainActor.assumeIsolated { idle.events.append((id, failed)) }
        })
        writer.enqueue(1, 0.5)
        writer.enqueue(2, 0.5)
        let start = ContinuousClock.now
        while !(idle.events.contains { $0.id == 2 }) && ContinuousClock.now - start < .seconds(2) {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(idle.events.contains { $0.id == 2 })
        #expect(writer.isBusy(1), "the slow device is still writing when the fast one is done")
        await waitIdle(idle, count: 2)
    }

    @MainActor
    @Test("a failed write is reported when the device goes idle")
    func failureIsReported() async {
        let hal = FakeHAL(latency: 0)
        hal.ok = false
        let idle = IdleBox()
        let writer = HardwareVolumeWriter(write: hal.write, onIdle: { id, failed in
            MainActor.assumeIsolated { idle.events.append((id, failed)) }
        })
        writer.enqueue(3, 0.4)
        await waitIdle(idle)
        #expect(idle.events.first?.failed == true)
    }
}

// MARK: - Key path

@Suite("Volume keys — HUD does not wait for the device")
@MainActor
struct VolumeKeyPathLatencyTests {

    private final class RecordingHUD: MediaKeyHUDPresenting {
        var events: [String] = []
        var shows: [Double] = []
        func show(sliderFraction: Double, mute: Bool, deviceName: String) {
            shows.append(sliderFraction)
            events.append("hud")
        }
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

    /// Three group members as measured here (USB DAC 15 ms, headphones 3.5 ms, speakers 1.2 ms),
    /// written the way the monitor does it now: through the writer.
    private func runHeldKey(blockingOnMain: Bool, presses: Int) async -> (perEventMs: [Double], hud: RecordingHUD, halWrites: Int) {
        let hud = RecordingHUD()
        let monitor = makeMonitor(hud: hud)
        let writes = OSAllocatedUnfairLock(initialState: 0)
        let latencies: [AudioDeviceID: TimeInterval] = [1: 0.015, 2: 0.0035, 3: 0.0012]
        let hal: @Sendable (AudioDeviceID, Float) -> Bool = { id, _ in
            Thread.sleep(forTimeInterval: latencies[id] ?? 0)
            writes.withLock { $0 += 1 }
            return true
        }
        let writer = HardwareVolumeWriter(write: hal, onIdle: { _, _ in })
        var volume: Float = 0
        var perEvent: [Double] = []
        for press in 0..<presses {
            let clock = ContinuousClock.now
            monitor.handleCore(
                event: .volumeUp(isRepeat: press > 0),
                deviceID: 1,
                tier: .hardware,
                deviceName: "Group",
                currentVolume: volume,
                currentMute: false,
                setVolume: { _, v in
                    volume = v   // the cache moves first, as DeviceVolumeMonitor does
                    hud.events.append("write")
                    for id in AudioDeviceID(1)...3 {
                        if blockingOnMain { _ = hal(id, v) } else { writer.enqueue(id, v) }
                    }
                },
                setMute: { _, _ in }
            )
            perEvent.append(Double((ContinuousClock.now - clock).components.attoseconds) / 1e15)
            try? await Task.sleep(for: .milliseconds(33))   // key-repeat cadence
        }
        try? await Task.sleep(for: .milliseconds(200))
        return (perEvent, hud, writes.withLock { $0 })
    }

    @Test("main-thread time per repeat: blocking writes vs the writer")
    func perEventMainThreadTime() async {
        let blocking = await runHeldKey(blockingOnMain: true, presses: 16)
        let queued = await runHeldKey(blockingOnMain: false, presses: 16)
        let blockingMedian = blocking.perEventMs.sorted()[8]
        let queuedMax = queued.perEventMs.max() ?? 0
        print("held-key bench: blocking median \(blockingMedian) ms/event (3 writes), queued max \(queuedMax) ms/event, HAL writes blocking=\(blocking.halWrites) queued=\(queued.halWrites)")
        #expect(blockingMedian > 15, "baseline: three blocking writes take ~20 ms per repeat, more than the 33 ms repeat gap allows once echoes are added")
        #expect(queuedMax < 2, "queued writes cost the key path \(queuedMax) ms")
        #expect(queued.halWrites <= blocking.halWrites)
    }

    @Test("the HUD is shown before the device write, with the requested value")
    func hudBeforeWrite() async {
        let run = await runHeldKey(blockingOnMain: false, presses: 4)
        #expect(run.hud.events.starts(with: ["hud", "write", "hud", "write"]))
        let step = run.hud.shows
        #expect(zip(step, step.dropFirst()).allSatisfy { $0 < $1 }, "every press moves the HUD value up: \(step)")
    }
}

// MARK: - HUD window

@Suite("HUD — repeats do not restart the window")
@MainActor
struct HUDRepeatTests {
    private func makeController() -> HUDWindowController {
        let settings = SettingsManager(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString))
        let hud = HUDWindowController(settingsManager: settings, mediaKeyStatus: MediaKeyStatus(), popupVisibility: PopupVisibilityService())
        hud.frameProvider = { NSRect(x: 0, y: 23, width: 1440, height: 877) }
        hud.isFullscreenProvider = { false }
        hud.hideDelayOverride = .seconds(30)
        return hud
    }

    @Test("repeats while visible neither re-frame nor re-run the grow-in")
    func repeatsKeepTheWindow() {
        let hud = makeController()
        hud.show(sliderFraction: 0.1, mute: false, deviceName: "X")
        #expect(hud.reframeCount == 0, "the first show runs the grow-in, not a re-frame")
        for step in 2...20 { hud.show(sliderFraction: Double(step) / 20, mute: false, deviceName: "X") }
        #expect(hud.reframeCount == 0)
        #expect(hud.showDidUpdatePanel)
        hud.shutdown()
    }

    @Test("a key during the fade-out brings the HUD back to its full width")
    func keyDuringFadeOutRestoresWidth() async {
        let hud = makeController()
        hud.show(sliderFraction: 0.3, mute: false, deviceName: "X")
        try? await Task.sleep(for: .milliseconds(600))   // grow-in done
        let full = hud.panelFrame
        hud.hide()                                        // fades out and closes in to 277/308
        try? await Task.sleep(for: .milliseconds(100))   // mid fade
        hud.show(sliderFraction: 0.35, mute: false, deviceName: "X")
        try? await Task.sleep(for: .milliseconds(600))   // the fade's own frame animation has run out
        #expect(hud.panelFrame == full, "frame \(String(describing: hud.panelFrame)) vs \(String(describing: full))")
        hud.shutdown()
    }

    @Test("a moved screen still re-frames the visible HUD")
    func movedFrameReframes() {
        let hud = makeController()
        hud.show(sliderFraction: 0.1, mute: false, deviceName: "X")
        hud.frameProvider = { NSRect(x: 0, y: 23, width: 1920, height: 1057) }
        hud.show(sliderFraction: 0.2, mute: false, deviceName: "X")
        #expect(hud.reframeCount == 1)
        hud.shutdown()
    }
}

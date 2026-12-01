// FineTuneTests/MediaKeyRoutingTests.swift
// BetterTune: media keys and the HUD control the group master while a group is engaged.

import Testing
import Foundation
import AudioToolbox
@testable import FineTune

@Suite("MediaKeyRouting — group vs device")
struct MediaKeyRoutingTests {

    private func group(_ name: String) -> OutputGroup {
        OutputGroup(name: name, members: [GroupMember(deviceUID: "a"), GroupMember(deviceUID: "b")])
    }

    @Test("Engaged group routes to the group with its name")
    func engagedGroup() {
        let g = group("Desk")
        #expect(MediaKeyRouting.target(isGroupEngaged: true, activeGroup: g) == .group(id: g.id, name: "Desk"))
    }

    @Test("No group routes to the device")
    func noGroup() {
        #expect(MediaKeyRouting.target(isGroupEngaged: false, activeGroup: nil) == .device)
        #expect(MediaKeyRouting.target(isGroupEngaged: true, activeGroup: nil) == .device)
    }

    @Test("Active but disengaged group leaves keys on the device")
    func disengagedGroup() {
        #expect(MediaKeyRouting.target(isGroupEngaged: false, activeGroup: group("Desk")) == .device)
    }

    @Test("Blank group name falls back to a readable title")
    func blankName() {
        let g = group("   ")
        #expect(MediaKeyRouting.target(isGroupEngaged: true, activeGroup: g)
                == .group(id: g.id, name: MediaKeyRouting.unnamedGroupTitle))
    }

    @Test("Group name is trimmed")
    func trimmedName() {
        let g = group("  Desk  ")
        #expect(MediaKeyRouting.target(isGroupEngaged: true, activeGroup: g) == .group(id: g.id, name: "Desk"))
    }

    @Test("Mute edge rules for slider writes")
    func muteChange() {
        #expect(MediaKeyRouting.muteChange(currentMute: true, sliderFraction: 0.4) == false)
        #expect(MediaKeyRouting.muteChange(currentMute: false, sliderFraction: 0) == true)
        #expect(MediaKeyRouting.muteChange(currentMute: false, sliderFraction: 0.001) == true)
        #expect(MediaKeyRouting.muteChange(currentMute: true, sliderFraction: 0) == nil)
        #expect(MediaKeyRouting.muteChange(currentMute: false, sliderFraction: 0.5) == nil)
    }
}

@Suite("MediaKeyMonitor — group master stepping")
@MainActor
struct MediaKeyGroupMasterTests {

    private func makeMonitor() -> (MediaKeyMonitor, HUDRecorder) {
        let settings = SettingsManager(
            directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        )
        let deviceMonitor = MockAudioDeviceMonitor()
        let engine = AudioEngine(
            permission: AudioRecordingPermission(),
            settingsManager: settings,
            autoEQProfileManager: AutoEQProfileManager(),
            deviceProvider: deviceMonitor,
            deviceVolumeMonitor: MockDeviceVolumeProviding(deviceMonitor: deviceMonitor),
            startMonitorsAutomatically: false
        )
        let hud = HUDRecorder()
        let monitor = MediaKeyMonitor(
            decoder: StubMediaKeyDecoder(),
            audioEngine: engine,
            settingsManager: settings,
            accessibility: MockAccessibilityTrustProviding(isTrusted: true),
            hudController: hud,
            popupVisibility: PopupVisibilityService(),
            mediaKeyStatus: MediaKeyStatus()
        )
        return (monitor, hud)
    }

    @Test("With no group, the target is the device")
    func defaultTargetIsDevice() {
        let (monitor, _) = makeMonitor()
        #expect(monitor.currentTarget() == .device)
    }

    @Test("Master volume-up from muted unmutes and steps the software slider")
    func masterVolumeUp() {
        let (monitor, hud) = makeMonitor()
        var volume: Float?
        var mute: Bool?
        monitor.handleCore(
            event: .volumeUp(isRepeat: false),
            deviceID: AudioDeviceID(kAudioObjectUnknown),
            tier: .software,
            deviceName: "Desk",
            currentVolume: 0.25,
            currentMute: true,
            setVolume: { _, v in volume = v },
            setMute: { _, m in mute = m }
        )
        let next = 0.5 + 1.0 / 16.0
        #expect(abs((volume ?? 0) - Float(next * next)) < 1e-5)
        #expect(mute == false)
        #expect(hud.last?.deviceName == "Desk")
        #expect(abs((hud.last?.fraction ?? 0) - next) < 1e-9)
    }

    @Test("Unmute from the key shows the restored level, not the pre-unmute 0%")
    func muteToggleUnmuteShowsRestoredLevel() {
        let (monitor, hud) = makeMonitor()
        var volume: Float = 0
        monitor.handleCore(
            event: .muteToggle,
            deviceID: 1,
            tier: .software,
            deviceName: "HDMI",
            currentVolume: 0,
            currentMute: true,
            setVolume: { _, _ in },
            setMute: { _, muted in if !muted { volume = 0.36 } },
            readVolume: { _ in volume }
        )
        #expect(hud.last?.mute == false)
        #expect(abs((hud.last?.fraction ?? 0) - 0.6) < 1e-5)
    }

    @Test("Master volume-down to silence mutes")
    func masterVolumeDownToSilence() {
        let (monitor, hud) = makeMonitor()
        var mute: Bool?
        monitor.handleCore(
            event: .volumeDown(isRepeat: false),
            deviceID: AudioDeviceID(kAudioObjectUnknown),
            tier: .software,
            deviceName: "Desk",
            currentVolume: 0,
            currentMute: false,
            setVolume: { _, _ in },
            setMute: { _, m in mute = m }
        )
        #expect(mute == true)
        #expect(hud.last?.mute == true)
    }
}

@MainActor
final class HUDRecorder: MediaKeyHUDPresenting {
    struct Call { let fraction: Double; let mute: Bool; let deviceName: String }
    private(set) var calls: [Call] = []
    var last: Call? { calls.last }
    func show(sliderFraction: Double, mute: Bool, deviceName: String) {
        calls.append(Call(fraction: sliderFraction, mute: mute, deviceName: deviceName))
    }
    func swallowObserved() {}
}

// FineTuneTests/HiddenAutomationTests.swift
// Hiding a device or group takes it out of priority automation (it keeps its stored place);
// a manual choice is still respected, and unhiding makes it eligible again.
import Testing
import AppKit
@testable import FineTune

@Suite("Hidden devices and groups in automation")
@MainActor
struct HiddenAutomationTests {
    @Test("a hidden high-priority device that connects is not switched to")
    func hiddenConnectNoSwitch() {
        let fix = GroupFixture(connected: [GroupFixture.speakers])
        fix.engine.applyPersistedSettings()
        fix.settings.setDevicePriorityOrder(["hp", "spk"])
        fix.settings.toggleOutputDeviceHidden(uid: "hp")
        fix.plug(GroupFixture.headphones)
        #expect(fix.volume.defaultDeviceUID == "spk")
        #expect(fix.settings.devicePriorityOrder == ["hp", "spk"])
    }

    @Test("the same device, not hidden, is switched to (control)")
    func visibleConnectSwitches() {
        let fix = GroupFixture(connected: [GroupFixture.speakers])
        fix.engine.applyPersistedSettings()
        fix.settings.setDevicePriorityOrder(["hp", "spk"])
        fix.plug(GroupFixture.headphones)
        #expect(fix.volume.defaultDeviceUID == "hp")
    }

    @Test("when the current output disconnects the fallback skips hidden devices")
    func fallbackSkipsHidden() {
        let fix = GroupFixture(connected: [GroupFixture.speakers, GroupFixture.headphones, GroupFixture.usb])
        fix.engine.applyPersistedSettings()
        fix.settings.setDevicePriorityOrder(["spk", "hp", "usb"])
        fix.settings.toggleOutputDeviceHidden(uid: "hp")
        fix.unplug(GroupFixture.speakers)
        #expect(fix.volume.defaultDeviceUID == "usb")
    }

    @Test("unhiding makes the device eligible again at its stored place")
    func unhideEligible() {
        let fix = GroupFixture(connected: [GroupFixture.speakers, GroupFixture.headphones, GroupFixture.usb])
        fix.engine.applyPersistedSettings()
        fix.settings.setDevicePriorityOrder(["spk", "hp", "usb"])
        fix.settings.toggleOutputDeviceHidden(uid: "hp")
        #expect(fix.settings.devicePriorityOrder == ["spk", "hp", "usb"])
        fix.settings.toggleOutputDeviceHidden(uid: "hp")
        fix.unplug(GroupFixture.speakers)
        #expect(fix.volume.defaultDeviceUID == "hp")
    }

    @Test("a manual choice of a hidden device is not reverted")
    func manualChoiceRespected() {
        let fix = GroupFixture(connected: [GroupFixture.speakers, GroupFixture.headphones])
        fix.engine.applyPersistedSettings()
        fix.settings.toggleOutputDeviceHidden(uid: "hp")
        #expect(fix.engine.setDefaultOutputDevice(11))
        #expect(fix.volume.defaultDeviceUID == "hp")
        // An unrelated device leaving does not move the user away.
        fix.unplug(GroupFixture.speakers)
        #expect(fix.volume.defaultDeviceUID == "hp")
    }

    @Test("a hidden group with auto-activate stays off; unhidden it turns on")
    func hiddenGroupStaysOff() {
        let fix = GroupFixture(connected: [GroupFixture.speakers])
        fix.engine.applyPersistedSettings()
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")])
        fix.settings.toggleOutputGroupHidden(group.id)
        fix.plug(GroupFixture.headphones)
        #expect(fix.engine.activeOutputGroup == nil)
        #expect(fix.engine.selectOutputGroup(group.id))   // by hand it still works
        #expect(fix.engine.activeOutputGroup?.id == group.id)
    }

    @Test("an unhidden group turns on when its members connect")
    func unhiddenGroupTurnsOn() {
        let fix = GroupFixture(connected: [GroupFixture.speakers])
        fix.engine.applyPersistedSettings()
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")])
        fix.settings.toggleOutputGroupHidden(group.id)
        fix.settings.toggleOutputGroupHidden(group.id)
        fix.plug(GroupFixture.headphones)
        #expect(fix.engine.activeOutputGroup?.id == group.id)
    }

    @Test("resolution leaves hidden devices out, keeps their order slot")
    func resolveSkipsHidden() {
        let fix = GroupFixture(connected: [GroupFixture.speakers, GroupFixture.headphones])
        fix.settings.setDevicePriorityOrder(["hp", "spk"])
        if case .device(let d)? = fix.engine.resolveOutputTarget() { #expect(d.uid == "hp") } else { Issue.record("expected hp") }
        fix.settings.toggleOutputDeviceHidden(uid: "hp")
        if case .device(let d)? = fix.engine.resolveOutputTarget() { #expect(d.uid == "spk") } else { Issue.record("expected spk") }
        #expect(fix.settings.devicePriorityOrder == ["hp", "spk"])
    }

    @Test("input side: the fallback after a disconnect skips hidden inputs")
    func hiddenInputSkipped() {
        let rig = AuditRig()
        let usb = AudioDevice(id: 20, uid: "in-usb", name: "USB", icon: nil, supportsAutoEQ: false)
        let hidden = AudioDevice(id: 21, uid: "in-hidden", name: "Hidden mic", icon: nil, supportsAutoEQ: false)
        let bt = AudioDevice(id: 22, uid: "in-bt", name: "AirPods", icon: nil, supportsAutoEQ: false)
        rig.monitor.inputDevices = [hidden, bt]
        rig.settings.appSettings.lockInputDevice = true
        rig.volume.defaultInputDeviceUID = "in-usb"
        rig.settings.setInputDevicePriorityOrder([usb.uid, hidden.uid, bt.uid])
        rig.settings.toggleInputDeviceHidden(uid: hidden.uid)
        rig.engine.runStartupSequence()

        rig.monitor.onInputDeviceDisconnected?("in-usb", "USB")

        #expect(rig.volume.setDefaultInputCalls == [bt.id])
        #expect(rig.settings.inputDevicePriorityOrder == [usb.uid, hidden.uid, bt.uid])
        rig.engine.stop()
    }
}

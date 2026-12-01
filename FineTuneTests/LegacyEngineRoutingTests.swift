// Routing and tap-guard regressions of the legacy engine, driven through fakes.

import Testing
import Foundation
@testable import FineTune

@Suite("Legacy engine — routing")
@MainActor
struct LegacyEngineRoutingTests {
    private func group(_ uids: String...) -> OutputGroup {
        OutputGroup(name: "Desk", members: uids.map { GroupMember(deviceUID: $0) })
    }

    @Test("set-device never creates a tap for an ignored app")
    func ignoredAppIsNotTapped() {
        let app = AuditRig.makeApp(900, bundle: "com.apple.logic10")
        let rig = AuditRig(apps: [app])
        rig.engine.ignoreApp(app)

        rig.engine.setDevice(for: app, deviceUID: "hp")

        #expect(rig.factoryUIDs.isEmpty)
    }

    @Test("choosing the group's clock device pulls a fanned-out tap back to that device alone")
    func clockDeviceChoiceLeavesGroup() async {
        let app = AuditRig.makeApp(901)
        let rig = AuditRig(apps: [app])
        rig.engine.applyPersistedSettings()
        let g = group("spk", "hp")
        rig.engine.saveOutputGroup(g)
        #expect(rig.engine.activateOutputGroup(g.id))
        #expect(await rig.settle { rig.tap(for: 901)?.currentDeviceUIDs == ["spk", "hp"] })

        rig.engine.setDevice(for: app, deviceUID: "spk")

        #expect(await rig.settle { rig.tap(for: 901)?.currentDeviceUIDs == ["spk"] })
        #expect(!rig.engine.isFollowingDefault(for: app))
    }

    @Test("a paused follow-default app's retained tap still follows a default change")
    func pausedAppTapFollowsDefault() async {
        let app = AuditRig.makeApp(902)
        let rig = AuditRig(apps: [app])
        rig.engine.applyPersistedSettings()
        #expect(rig.tap(for: 902)?.currentDeviceUIDs == ["spk"])
        rig.processes.activeApps = []

        rig.volume.defaultDeviceUID = "hp"
        rig.volume.defaultDeviceID = 11
        rig.volume.onDefaultDeviceChanged?("hp")

        #expect(await rig.settle { rig.tap(for: 902)?.currentDeviceUIDs == ["hp"] })
    }

    @Test("a multi-device app leaves follow-default and survives a default change")
    func multiAppIgnoresDefaultChange() async {
        let app = AuditRig.makeApp(903)
        let rig = AuditRig(devices: [AuditRig.spk, AuditRig.hp, AuditRig.usb], apps: [app])
        rig.engine.applyPersistedSettings()
        rig.engine.setDeviceSelectionMode(for: app, to: .multi)
        rig.engine.setSelectedDeviceUIDs(for: app, to: ["spk", "usb"])
        #expect(await rig.settle { rig.tap(for: 903)?.currentDeviceUIDs.count == 2 })
        let multi = rig.tap(for: 903)?.currentDeviceUIDs

        rig.volume.defaultDeviceUID = "hp"
        rig.volume.defaultDeviceID = 11
        rig.volume.onDefaultDeviceChanged?("hp")
        try? await Task.sleep(for: .milliseconds(50))

        #expect(!rig.engine.isFollowingDefault(for: app))
        #expect(rig.tap(for: 903)?.currentDeviceUIDs == multi)
    }

    @Test("a default that moved before the device list knew the device still routes follow-default apps")
    func defaultBeforeDeviceAdded() async {
        let app = AuditRig.makeApp(904)
        let rig = AuditRig(devices: [AuditRig.spk], apps: [app])
        rig.settings.setDevicePriorityOrder(["hp", "spk"])
        rig.engine.applyPersistedSettings()
        #expect(rig.tap(for: 904)?.currentDeviceUIDs == ["spk"])

        rig.volume.defaultDeviceUID = "hp"
        rig.volume.defaultDeviceID = 11
        rig.volume.onDefaultDeviceChanged?("hp")
        rig.monitor.addOutputDevice(AuditRig.hp)
        rig.monitor.onDeviceConnected?("hp", "Headphone Jack")

        #expect(await rig.settle { rig.tap(for: 904)?.currentDeviceUIDs == ["hp"] })
    }

    @Test("re-choosing the current default does not leave an echo that blocks the next real change")
    func unchangedDefaultRegistersNoEcho() async {
        let app = AuditRig.makeApp(905)
        let rig = AuditRig(apps: [app])
        rig.engine.applyPersistedSettings()

        _ = rig.engine.setDefaultOutputDevice(10)   // already the default
        rig.volume.defaultDeviceUID = "hp"
        rig.volume.defaultDeviceID = 11
        rig.volume.onDefaultDeviceChanged?("hp")

        #expect(await rig.settle { rig.tap(for: 905)?.currentDeviceUIDs == ["hp"] })
    }

    @Test("with the input lock off an input disconnect leaves the default input to macOS")
    func inputDisconnectLockOff() {
        let rig = AuditRig()
        let usb = AudioDevice(id: 20, uid: "in-usb", name: "USB", icon: nil, supportsAutoEQ: false)
        let bt = AudioDevice(id: 21, uid: "in-bt", name: "AirPods", icon: nil, supportsAutoEQ: false)
        rig.monitor.inputDevices = [bt]
        rig.volume.defaultInputDeviceUID = "in-usb"
        rig.settings.setInputDevicePriorityOrder([usb.uid, bt.uid])
        rig.engine.runStartupSequence()

        rig.monitor.onInputDeviceDisconnected?("in-usb", "USB")

        #expect(rig.volume.setDefaultInputCalls.isEmpty)
        rig.engine.stop()
    }
}

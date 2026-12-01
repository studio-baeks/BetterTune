// Device switches that overlap: the engine must compare requests with the switch already running.

import Testing
import Foundation
@testable import FineTune

@Suite("Legacy engine — switches in flight")
@MainActor
struct LegacyEngineInFlightTests {
    @Test("group on then off inside the switch window leaves the tap on the single device")
    func quickGroupToggle() async {
        let app = AuditRig.makeApp(910)
        let rig = AuditRig(apps: [app])
        rig.engine.applyPersistedSettings()
        let g = OutputGroup(name: "Desk", members: [GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")])
        rig.engine.saveOutputGroup(g)
        let tap = rig.tap(for: 910)!
        tap.holdSwitches = true

        #expect(rig.engine.activateOutputGroup(g.id))
        #expect(await rig.settle { tap.inFlightDeviceUIDs == ["spk", "hp"] })
        rig.engine.deactivateOutputGroup()
        #expect(await rig.settle { tap.updateCalls.count == 2 })
        tap.releaseHeld()
        try? await Task.sleep(for: .milliseconds(50))

        #expect(tap.updateCalls == [["spk", "hp"], ["spk"]])
        #expect(tap.currentDeviceUIDs == ["spk"])
    }

    @Test("unplugging the default device moves each tap once, with the dead-source flag")
    func disconnectSwitchesOnce() async {
        let app = AuditRig.makeApp(911)
        let rig = AuditRig(apps: [app])
        rig.settings.setDevicePriorityOrder(["spk", "hp"])
        rig.engine.applyPersistedSettings()
        let tap = rig.tap(for: 911)!
        tap.holdSwitches = true

        rig.monitor.removeOutputDevice(uid: "spk")
        rig.volume.defaultDeviceUID = "hp"
        rig.volume.defaultDeviceID = 11
        rig.monitor.onDeviceDisconnected?("spk", "Speakers")
        #expect(await rig.settle { tap.inFlightDeviceUIDs == ["hp"] })
        try? await Task.sleep(for: .milliseconds(50))
        tap.releaseHeld()
        try? await Task.sleep(for: .milliseconds(50))

        #expect(tap.updateCalls == [["hp"]])
        #expect(tap.deadFlags == [true])
    }
}

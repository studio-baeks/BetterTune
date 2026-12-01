// Launch sequence of the legacy engine: monitors, group restore, performance conditions before taps.

import Testing
import Foundation
@testable import FineTune

@Suite("Legacy engine — startup")
@MainActor
struct LegacyEngineStartupTests {
    @Test("startup sequence starts the health monitor and re-engages the saved group")
    func startupStartsMonitorsAndRestoresGroup() {
        let rig = AuditRig(defaultUID: "hp")
        let group = OutputGroup(name: "Desk", members: [GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")])
        rig.engine.saveOutputGroup(group)
        rig.settings.setActiveOutputGroupID(group.id)
        #expect(!rig.engine.isHealthMonitorRunning)

        rig.engine.runStartupSequence()

        #expect(rig.engine.isHealthMonitorRunning)
        #expect(rig.settings.activeOutputGroupID == group.id)
        #expect(rig.volume.defaultDeviceUID == "spk", "group clock becomes the default again")
        rig.engine.stop()
    }

    @Test("a device already held by a DAW is detected before our own taps can mask it")
    func deviceConditionEvaluatedBeforeTaps() {
        let app = AuditRig.makeApp(600)
        let rig = AuditRig(apps: [app])
        var s = rig.settings.appSettings
        s.performanceModeAutoDeviceUIDs = ["spk"]
        rig.settings.updateAppSettings(s)
        rig.source.runningDevices = [10]

        rig.engine.runStartupSequence()

        #expect(rig.engine.performanceState.isActive)
        #expect(rig.engine.performanceState.autoDeviceUIDs == ["spk"])
        #expect(!rig.factoryUIDs.contains { $0.contains("spk") })
        rig.engine.stop()
    }
}

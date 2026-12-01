// Performance-mode regressions of the legacy engine.

import Testing
import Foundation
@testable import FineTune

@Suite("Legacy engine — performance mode")
@MainActor
struct LegacyEnginePerformanceTests {
    @Test("toggling while a DAW holds the mode on does not latch manual mode")
    func toggleWhileAutoHeld() {
        let rig = AuditRig()
        var s = rig.settings.appSettings
        s.performanceModeAutoBundleIDs = ["com.daw"]
        rig.settings.appSettings = s
        rig.engine.performanceExitDelay = 0.05
        rig.source.bundles = ["com.daw"]
        rig.engine.performanceSettingsChanged()
        #expect(rig.engine.isPerformanceModeActive)
        #expect(!rig.engine.isPerformanceModeManual)

        rig.engine.togglePerformanceMode()
        #expect(!rig.engine.isPerformanceModeManual)

        rig.source.bundles = []
        rig.source.onChange?()
        rig.engine.performanceSettingsChanged()
        rig.scheduler.advance(by: 1)
        #expect(!rig.engine.isPerformanceModeActive)
    }

    @Test("unplugging a configured device re-evaluates the device condition")
    func disconnectClearsDeviceCondition() {
        let rig = AuditRig()
        var s = rig.settings.appSettings
        s.performanceModeAutoDeviceUIDs = ["hp"]
        rig.settings.appSettings = s
        rig.engine.performanceExitDelay = 0.05
        rig.source.runningDevices = [11]
        rig.engine.performanceSettingsChanged()
        #expect(rig.engine.isPerformanceModeActive)

        rig.monitor.removeOutputDevice(uid: "hp")
        rig.monitor.onDeviceDisconnected?("hp", "Headphone Jack")
        rig.scheduler.advance(by: 1)

        #expect(!rig.engine.isPerformanceModeActive)
    }

    @Test("plugging in a configured device that is already running elsewhere enters performance mode")
    func connectDetectsRunningDevice() {
        let rig = AuditRig(devices: [AuditRig.spk])
        var s = rig.settings.appSettings
        s.performanceModeAutoDeviceUIDs = ["hp"]
        rig.settings.appSettings = s
        rig.source.runningDevices = [11]
        rig.engine.performanceSettingsChanged()
        #expect(!rig.engine.isPerformanceModeActive)

        rig.monitor.addOutputDevice(AuditRig.hp)
        rig.monitor.onDeviceConnected?("hp", "Headphone Jack")

        #expect(rig.engine.isPerformanceModeActive)
    }
}

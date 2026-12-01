// Tap lifecycle regressions of the legacy engine: process lists, pid reuse, quit teardown,
// displaced apps and the alert fan-out.

import Testing
import Foundation
@testable import FineTune

@Suite("Legacy engine — tap lifecycle")
@MainActor
struct LegacyEngineLifecycleTests {
    @Test("a helper process that joins the app after the tap exists gets the tap rebuilt")
    func processListGrows() async {
        let rig = AuditRig(apps: [AuditRig.makeApp(920, processObjectIDs: [1])])
        rig.engine.applyPersistedSettings()
        #expect(rig.taps.count == 1)

        rig.processes.activeApps = [AuditRig.makeApp(920, processObjectIDs: [1, 2])]
        rig.engine.applyPersistedSettings()

        #expect(await rig.settle { rig.tap(for: 920)?.app.processObjectIDs == [1, 2] })
        #expect(rig.taps.count == 2)
        #expect(rig.taps.first?.invalidations == 1)
    }

    @Test("a pid reused by another app releases the old app's tap and taps the new one")
    func pidReuse() async {
        let rig = AuditRig(apps: [AuditRig.makeApp(921, bundle: "com.test.a")])
        rig.engine.applyPersistedSettings()
        #expect(rig.tap(for: 921)?.app.bundleID == "com.test.a")

        rig.processes.activeApps = [AuditRig.makeApp(921, bundle: "com.test.b")]
        rig.processes.onAppsChanged?(rig.processes.activeApps)

        #expect(await rig.settle { rig.tap(for: 921)?.app.bundleID == "com.test.b" })
        #expect(rig.taps.first?.invalidations == 1)
    }

    @Test("quitting tears every tap down synchronously")
    func shutdownBlocks() {
        let rig = AuditRig(apps: [AuditRig.makeApp(922), AuditRig.makeApp(923)])
        rig.engine.applyPersistedSettings()
        #expect(rig.taps.count == 2)

        rig.engine.shutdown()

        #expect(rig.taps.allSatisfy { $0.blockingInvalidations == 1 })
    }

    @Test("an app pinned to an unplugged device joins the current default, not the top priority")
    func displacedAppFollowsDefault() async {
        let app = AuditRig.makeApp(924)
        let rig = AuditRig(devices: [AuditRig.spk, AuditRig.hp, AuditRig.usb], defaultUID: "hp", apps: [app])
        rig.settings.setDevicePriorityOrder(["spk", "usb", "hp"])
        rig.engine.setDevice(for: app, deviceUID: "usb")
        #expect(rig.tap(for: 924)?.currentDeviceUIDs == ["usb"])

        rig.monitor.removeOutputDevice(uid: "usb")
        rig.monitor.onDeviceDisconnected?("usb", "USB DAC")

        #expect(await rig.settle { rig.tap(for: 924)?.currentDeviceUIDs == ["hp"] })
        #expect(rig.engine.getDeviceUID(for: app) == "hp")
    }
}

@Suite("Legacy engine — alerts and groups")
@MainActor
struct LegacyEngineAlertGroupTests {
    private func rigWithDaemon() -> (AuditRig, AudioApp) {
        let rig = AuditRig()
        let daemon = AudioApp.alertSource(pid: 777)
        rig.processes.alertApp = daemon
        rig.engine.applyPersistedSettings()
        return (rig, daemon)
    }

    @Test("an active group with system sounds on puts the alert tap on every member, even at x1")
    func alertsFanOut() async {
        let (rig, daemon) = rigWithDaemon()
        #expect(rig.taps.isEmpty)
        let g = OutputGroup(name: "Desk", members: [GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")], includeSystemSounds: true)
        rig.engine.saveOutputGroup(g)

        #expect(rig.engine.activateOutputGroup(g.id))

        #expect(await rig.settle { rig.engine.taps[daemon.id]?.currentDeviceUIDs == ["spk", "hp"] })
    }

    @Test("with system sounds off, or without a group, an untouched alert stays untapped")
    func alertsStayUntapped() async {
        let (rig, daemon) = rigWithDaemon()
        let g = OutputGroup(name: "Desk", members: [GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")], includeSystemSounds: false)
        rig.engine.saveOutputGroup(g)
        #expect(rig.engine.activateOutputGroup(g.id))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(rig.engine.taps[daemon.id] == nil)

        rig.engine.deactivateOutputGroup()
        #expect(rig.engine.taps[daemon.id] == nil)
    }
}

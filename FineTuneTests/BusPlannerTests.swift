// FineTuneTests/BusPlannerTests.swift
// BetterTune: BusPlanner scenarios from the design (sections 2.2, 3) and the user's setups.

import Testing
import Foundation
@testable import FineTune

@Suite("BusPlanner scenarios")
struct BusPlannerScenarioTests {
    typealias F = BusFixtures

    private func base(
        apps: [BusAppInput] = [],
        group: BusGroupInput? = nil,
        defaultUID: String? = "speakers",
        protected: Set<String> = ["umc"]
    ) -> BusPlannerInput {
        BusPlannerInput(
            devices: [F.speakers, F.jack, F.bluetooth, F.hdmi, F.umc],
            defaultOutputUID: defaultUID,
            activeGroup: group,
            apps: apps,
            protectedDevices: protected
        )
    }

    @Test("empty input with an eligible default yields one rest-only system bus")
    func restOnly() {
        let input = base()
        let r = BusPlanner.plan(input)
        #expect(r.plans.count == 1)
        let p = r.plans[0]
        #expect(p.role == .system)
        #expect(p.devices == [BusMintingAuthority.member(deviceUID: "speakers")!])
        #expect(p.taps.count == 1 && p.taps[0].isRest)
        #expect(p.taps[0].source == BusMintingAuthority.plannedCaptureSource("speakers")!)
        #expect(p.taps[0].excludedProcesses.isEmpty)
        assertInvariants(input, r)
    }

    @Test("no default output and no group yields no bus")
    func noDefault() {
        let input = base(apps: [F.app("a", pids: [1])], defaultUID: nil)
        let r = BusPlanner.plan(input)
        #expect(r.plans.isEmpty)
        #expect(r.dispositions[BusAppIdentity("a")] == .external(deviceUID: ""))
        assertInvariants(input, r)
    }

    @Test("speakers+jack group with AmpliTube on the UMC202HD")
    func guitarScenario() {
        let input = base(
            apps: [
                F.app("music", pids: [10, 11], playsTo: "speakers", configured: true),
                F.app("browser", pids: [20], playsTo: "speakers"),
                F.app("amplitube", pids: [30], playsTo: "umc", configured: true),
            ],
            group: BusGroupInput(memberUIDs: ["speakers", "jack"], clockUID: "speakers")
        )
        let r = BusPlanner.plan(input)
        #expect(r.plans.count == 1)
        let p = r.plans[0]
        #expect(p.key == F.key("speakers", "jack"))
        #expect(p.devices.map(\.rawValue) == ["speakers", "jack"])
        #expect(F.ids(r, p.key) == ["music"])
        #expect(r.dispositions[BusAppIdentity("browser")] == .rest(p.key))
        #expect(r.dispositions[BusAppIdentity("amplitube")] == .external(deviceUID: "umc"))
        // The UMC is touched nowhere: no member, no source, no pid.
        #expect(!r.allMembers.contains(BusMintingAuthority.member(deviceUID: "umc")!))
        #expect(r.allTaps.allSatisfy { $0.source.rawValue != "umc" })
        #expect(!r.allTaps.flatMap { $0.includedProcesses + $0.excludedProcesses }.contains(30))
        #expect(p.restTap?.excludedProcesses == [10, 11])
        assertInvariants(input, r)
    }

    @Test("guitar app set as direct is excluded from the rest tap but still never captured")
    func guitarDirect() {
        var input = base(apps: [F.app("amplitube", pids: [30], playsTo: "speakers", configured: true)])
        input.directApps = [BusAppIdentity("amplitube")]
        let r = BusPlanner.plan(input)
        #expect(r.dispositions[BusAppIdentity("amplitube")] == .direct)
        #expect(r.plans[0].restTap?.excludedProcesses == [30])
        #expect(r.plans[0].slotCount == 0)
        assertInvariants(input, r)
    }

    @Test("auto-direct behaves like a direct app")
    func autoDirect() {
        var input = base(apps: [F.app("daw", pids: [5, 6], playsTo: "speakers", configured: true)])
        input.autoDirectApps = [BusAppIdentity("daw")]
        let r = BusPlanner.plan(input)
        #expect(r.dispositions[BusAppIdentity("daw")] == .direct)
        #expect(r.plans[0].restTap?.excludedProcesses == [5, 6])
        assertInvariants(input, r)
    }

    @Test("explicit Bluetooth route builds its own bus with a source-scoped tap")
    func explicitBluetooth() {
        let input = base(apps: [
            F.app("podcast", pids: [40], route: .device("bt"), playsTo: "speakers"),
            F.app("music", pids: [10], playsTo: "speakers", configured: true),
        ])
        let r = BusPlanner.plan(input)
        #expect(r.plans.map(\.key) == [F.key("bt"), F.key("speakers")])
        let bt = r.plan(for: F.key("bt"))!
        #expect(bt.role == .explicit)
        let tap = bt.tap(for: BusAppIdentity("podcast"))!
        #expect(tap.source == BusMintingAuthority.plannedCaptureSource("speakers")!)
        #expect(tap.includedProcesses == [40])
        #expect(tap.driftCompensation)
        // The speakers rest tap leaves the explicit app alone; the music app keeps its slot there.
        let sys = r.plan(for: F.key("speakers"))!
        #expect(sys.restTap?.excludedProcesses == [10, 40])
        #expect(F.ids(r, sys.key) == ["music"])
        assertInvariants(input, r)
    }

    @Test("explicit route while already playing to the bus device is not drift compensated")
    func explicitAlreadyThere() {
        let input = base(apps: [F.app("podcast", pids: [40], route: .device("bt"), playsTo: "bt")])
        let r = BusPlanner.plan(input)
        let bt = r.plan(for: F.key("bt"))!
        #expect(bt.tap(for: BusAppIdentity("podcast"))?.driftCompensation == false)
        assertInvariants(input, r)
    }

    @Test("ad-hoc set: clock prefers the better transport, equal sets share one bus")
    func adHocSet() {
        let set: Set<String> = ["bt", "hdmi"]
        let input = base(apps: [
            F.app("a", pids: [1], route: .deviceSet(set), playsTo: "speakers"),
            F.app("b", pids: [2], route: .deviceSet(["hdmi", "bt"]), playsTo: "speakers"),
        ])
        let r = BusPlanner.plan(input)
        let adhoc = r.plan(for: F.key("bt", "hdmi"))!
        #expect(adhoc.devices.map(\.rawValue) == ["hdmi", "bt"], "hdmi outranks bluetooth as clock")
        #expect(F.ids(r, adhoc.key) == ["a", "b"])
        assertInvariants(input, r)
    }

    @Test("explicit set equal to the active group shares the system bus")
    func setEqualsGroup() {
        let input = base(
            apps: [F.app("a", pids: [1], route: .deviceSet(["jack", "speakers"]), playsTo: "speakers")],
            group: BusGroupInput(memberUIDs: ["speakers", "jack"])
        )
        let r = BusPlanner.plan(input)
        #expect(r.plans.count == 1)
        #expect(r.plans[0].role == .system)
        #expect(F.ids(r, r.plans[0].key) == ["a"])
        assertInvariants(input, r)
    }

    @Test("overlapping device sets are rejected with an error and the app plays raw")
    func overlapRejected() {
        let input = base(
            apps: [F.app("a", pids: [1], route: .device("jack"), playsTo: "speakers", configured: true)],
            group: BusGroupInput(memberUIDs: ["speakers", "jack"])
        )
        let r = BusPlanner.plan(input)
        #expect(r.plans.count == 1)
        #expect(r.dispositions[BusAppIdentity("a")] == .rejected)
        #expect(r.errors == [.overlappingDeviceSets(rejected: F.key("jack"), kept: F.key("jack", "speakers"), shared: ["jack"])])
        #expect(r.plans[0].restTap?.excludedProcesses == [1], "rejected app is not captured by the rest tap")
        assertInvariants(input, r)
    }

    @Test("two explicit sets that overlap: the lower key wins, the other is rejected")
    func explicitOverlap() {
        let input = base(apps: [
            F.app("x", pids: [1], route: .deviceSet(["bt", "hdmi"]), playsTo: "speakers"),
            F.app("y", pids: [2], route: .deviceSet(["hdmi", "jack"]), playsTo: "speakers"),
        ])
        let r = BusPlanner.plan(input)
        let winners = r.plans.filter { $0.role == .explicit }.map(\.key)
        #expect(winners == [F.key("bt", "hdmi")])
        #expect(r.dispositions[BusAppIdentity("y")] == .rejected)
        #expect(r.errors.count == 1)
        assertInvariants(input, r)
    }

    @Test("protected device in an explicit route is refused")
    func protectedRoute() {
        let input = base(apps: [F.app("a", pids: [1], route: .device("umc"), playsTo: "speakers")])
        let r = BusPlanner.plan(input)
        #expect(r.dispositions[BusAppIdentity("a")] == .rejected)
        #expect(r.errors == [.protectedDevice(uid: "umc", app: BusAppIdentity("a"))])
        assertInvariants(input, r)
    }

    @Test("protected group member is dropped, clock falls back")
    func protectedGroupMember() {
        let input = base(group: BusGroupInput(memberUIDs: ["umc", "speakers", "jack"], clockUID: "umc"))
        let r = BusPlanner.plan(input)
        #expect(r.plans.count == 1)
        #expect(r.plans[0].devices.map(\.rawValue) == ["speakers", "jack"])
        #expect(r.errors == [.protectedDevice(uid: "umc", app: nil)])
        assertInvariants(input, r)
    }

    @Test("protected default: follow-default apps are external and no bus exists")
    func protectedDefault() {
        let input = base(apps: [F.app("a", pids: [1], playsTo: "umc")], defaultUID: "umc")
        let r = BusPlanner.plan(input)
        #expect(r.plans.isEmpty)
        #expect(r.dispositions[BusAppIdentity("a")] == .external(deviceUID: "umc"))
        assertInvariants(input, r)
    }

    @Test("a device that is not a default candidate is never a capture source")
    func nonCandidateDefault() {
        var input = base(apps: [F.app("a", pids: [1], route: .device("bt"), playsTo: "hdmi")])
        input.devices.append(BusDeviceInfo(uid: "weird", transport: .other, isDefaultCandidate: false))
        input.defaultOutputUID = "weird"
        let r = BusPlanner.plan(input)
        #expect(r.dispositions[BusAppIdentity("a")] == .external(deviceUID: "hdmi"))
        #expect(r.plans.isEmpty)
        assertInvariants(input, r)
    }

    @Test("performance mode yields an empty plan and every app direct")
    func performanceMode() {
        var input = base(apps: [F.app("a", pids: [1], configured: true), F.app("b", pids: [2], route: .device("bt"))])
        input.performanceMode = true
        let r = BusPlanner.plan(input)
        #expect(r.plans.isEmpty)
        #expect(r.errors.isEmpty)
        #expect(r.dispositions.values.allSatisfy { $0 == .direct })
        assertInvariants(input, r)
    }

    @Test("listed-apps-only: no rest tap, unlisted apps untouched, empty bus dropped")
    func listedOnly() {
        var input = base(apps: [
            F.app("listed", pids: [1], playsTo: "speakers", listed: true),
            F.app("other", pids: [2], playsTo: "speakers", configured: true),
        ])
        input.listedAppsOnly = true
        let r = BusPlanner.plan(input)
        #expect(r.plans.count == 1)
        #expect(r.plans[0].slotMap.restTapIndex == nil)
        #expect(F.ids(r, r.plans[0].key) == ["listed"])
        #expect(r.dispositions[BusAppIdentity("other")] == .unlisted)
        #expect(r.allTaps.flatMap(\.includedProcesses) == [1])

        input.apps = [F.app("other", pids: [2], playsTo: "speakers", configured: true)]
        let empty = BusPlanner.plan(input)
        #expect(empty.plans.isEmpty)
        assertInvariants(input, empty)
        assertInvariants(input, r)
    }

    @Test("system sounds off puts daemons into the rest exclusion")
    func systemSoundsOff() {
        var input = base()
        input.includeSystemSounds = false
        let r = BusPlanner.plan(input)
        #expect(r.plans[0].restTap?.scope == .exclude([], excludesSystemDaemons: true))
        input.includeSystemSounds = true
        #expect(BusPlanner.plan(input).plans[0].restTap?.scope == .exclude([], excludesSystemDaemons: false))
    }

    @Test("apps with no process are dormant and take no slot")
    func dormant() {
        let input = base(apps: [F.app("a", pids: [], configured: true)])
        let r = BusPlanner.plan(input)
        #expect(r.dispositions[BusAppIdentity("a")] == .dormant)
        #expect(r.plans[0].slotCount == 0)
    }

    @Test("a pid claimed by a direct app is never tapped for another app")
    func sharedPidDirectWins() {
        var input = base(apps: [
            F.app("helper", pids: [7, 8], playsTo: "speakers", configured: true),
            F.app("daw", pids: [8], playsTo: "speakers"),
        ])
        input.directApps = [BusAppIdentity("daw")]
        let r = BusPlanner.plan(input)
        #expect(r.plans[0].tap(for: BusAppIdentity("helper"))?.includedProcesses == [7])
        #expect(r.plans[0].restTap?.excludedProcesses == [7, 8])
        assertInvariants(input, r)
    }

    @Test("duplicate identities merge into one app, a shared pid has one owner")
    func duplicates() {
        let input = base(apps: [
            F.app("a", pids: [1, 1, 2], playsTo: "speakers", configured: true),
            F.app("a", pids: [9], playsTo: "speakers", configured: true),
            F.app("b", pids: [2, 3], playsTo: "speakers", configured: true),
        ])
        let r = BusPlanner.plan(input)
        #expect(r.plans[0].tap(for: BusAppIdentity("a"))?.includedProcesses == [1, 2, 9])
        #expect(r.plans[0].tap(for: BusAppIdentity("b"))?.includedProcesses == [3])
        assertInvariants(input, r)
    }

    @Test("conflicting routes on duplicate identities resolve by sorted members, not set order")
    func duplicateRouteTieBreak() {
        // "bt" < "jack" once members are sorted; the winner must not depend on Set iteration order.
        let lo = F.app("a", pids: [1], route: .deviceSet(["speakers", "bt"]), configured: true)
        let hi = F.app("a", pids: [2], route: .deviceSet(["speakers", "jack"]), configured: true)
        // Default on HDMI so neither set overlaps the system bus (an overlap is rejected by I1).
        for order in [[lo, hi], [hi, lo]] {
            let r = BusPlanner.plan(base(apps: order, defaultUID: "hdmi"))
            #expect(r.dispositions[BusAppIdentity("a")] == .slot(F.key("bt", "speakers")))
        }
    }

    @Test("an unavailable route device falls back to following the default")
    func unavailableRouteDevice() {
        let input = base(apps: [F.app("a", pids: [1], route: .device("gone"), playsTo: "speakers", configured: true)])
        let r = BusPlanner.plan(input)
        #expect(r.dispositions[BusAppIdentity("a")] == .slot(F.key("speakers")))
        assertInvariants(input, r)
    }

    @Test("an empty device set follows the default")
    func emptySetRoute() {
        let input = base(apps: [F.app("a", pids: [1], route: .deviceSet([]), playsTo: "speakers", configured: true)])
        #expect(BusPlanner.plan(input).dispositions[BusAppIdentity("a")] == .slot(F.key("speakers")))
    }

    @Test("an app playing to a non-clock group member is slotted on that member with drift compensation")
    func playsToGroupMember() {
        let input = base(
            apps: [F.app("a", pids: [1], playsTo: "jack")],
            group: BusGroupInput(memberUIDs: ["speakers", "jack"], clockUID: "speakers")
        )
        let r = BusPlanner.plan(input)
        let tap = r.plans[0].tap(for: BusAppIdentity("a"))
        #expect(tap?.source == BusMintingAuthority.plannedCaptureSource("jack")!)
        #expect(tap?.driftCompensation == true)
        assertInvariants(input, r)
    }

    @Test("slot cap: forced apps first, extras overflow and stay in the rest tap")
    func slotCap() {
        var apps = (0..<40).map { F.app(String(format: "app%02d", $0), pids: [BusProcessID(100 + $0)], playsTo: "speakers", configured: true) }
        apps.append(F.app("routed", pids: [900], route: .device("bt"), playsTo: "speakers"))
        let input = base(apps: apps)
        let r = BusPlanner.plan(input)
        let sys = r.plan(for: F.key("speakers"))!
        #expect(sys.slotCount == BusPlanner.maxSlotsPerBus)
        #expect(r.errors == [.slotCapacityExceeded(bus: F.key("speakers"), dropped: 8)])
        let overflow = r.dispositions.filter { if case .overflow = $0.value { return true } else { return false } }
        #expect(overflow.count == 8)
        let restExcluded = Set(sys.restTap!.excludedProcesses)
        for (id, d) in overflow {
            guard let app = apps.first(where: { $0.identity == id }) else { continue }
            _ = d
            #expect(Set(app.processIDs).isDisjoint(with: restExcluded), "overflow app \(id) must stay in the rest tap")
        }
        #expect(r.plan(for: F.key("bt"))?.slotCount == 1)
        assertInvariants(input, r)
    }

    @Test("recent audio or configuration earns a slot; idle apps stay in the rest tap")
    func slotEligibility() {
        let input = base(apps: [
            F.app("cfg", pids: [1], playsTo: "speakers", configured: true),
            F.app("rec", pids: [2], playsTo: "speakers", recent: true),
            F.app("idle", pids: [3], playsTo: "speakers"),
        ])
        let r = BusPlanner.plan(input)
        #expect(F.ids(r, F.key("speakers")) == ["cfg", "rec"])
        #expect(r.dispositions[BusAppIdentity("idle")] == .rest(F.key("speakers")))
        #expect(r.plans[0].restTap?.excludedProcesses == [1, 2])
    }

    @Test("slot order is stable across plans and newcomers append")
    func slotStability() {
        var input = base(apps: [
            F.app("b", pids: [2], playsTo: "speakers", configured: true),
            F.app("d", pids: [4], playsTo: "speakers", configured: true),
        ])
        let first = BusPlanner.plan(input)
        input.apps.append(F.app("a", pids: [1], playsTo: "speakers", configured: true))
        input.apps.append(F.app("c", pids: [3], playsTo: "speakers", configured: true))
        let second = BusPlanner.plan(input, previous: first.plans)
        #expect(F.ids(second, F.key("speakers")) == ["b", "d", "a", "c"])
        input.apps.removeAll { $0.identity.rawValue == "b" }
        let third = BusPlanner.plan(input, previous: second.plans)
        #expect(F.ids(third, F.key("speakers")) == ["d", "a", "c"])
    }

    @Test("planning twice is identical and independent of app order")
    func deterministic() {
        var apps: [BusAppInput] = []
        for i in 0..<12 {
            let route: BusAppRoute = i % 4 == 0 ? .device("bt") : .followDefault
            let pid = BusProcessID(i + 1)
            apps.append(F.app("app\(i)", pids: [pid], route: route, playsTo: "speakers", configured: i % 2 == 0))
        }
        let a = BusPlanner.plan(base(apps: apps))
        let b = BusPlanner.plan(base(apps: apps.reversed()))
        #expect(a == b)
        #expect(a == BusPlanner.plan(base(apps: apps)))
    }

    @Test("unmatched device UID on previous plan is harmless")
    func previousUnrelated() {
        let first = BusPlanner.plan(base(apps: [F.app("a", pids: [1], playsTo: "speakers", configured: true)]))
        let r = BusPlanner.plan(base(apps: [F.app("a", pids: [1], playsTo: "bt", configured: true)], defaultUID: "bt"), previous: first.plans)
        #expect(r.plans.map(\.key) == [F.key("bt")])
    }
}

@Suite("BusPlanDiff")
struct BusPlanDiffTests {
    typealias F = BusFixtures

    private func input(_ apps: [BusAppInput], group: BusGroupInput? = nil, defaultUID: String = "speakers") -> BusPlannerInput {
        BusPlannerInput(
            devices: [F.speakers, F.jack, F.bluetooth, F.umc], defaultOutputUID: defaultUID,
            activeGroup: group, apps: apps, protectedDevices: ["umc"]
        )
    }

    @Test("identical plans diff to nothing")
    func identical() {
        let r = BusPlanner.plan(input([F.app("a", pids: [1], playsTo: "speakers", configured: true)]))
        let d = BusPlanDiff.between(r, r)
        #expect(d.isEmpty && !d.requiresHALWork)
        #expect(d.unchanged == r.plans.map(\.key))
    }

    @Test("a new process of a slotted app needs a new generation")
    func newProcess() {
        let a = BusPlanner.plan(input([F.app("a", pids: [1], playsTo: "speakers", configured: true)]))
        let b = BusPlanner.plan(input([F.app("a", pids: [1, 2], playsTo: "speakers", configured: true)]), previous: a.plans)
        let d = BusPlanDiff.between(a, b)
        #expect(d.newGeneration[F.key("speakers")] == [.tapProcessesChanged])
        #expect(d.requiresHALWork && d.added.isEmpty && d.removed.isEmpty)
    }

    @Test("a new idle app is absorbed by the rest tap: nothing changes")
    func idleAppAbsorbed() {
        let a = BusPlanner.plan(input([]))
        let b = BusPlanner.plan(input([F.app("idle", pids: [9], playsTo: "speakers")]), previous: a.plans)
        #expect(BusPlanDiff.between(a, b).isEmpty)
    }

    @Test("a new slotted app changes the tap list and the rest exclusion")
    func newSlot() {
        let a = BusPlanner.plan(input([]))
        let b = BusPlanner.plan(input([F.app("n", pids: [9], playsTo: "speakers", configured: true)]), previous: a.plans)
        let d = BusPlanDiff.between(a, b)
        #expect(d.newGeneration[F.key("speakers")]?.contains(.tapListChanged) == true)
        #expect(d.newGeneration[F.key("speakers")]?.contains(.tapProcessesChanged) == true)
    }

    @Test("renaming the identity that owns a tap is parameter-only")
    func relabel() {
        let a = BusPlanner.plan(input([F.app("old", pids: [1], playsTo: "speakers", configured: true)]))
        let b = BusPlanner.plan(input([F.app("new", pids: [1], playsTo: "speakers", configured: true)]))
        let d = BusPlanDiff.between(a, b)
        #expect(d.parameterOnly == [F.key("speakers")])
        #expect(!d.requiresHALWork && !d.isEmpty)
    }

    @Test("group change builds a new bus and retires the old one")
    func groupChange() {
        let a = BusPlanner.plan(input([]))
        let b = BusPlanner.plan(input([], group: BusGroupInput(memberUIDs: ["speakers", "jack"])), previous: a.plans)
        let d = BusPlanDiff.between(a, b)
        #expect(d.added == [F.key("jack", "speakers")])
        #expect(d.removed == [F.key("speakers")])
        #expect(d.rebuiltBuses == [F.key("jack", "speakers")])
    }

    @Test("clock change on the same device set needs a new generation")
    func clockChange() {
        let a = BusPlanner.plan(input([], group: BusGroupInput(memberUIDs: ["speakers", "jack"], clockUID: "speakers")))
        let b = BusPlanner.plan(input([], group: BusGroupInput(memberUIDs: ["speakers", "jack"], clockUID: "jack")))
        #expect(BusPlanDiff.between(a, b).newGeneration[F.key("jack", "speakers")] == [.clockChanged, .tapSourceChanged])
    }

    @Test("direct list edit changes only the rest exclusions of the touched bus")
    func directEdit() {
        let apps = [F.app("a", pids: [1], playsTo: "speakers")]
        let a = BusPlanner.plan(input(apps))
        var edited = input(apps)
        edited.directApps = [BusAppIdentity("a")]
        let b = BusPlanner.plan(edited, previous: a.plans)
        let d = BusPlanDiff.between(a, b)
        #expect(d.newGeneration[F.key("speakers")] == [.tapProcessesChanged])
    }

    @Test("performance mode removes every bus")
    func performance() {
        let a = BusPlanner.plan(input([F.app("a", pids: [1], playsTo: "speakers", configured: true)]))
        var p = input([F.app("a", pids: [1], playsTo: "speakers", configured: true)])
        p.performanceMode = true
        let d = BusPlanDiff.between(a, BusPlanner.plan(p))
        #expect(d.removed == [F.key("speakers")] && d.added.isEmpty)
    }
}

@Suite("SlotMap and containment types")
struct SlotMapTests {
    @Test("tap buffers trail the hardware input buffers")
    func trailing() {
        #expect(SlotMap.inputBufferIndex(tapIndex: 0, tapCount: 3, inputBufferCount: 5) == 2)
        #expect(SlotMap.inputBufferIndex(tapIndex: 2, tapCount: 3, inputBufferCount: 5) == 4)
        #expect(SlotMap.inputBufferIndex(tapIndex: 0, tapCount: 3, inputBufferCount: 3) == 0)
    }

    @Test("short buffer lists and bad indices map to nil, never out of range")
    func adversarial() {
        #expect(SlotMap.inputBufferIndex(tapIndex: 0, tapCount: 3, inputBufferCount: 2) == nil)
        #expect(SlotMap.inputBufferIndex(tapIndex: 3, tapCount: 3, inputBufferCount: 9) == nil)
        #expect(SlotMap.inputBufferIndex(tapIndex: -1, tapCount: 3, inputBufferCount: 9) == nil)
        #expect(SlotMap.inputBufferIndex(tapIndex: 0, tapCount: 0, inputBufferCount: 0) == nil)
        #expect(SlotMap.inputBufferIndex(tapIndex: 0, tapCount: 1, inputBufferCount: -4) == nil)
        #expect(SlotMap.empty.inputBufferIndex(forTapIndex: 0, inputBufferCount: 4) == nil)
    }

    @Test("lookup by identity")
    func lookup() {
        let m = SlotMap(entries: [.init(identity: BusAppIdentity("a"), tapIndex: 1)], restTapIndex: 0, tapCount: 2)
        #expect(m.tapIndex(of: BusAppIdentity("a")) == 1)
        #expect(m.tapIndex(of: BusAppIdentity("b")) == nil)
        #expect(m.inputBufferIndex(forTapIndex: 1, inputBufferCount: 4) == 3)
    }

    @Test("bus keys ignore order and duplicates")
    func busKey() {
        #expect(BusKey(members: ["b", "a", "b"]) == BusKey(members: ["a", "b"]))
        #expect(BusKey(members: ["a"]) < BusKey(members: ["a", "b"]))
        #expect(BusKey(members: ["a", "b"]).description == "a+b")
        #expect(BusKey(members: ["a", "c"]).intersects(BusKey(members: ["c", "d"])) == ["c"])
    }

    @Test("tap specs sort and dedupe process lists and always mute when tapped")
    func tapSpec() {
        let src = BusMintingAuthority.plannedCaptureSource("s")!
        let t = PlannedTap.app(processes: [3, 1, 3, 2], source: src, drift: false)
        #expect(t.includedProcesses == [1, 2, 3] && t.excludedProcesses.isEmpty && !t.isRest)
        #expect(t.mutesWhenTapped && t.streamIndex == 0)
        let r = PlannedTap.rest(excluding: [5, 4, 5], excludesSystemDaemons: false, source: src)
        #expect(r.excludedProcesses == [4, 5] && r.includedProcesses.isEmpty && r.isRest)
    }
}

// FineTuneTests/BusPlannerPropertyTests.swift
// BetterTune: randomized scenarios asserting invariants I1 to I6 of the mix bus design.

import Testing
import Foundation
@testable import FineTune

@Suite("BusPlanner properties")
struct BusPlannerPropertyTests {

    private static let deviceUIDs = ["speakers", "jack", "bt", "hdmi", "umc", "usb2", "airplay"]

    static func randomInput(_ rng: inout SplitMix64, uniquePids: Bool = true) -> BusPlannerInput {
        let transports = BusTransport.allCases
        var devices = deviceUIDs.map { BusDeviceInfo(uid: $0, transport: transports.randomElement(using: &rng)!, isDefaultCandidate: Int.random(in: 0..<8, using: &rng) != 0) }
        // Sometimes a device is missing.
        if Bool.random(using: &rng) { devices.remove(at: Int.random(in: 0..<devices.count, using: &rng)) }
        let universe = deviceUIDs + ["ghost"]
        func some(_ n: Int) -> [String] { (0..<n).map { _ in universe.randomElement(using: &rng)! } }

        var input = BusPlannerInput(devices: devices)
        input.defaultOutputUID = Int.random(in: 0..<10, using: &rng) == 0 ? nil : universe.randomElement(using: &rng)
        input.protectedDevices = Set(some(Int.random(in: 0...2, using: &rng)))
        if Int.random(in: 0..<3, using: &rng) == 0 {
            let members = some(Int.random(in: 1...4, using: &rng))
            input.activeGroup = BusGroupInput(memberUIDs: members, clockUID: Bool.random(using: &rng) ? members.randomElement(using: &rng) : nil)
        }
        input.performanceMode = Int.random(in: 0..<25, using: &rng) == 0
        input.listedAppsOnly = Int.random(in: 0..<6, using: &rng) == 0
        input.includeSystemSounds = Bool.random(using: &rng)

        let appCount = Int.random(in: 0...45, using: &rng)
        var nextPid: BusProcessID = 100
        var apps: [BusAppInput] = []
        for i in 0..<appCount {
            let pidCount = Int.random(in: 0...3, using: &rng)
            var pids: [BusProcessID] = []
            for _ in 0..<pidCount {
                if uniquePids { pids.append(nextPid); nextPid += 1 } else { pids.append(BusProcessID.random(in: 100..<130, using: &rng)) }
            }
            let route: BusAppRoute
            switch Int.random(in: 0..<6, using: &rng) {
            case 0: route = .device(universe.randomElement(using: &rng)!)
            case 1: route = .deviceSet(Set(some(Int.random(in: 0...3, using: &rng))))
            default: route = .followDefault
            }
            apps.append(BusAppInput(
                identity: BusAppIdentity("app\(i % max(1, appCount - 1))"),   // occasional duplicate identity
                processIDs: pids, route: route,
                playsToDeviceUID: Int.random(in: 0..<4, using: &rng) == 0 ? nil : universe.randomElement(using: &rng),
                isConfigured: Bool.random(using: &rng), hasRecentAudio: Bool.random(using: &rng), isListed: Bool.random(using: &rng)
            ))
        }
        input.apps = apps
        for a in apps {
            if Int.random(in: 0..<8, using: &rng) == 0 { input.directApps.insert(a.identity) }
            if Int.random(in: 0..<12, using: &rng) == 0 { input.autoDirectApps.insert(a.identity) }
        }
        return input
    }

    @Test("I1 to I5 hold over thousands of random scenarios (unique pids)")
    func invariants() {
        for seed in 0..<1500 {
            var rng = SplitMix64(seed: UInt64(seed))
            let input = Self.randomInput(&rng)
            let r = BusPlanner.plan(input)
            assertInvariants(input, r, "seed \(seed)")
        }
    }

    @Test("I2 and I3 hold when processes are shared between apps")
    func sharedProcesses() {
        for seed in 0..<500 {
            var rng = SplitMix64(seed: UInt64(seed) ^ 0xABCD)
            let input = Self.randomInput(&rng, uniquePids: false)
            let r = BusPlanner.plan(input)
            let direct = input.directApps.union(input.autoDirectApps)
            let included = r.allTaps.flatMap(\.includedProcesses)
            #expect(included.count == Set(included).count, "seed \(seed)")
            var directPids = Set<BusProcessID>()
            for a in input.apps where direct.contains(a.identity) { directPids.formUnion(a.processIDs) }
            if !input.performanceMode {
                #expect(directPids.isDisjoint(with: included), "seed \(seed)")
                for rest in r.allTaps.filter(\.isRest) {
                    #expect(directPids.isSubset(of: Set(rest.excludedProcesses)), "seed \(seed)")
                    #expect(Set(included).isSubset(of: Set(rest.excludedProcesses)), "seed \(seed)")
                }
            }
        }
    }

    @Test("planning is deterministic, order independent and idempotent with its own previous plan")
    func determinism() {
        for seed in 0..<150 {
            var rng = SplitMix64(seed: UInt64(seed) &+ 77)
            var input = Self.randomInput(&rng)
            // Dedupe identities so the shuffle cannot change which duplicate wins.
            var seen = Set<BusAppIdentity>()
            input.apps = input.apps.filter { seen.insert($0.identity).inserted }
            let r = BusPlanner.plan(input)
            #expect(r == BusPlanner.plan(input), "seed \(seed)")
            var shuffled = input
            shuffled.apps.shuffle(using: &rng)
            shuffled.devices.shuffle(using: &rng)
            #expect(r == BusPlanner.plan(shuffled), "shuffle seed \(seed)")
            let again = BusPlanner.plan(input, previous: r.plans)
            #expect(again == r, "idempotent seed \(seed)")
            #expect(BusPlanDiff.between(r, again).isEmpty)
        }
    }

    @Test("apps playing to a non-source, non-member device never appear in any tap")
    func externalNeverTapped() {
        for seed in 0..<250 {
            var rng = SplitMix64(seed: UInt64(seed) &+ 5_000)
            var input = Self.randomInput(&rng)
            input.performanceMode = false
            // Force one interface app onto a protected, non-member device.
            input.protectedDevices.insert("umc")
            input.devices.removeAll { $0.uid == "umc" }
            input.devices.append(BusDeviceInfo(uid: "umc", transport: .wired))
            input.directApps.remove(BusAppIdentity("guitar"))
            input.autoDirectApps.remove(BusAppIdentity("guitar"))
            input.apps.append(BusAppInput(identity: BusAppIdentity("guitar"), processIDs: [9001, 9002], playsToDeviceUID: "umc", isConfigured: true, hasRecentAudio: true, isListed: true))
            let r = BusPlanner.plan(input)
            let all = Set(r.allTaps.flatMap { $0.includedProcesses + $0.excludedProcesses })
            #expect(!all.contains(9001) && !all.contains(9002), "seed \(seed)")
            #expect(!r.allMembers.contains(BusMintingAuthority.member(deviceUID: "umc")!), "seed \(seed)")
            #expect(r.allTaps.allSatisfy { $0.source.rawValue != "umc" }, "seed \(seed)")
            #expect(r.dispositions[BusAppIdentity("guitar")] == .external(deviceUID: "umc"), "seed \(seed)")
        }
    }

    @Test("a diff against the previous random plan is consistent")
    func diffConsistency() {
        for seed in 0..<120 {
            var rng = SplitMix64(seed: UInt64(seed) &+ 9_999)
            var input = Self.randomInput(&rng)
            input.performanceMode = false
            let a = BusPlanner.plan(input)
            input.apps = input.apps.filter { _ in Int.random(in: 0..<5, using: &rng) != 0 }
            let b = BusPlanner.plan(input, previous: a.plans)
            let d = BusPlanDiff.between(a, b)
            let keysA = Set(a.plans.map(\.key)), keysB = Set(b.plans.map(\.key))
            #expect(Set(d.added) == keysB.subtracting(keysA), "seed \(seed)")
            #expect(Set(d.removed) == keysA.subtracting(keysB), "seed \(seed)")
            let common = keysA.intersection(keysB)
            let classified = Set(d.newGeneration.keys).union(d.parameterOnly).union(d.unchanged)
            #expect(classified == common, "seed \(seed)")
            #expect(Set(d.newGeneration.keys).isDisjoint(with: d.parameterOnly))
            for k in d.unchanged { #expect(a.plan(for: k) == b.plan(for: k)) }
            for k in d.newGeneration.keys { #expect(a.plan(for: k)?.structure != b.plan(for: k)?.structure) }
        }
    }
}

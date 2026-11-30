// FineTuneTests/BusPlannerTestSupport.swift
// BetterTune: shared fixtures and invariant checker for the BusPlanner tests.

import Testing
import Foundation
@testable import FineTune

struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

enum BusFixtures {
    static let speakers = BusDeviceInfo(uid: "speakers", transport: .builtIn)
    static let jack = BusDeviceInfo(uid: "jack", transport: .builtIn)
    static let bluetooth = BusDeviceInfo(uid: "bt", transport: .bluetooth)
    static let hdmi = BusDeviceInfo(uid: "hdmi", transport: .other)
    static let umc = BusDeviceInfo(uid: "umc", transport: .wired)

    static func app(
        _ name: String,
        pids: [BusProcessID],
        route: BusAppRoute = .followDefault,
        playsTo: String? = nil,
        configured: Bool = false,
        recent: Bool = false,
        listed: Bool = false
    ) -> BusAppInput {
        BusAppInput(
            identity: BusAppIdentity(name), processIDs: pids, route: route, playsToDeviceUID: playsTo,
            isConfigured: configured, hasRecentAudio: recent, isListed: listed
        )
    }

    static func key(_ uids: String...) -> BusKey { BusKey(members: uids) }

    static func ids(_ r: BusPlanResult, _ key: BusKey) -> [String] {
        r.plan(for: key)?.slotMap.entries.map(\.identity.rawValue) ?? []
    }
}

/// Asserts I1 to I5 and structural consistency of a result against its input.
func assertInvariants(_ input: BusPlannerInput, _ r: BusPlanResult, _ ctx: String = "", sourceLocation: SourceLocation = #_sourceLocation) {
    let v = invariantViolations(input, r)
    #expect(v.isEmpty, "\(ctx): \(v.prefix(5))", sourceLocation: sourceLocation)
}

/// Plain-Swift checker (no per-check macro cost, so thousands of scenarios stay cheap).
func invariantViolations(_ input: BusPlannerInput, _ r: BusPlanResult) -> [String] {
    var out: [String] = []
    func expect(_ ok: Bool, _ msg: @autoclosure () -> String = "") { if !ok { out.append(msg()) } }
    let known = Set(input.devices.map(\.uid))
    let defaultEligible: String? = input.defaultOutputUID.flatMap { uid in
        guard let d = input.devices.first(where: { $0.uid == uid }), d.isDefaultCandidate,
              !input.protectedDevices.contains(uid) else { return nil }
        return uid
    }
    let direct = input.directApps.union(input.autoDirectApps)

    if input.performanceMode {
        expect(r.plans.isEmpty, "performance mode must be empty")
        return out
    }

    // I1: disjoint device sets, no protected / unknown members.
    var allMembers: [String] = []
    for p in r.plans {
        expect(p.devices.map(\.rawValue).sorted() == p.key.members, "key matches devices")
        allMembers += p.devices.map(\.rawValue)
        expect(!p.devices.isEmpty)
    }
    expect(allMembers.count == Set(allMembers).count, "I1 disjoint")
    for m in allMembers {
        expect(known.contains(m), "member known")
        expect(!input.protectedDevices.contains(m), "no protected member")
    }
    expect(r.plans.map(\.key) == r.plans.map(\.key).sorted(), "plans sorted")

    // Direct pids (everything direct apps own, whoever else lists them).
    var directPids = Set<BusProcessID>()
    for a in input.apps where direct.contains(a.identity) { directPids.formUnion(a.processIDs) }

    var included: [BusProcessID] = []
    var slotted = Set<BusProcessID>()
    for p in r.plans {
        // Tap-list shape and slot map.
        expect(p.slotMap.tapCount == p.taps.count)
        expect(p.slotCount <= BusPlanner.maxSlotsPerBus, "slot cap")
        if let ri = p.slotMap.restTapIndex {
            expect(ri == 0 && p.taps[0].isRest)
            expect(!input.listedAppsOnly, "no rest tap in listed-only")
        } else {
            expect(p.taps.allSatisfy { !$0.isRest })
        }
        expect(p.taps.filter(\.isRest).count == (p.slotMap.restTapIndex == nil ? 0 : 1))
        expect(p.slotMap.entries.count + (p.slotMap.restTapIndex == nil ? 0 : 1) == p.taps.count)
        expect(Set(p.slotMap.entries.map(\.tapIndex)).count == p.slotMap.entries.count)
        for e in p.slotMap.entries {
            expect(e.tapIndex >= 0 && e.tapIndex < p.taps.count && !p.taps[e.tapIndex].isRest)
            expect(r.dispositions[e.identity] == .slot(p.key), "disposition matches slot")
        }
        for t in p.taps {
            // I5: every tap carries a source; it is a member of this bus or the eligible default.
            let src = t.source.rawValue
            expect(p.devices.contains { $0.rawValue == src } || src == defaultEligible, "source valid")
            expect(!input.protectedDevices.contains(src), "source not protected")
            expect(t.mutesWhenTapped)
            if t.isRest {
                expect(t.source.rawValue == p.clock.rawValue, "rest tap on the clock")
            } else {
                included += t.includedProcesses
                slotted.formUnion(t.includedProcesses)
                expect(!t.includedProcesses.isEmpty, "no empty app taps")
            }
        }
    }

    // I2: a process is in at most one include list.
    expect(included.count == Set(included).count, "I2 pid in at most one tap")
    // I3: direct pids never included.
    expect(directPids.isDisjoint(with: Set(included)), "I3 direct never included")
    // Every rest tap excludes every slotted and every direct pid.
    for p in r.plans {
        if let rest = p.restTap {
            let ex = Set(rest.excludedProcesses)
            expect(slotted.isSubset(of: ex), "rest excludes slotted")
            expect(directPids.isSubset(of: ex), "rest excludes direct")
            expect(rest.excludedProcesses == rest.excludedProcesses.sorted())
        }
    }

    // Dispositions: direct apps are direct; external apps are in no tap list at all.
    var owned = Set<BusProcessID>()
    for a in input.apps where direct.contains(a.identity) { owned.formUnion(a.processIDs) }
    for a in input.apps {
        let d = r.dispositions[a.identity]
        expect(d != nil, "every app has a disposition")
        if direct.contains(a.identity) { expect(d == .direct) }
        if case .external(let dev) = d {
            expect(!direct.contains(a.identity))
            _ = dev
            let all = Set(r.allTaps.flatMap { $0.includedProcesses + $0.excludedProcesses })
            expect(Set(a.processIDs).isDisjoint(with: all), "external pids absent from plan")
        }
        let isDuplicate = input.apps.filter { $0.identity == a.identity }.count > 1
        if !isDuplicate, case .slot(let k) = d, let plan = r.plan(for: k), let route = a.route.explicitDevices {
            let avail = route.filter(known.contains)
            expect(avail.isEmpty || Set(plan.key.members) == avail, "explicit app sits on its own set")
        }
        if case .rest = d {
            expect(!input.listedAppsOnly)
        }
    }

    // Idempotence under the diff.
    expect(BusPlanDiff.between(r, r).isEmpty, "self diff empty")
    return out
}

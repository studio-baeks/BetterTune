// FineTune/Audio/Bus/BusPlanner.swift
// BetterTune: pure desired-state -> BusPlan function (design sections 2.2, 2.3, 3).
//
// Invariants enforced here:
//  I1 a device belongs to at most one bus; equal sets share a bus; overlapping sets are rejected.
//  I2 a process is included by at most one tap; every rest tap excludes every slotted and direct process.
//  I3 direct apps are never included and always excluded from every rest tap.
//  I5 every PlannedTap is scoped to a CaptureSourceUID minted here.
// Protected devices never join a bus. Apps playing to a device that is neither the bus's
// source nor a member are `.external` and appear in no tap.
import Foundation

nonisolated enum BusPlanner {
    static let maxSlotsPerBus = 32

    private struct Builder {
        let key: BusKey
        let role: BusPlan.Role
        /// Clock first.
        let members: [String]
        var clock: String { members[0] }
        var candidates: [Candidate] = []
    }

    private struct Candidate {
        let app: BusAppInput
        let pids: [BusProcessID]
        let source: String
        let forced: Bool
    }

    /// One entry per identity, sorted. Duplicates merge: pids union, flags OR, and route and
    /// playsTo come from the entry that sorts first, so the result ignores input order.
    private static func mergedApps(_ apps: [BusAppInput]) -> [BusAppInput] {
        // Set iteration order is randomised per launch, so sort the members before comparing.
        func tie(_ a: BusAppInput) -> String {
            let route: String
            switch a.route {
            case .followDefault: route = "0"
            case .device(let uid): route = "1|\(uid)"
            case .deviceSet(let set): route = "2|" + set.sorted().joined(separator: "\u{1}")
            }
            return "\(route)|\(a.playsToDeviceUID ?? "")"
        }
        var byID: [BusAppIdentity: BusAppInput] = [:]
        for app in apps {
            guard var m = byID[app.identity] else { byID[app.identity] = app; continue }
            if tie(app) < tie(m) { m.route = app.route; m.playsToDeviceUID = app.playsToDeviceUID }
            m.processIDs += app.processIDs
            m.isConfigured = m.isConfigured || app.isConfigured
            m.hasRecentAudio = m.hasRecentAudio || app.hasRecentAudio
            m.isListed = m.isListed || app.isListed
            byID[app.identity] = m
        }
        return byID.values.sorted { $0.identity < $1.identity }
    }

    static func plan(_ input: BusPlannerInput, previous: [BusPlan] = []) -> BusPlanResult {
        var errors = Set<PlanError>()
        var dispositions: [BusAppIdentity: AppDisposition] = [:]

        // Deterministic app order, one entry per identity.
        let apps = mergedApps(input.apps)
        let directIdentities = input.directApps.union(input.autoDirectApps)

        if input.performanceMode {
            for app in apps { dispositions[app.identity] = .direct }
            return BusPlanResult(plans: [], dispositions: dispositions, errors: [])
        }

        // Process ownership: direct apps claim first, so a shared pid is never tapped.
        var claimed = Set<BusProcessID>()
        var pidsOf: [BusAppIdentity: [BusProcessID]] = [:]
        for pass in [true, false] {
            for app in apps where directIdentities.contains(app.identity) == pass {
                let pids = Array(Set(app.processIDs).subtracting(claimed)).sorted()
                claimed.formUnion(pids)
                pidsOf[app.identity] = pids
            }
        }
        var excluded = Set<BusProcessID>()
        for app in apps where directIdentities.contains(app.identity) {
            dispositions[app.identity] = .direct
            excluded.formUnion(pidsOf[app.identity] ?? [])
        }

        // Devices.
        var info: [String: BusDeviceInfo] = [:]
        for d in input.devices where info[d.uid] == nil { info[d.uid] = d }
        let protected = input.protectedDevices
        let defaultEligible: String? = input.defaultOutputUID.flatMap { uid in
            guard let d = info[uid], d.isDefaultCandidate, !protected.contains(uid) else { return nil }
            return uid
        }
        func bestClock(_ uids: [String]) -> String {
            // Best transport wins; ties keep the caller's order (group order, or sorted for sets).
            uids.enumerated().min { a, b in
                let ra = info[a.element]?.transport.rawValue ?? Int.max
                let rb = info[b.element]?.transport.rawValue ?? Int.max
                return ra != rb ? ra < rb : a.offset < b.offset
            }!.element
        }
        func clockFirst(_ uids: [String], clock: String) -> [String] { [clock] + uids.filter { $0 != clock } }

        // System bus: active group, else the default output.
        var builders: [BusKey: Builder] = [:]
        var systemKey: BusKey?
        if let group = input.activeGroup {
            var members: [String] = []
            for uid in group.memberUIDs where info[uid] != nil && !members.contains(uid) {
                if protected.contains(uid) {
                    errors.insert(.protectedDevice(uid: uid, app: nil))
                } else {
                    members.append(uid)
                }
            }
            if !members.isEmpty {
                let clock = group.clockUID.flatMap { members.contains($0) ? $0 : nil } ?? bestClock(members)
                let b = Builder(key: BusKey(members: members), role: .system, members: clockFirst(members, clock: clock))
                builders[b.key] = b
                systemKey = b.key
            }
        }
        if systemKey == nil, let d = defaultEligible {
            let b = Builder(key: BusKey(members: [d]), role: .system, members: [d])
            builders[b.key] = b
            systemKey = b.key
        }

        // Explicit routes: distinct device sets, accepted in key order.
        var explicitSet: [BusAppIdentity: BusKey] = [:]
        var distinct = Set<BusKey>()
        for app in apps where directIdentities.contains(app.identity) == false {
            guard let wanted = app.route.explicitDevices else { continue }
            let available = wanted.filter { info[$0] != nil }.sorted()
            guard !available.isEmpty else { continue }  // all devices gone: follow default
            if let p = available.first(where: protected.contains) {
                errors.insert(.protectedDevice(uid: p, app: app.identity))
                dispositions[app.identity] = .rejected
                excluded.formUnion(pidsOf[app.identity] ?? [])
                continue
            }
            let key = BusKey(members: available)
            explicitSet[app.identity] = key
            distinct.insert(key)
        }
        var rejectedKeys = Set<BusKey>()
        for key in distinct.sorted() where builders[key] == nil {
            if let other = builders.values.sorted(by: { $0.key < $1.key }).first(where: { !$0.key.intersects(key).isEmpty }) {
                errors.insert(.overlappingDeviceSets(rejected: key, kept: other.key, shared: other.key.intersects(key)))
                rejectedKeys.insert(key)
                continue
            }
            let clock = bestClock(key.members)
            builders[key] = Builder(key: key, role: .explicit, members: clockFirst(key.members, clock: clock))
        }

        // Classify apps.
        let previousOrder = Dictionary(
            previous.map { plan in (plan.key, plan.slotMap.entries.map(\.identity)) },
            uniquingKeysWith: { a, _ in a }
        )
        for app in apps where dispositions[app.identity] == nil {
            let pids = pidsOf[app.identity] ?? []
            if let key = explicitSet[app.identity], rejectedKeys.contains(key) {
                dispositions[app.identity] = .rejected
                excluded.formUnion(pids)
                continue
            }
            if pids.isEmpty { dispositions[app.identity] = .dormant; continue }
            let targetKey = explicitSet[app.identity] ?? systemKey
            guard let key = targetKey, var builder = builders[key] else {
                // Follow-default with no eligible system bus (default protected or unknown).
                dispositions[app.identity] = .external(deviceUID: app.playsToDeviceUID ?? input.defaultOutputUID ?? "")
                continue
            }
            let source: String
            if let p = app.playsToDeviceUID {
                guard builder.members.contains(p) || p == defaultEligible else {
                    dispositions[app.identity] = .external(deviceUID: p)
                    continue
                }
                source = p
            } else if builder.role == .system {
                source = builder.clock
            } else {
                source = defaultEligible ?? builder.clock
            }
            let forced = explicitSet[app.identity] != nil || source != builder.clock
            builder.candidates.append(Candidate(app: app, pids: pids, source: source, forced: forced))
            builders[key] = builder
        }

        // Slot selection per bus.
        var chosenByBus: [BusKey: [Candidate]] = [:]
        for key in builders.keys.sorted() {
            let builder = builders[key]!
            let prev = previousOrder[key] ?? []
            let prevIndex = Dictionary(uniqueKeysWithValues: prev.enumerated().map { ($1, $0) })
            var eligible: [Candidate] = []
            for c in builder.candidates {
                let wants = c.forced || (input.listedAppsOnly ? c.app.isListed : (c.app.isConfigured || c.app.hasRecentAudio))
                if wants {
                    eligible.append(c)
                } else {
                    dispositions[c.app.identity] = input.listedAppsOnly ? .unlisted : .rest(key)
                }
            }
            // Capacity: keep forced, then previously slotted, then configured, then recent, then identity.
            let ranked = eligible.sorted { a, b in
                if a.forced != b.forced { return a.forced }
                let pa = prevIndex[a.app.identity] != nil, pb = prevIndex[b.app.identity] != nil
                if pa != pb { return pa }
                if a.app.isConfigured != b.app.isConfigured { return a.app.isConfigured }
                if a.app.hasRecentAudio != b.app.hasRecentAudio { return a.app.hasRecentAudio }
                return a.app.identity < b.app.identity
            }
            let kept = Array(ranked.prefix(maxSlotsPerBus))
            let dropped = ranked.dropFirst(maxSlotsPerBus)
            if !dropped.isEmpty {
                errors.insert(.slotCapacityExceeded(bus: key, dropped: dropped.count))
                // Design section 9: extras stay in the rest tap, so their pids are not excluded.
                for c in dropped { dispositions[c.app.identity] = .overflow(key) }
            }
            // Stable order: previous positions first, newcomers by identity.
            let ordered = kept.sorted { a, b in
                let ia = prevIndex[a.app.identity], ib = prevIndex[b.app.identity]
                switch (ia, ib) {
                case let (x?, y?): return x < y
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): return a.app.identity < b.app.identity
                }
            }
            for c in ordered {
                dispositions[c.app.identity] = .slot(key)
                excluded.formUnion(c.pids)
            }
            chosenByBus[key] = ordered
        }

        // Build plans.
        let restEnabled = !input.listedAppsOnly
        let excludedList = excluded.sorted()
        var plans: [BusPlan] = []
        for key in builders.keys.sorted() {
            let builder = builders[key]!
            let slots = chosenByBus[key] ?? []
            if slots.isEmpty && (!restEnabled || builder.role == .explicit) { continue }
            var taps: [PlannedTap] = []
            var entries: [SlotMap.Entry] = []
            var restIndex: Int?
            if restEnabled {
                restIndex = 0
                taps.append(.rest(
                    excluding: excludedList,
                    excludesSystemDaemons: !input.includeSystemSounds,
                    source: BusMintingAuthority.plannedCaptureSource(builder.clock)!
                ))
            }
            for c in slots {
                entries.append(SlotMap.Entry(identity: c.app.identity, tapIndex: taps.count))
                taps.append(.app(
                    processes: c.pids,
                    source: BusMintingAuthority.plannedCaptureSource(c.source)!,
                    drift: c.source != builder.clock
                ))
            }
            plans.append(BusPlan(
                key: key,
                role: builder.role,
                devices: builder.members.map { BusMintingAuthority.member(deviceUID: $0)! },
                taps: taps,
                slotMap: SlotMap(entries: entries, restTapIndex: restIndex, tapCount: taps.count)
            ))
        }

        // Apps pointing at a bus that was dropped for having no slots keep a consistent disposition.
        let planKeys = Set(plans.map(\.key))
        for (id, d) in dispositions {
            switch d {
            case .rest(let k) where !planKeys.contains(k): dispositions[id] = .unlisted
            case .slot(let k) where !planKeys.contains(k): dispositions[id] = .unlisted
            default: break
            }
        }

        return BusPlanResult(
            plans: plans,
            dispositions: dispositions,
            errors: errors.sorted { $0.description < $1.description }
        )
    }
}

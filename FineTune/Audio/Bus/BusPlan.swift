// FineTune/Audio/Bus/BusPlan.swift
// BetterTune: output of BusPlanner (design sections 2.2, 3).
import Foundation

/// A bus is identified by its device set (equal sets share a bus, I1).
nonisolated struct BusKey: Hashable, Comparable, Sendable, CustomStringConvertible {
    /// Sorted, unique device UIDs.
    let members: [String]

    init(members: some Sequence<String>) {
        self.members = Array(Set(members)).sorted()
    }

    static func < (l: Self, r: Self) -> Bool { l.members.lexicographicallyPrecedes(r.members) }
    var description: String { members.joined(separator: "+") }
    func intersects(_ other: BusKey) -> [String] { Array(Set(members).intersection(other.members)).sorted() }
}

nonisolated struct BusPlan: Hashable, Sendable {
    nonisolated enum Role: Hashable, Sendable {
        /// Follows the default output (or the active group).
        case system
        /// Built for an explicit app route.
        case explicit
    }

    let key: BusKey
    let role: Role
    /// Sub-devices, clock first.
    let devices: [BusMemberUID]
    /// Tap list: the rest tap first (when present), then one tap per app slot.
    let taps: [PlannedTap]
    let slotMap: SlotMap

    var clock: BusMemberUID { devices[0] }
    var restTap: PlannedTap? { slotMap.restTapIndex.map { taps[$0] } }
    var slotCount: Int { slotMap.entries.count }

    func tap(for identity: BusAppIdentity) -> PlannedTap? {
        slotMap.tapIndex(of: identity).map { taps[$0] }
    }

    /// Everything that forces a new generation when it changes (design 7.1).
    var structure: Structure { Structure(devices: devices, taps: taps) }

    nonisolated struct Structure: Hashable, Sendable {
        let devices: [BusMemberUID]
        let taps: [PlannedTap]
    }
}

/// What the planner decided for one app.
nonisolated enum AppDisposition: Hashable, Sendable {
    /// Own tap in this bus.
    case slot(BusKey)
    /// Captured by this bus's rest tap.
    case rest(BusKey)
    /// Direct (user list, auto-direct or performance mode): never tapped, excluded from every rest tap.
    case direct
    /// Plays to a device that is neither a capture source nor a bus member: never tapped.
    case external(deviceUID: String)
    /// Route could not be honoured (overlapping set, protected device): plays raw and is excluded from rest taps.
    case rejected
    /// No running process.
    case dormant
    /// Listed-apps-only mode and the app is not listed: plays raw.
    case unlisted
    /// More eligible apps than slots: plays raw (excluded from rest taps).
    case overflow(BusKey)
}

nonisolated enum PlanError: Hashable, Sendable, CustomStringConvertible {
    /// I1: two different device sets share devices. `rejected` lost.
    case overlappingDeviceSets(rejected: BusKey, kept: BusKey, shared: [String])
    /// A protected device was asked to join a bus.
    case protectedDevice(uid: String, app: BusAppIdentity?)
    /// More slots wanted than `BusPlanner.maxSlotsPerBus`.
    case slotCapacityExceeded(bus: BusKey, dropped: Int)

    var description: String {
        switch self {
        case .overlappingDeviceSets(let r, let k, let s):
            return "overlap rejected=\(r) kept=\(k) shared=\(s.joined(separator: ","))"
        case .protectedDevice(let uid, let app):
            return "protected \(uid) app=\(app?.rawValue ?? "-")"
        case .slotCapacityExceeded(let bus, let dropped):
            return "slots \(bus) dropped=\(dropped)"
        }
    }
}

nonisolated struct BusPlanResult: Hashable, Sendable {
    /// Sorted by key.
    let plans: [BusPlan]
    let dispositions: [BusAppIdentity: AppDisposition]
    /// Sorted by description.
    let errors: [PlanError]

    static let empty = BusPlanResult(plans: [], dispositions: [:], errors: [])

    func plan(for key: BusKey) -> BusPlan? { plans.first { $0.key == key } }

    /// Every tap of every plan.
    var allTaps: [PlannedTap] { plans.flatMap(\.taps) }

    /// Every device that belongs to some bus.
    var allMembers: Set<BusMemberUID> { Set(plans.flatMap(\.devices)) }
}

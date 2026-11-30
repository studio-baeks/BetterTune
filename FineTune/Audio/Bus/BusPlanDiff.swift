// FineTune/Audio/Bus/BusPlanDiff.swift
// BetterTune: which buses need a new generation and which changes are parameter-only (design 7.1).
import Foundation

nonisolated struct BusPlanDiff: Hashable, Sendable {
    nonisolated enum Reason: Hashable, Sendable {
        case clockChanged
        case tapListChanged
        case tapProcessesChanged
        case tapSourceChanged
    }

    /// Buses to build from scratch.
    let added: [BusKey]
    /// Buses to retire (after the replacements switch, make-before-break).
    let removed: [BusKey]
    /// Buses whose tap set changed: build generation g+1 and switch.
    let newGeneration: [BusKey: Set<Reason>]
    /// Same taps and devices, only the app-to-slot binding changed: no HAL work.
    let parameterOnly: [BusKey]
    let unchanged: [BusKey]

    var isEmpty: Bool { added.isEmpty && removed.isEmpty && newGeneration.isEmpty && parameterOnly.isEmpty }
    /// True when anything has to touch the HAL.
    var requiresHALWork: Bool { !added.isEmpty || !removed.isEmpty || !newGeneration.isEmpty }
    /// Buses whose generation must change (new or replaced), sorted.
    var rebuiltBuses: [BusKey] { (added + newGeneration.keys).sorted() }

    static func between(_ old: [BusPlan], _ new: [BusPlan]) -> BusPlanDiff {
        let oldByKey = Dictionary(old.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        let newByKey = Dictionary(new.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        var gen: [BusKey: Set<Reason>] = [:]
        var paramOnly: [BusKey] = []
        var same: [BusKey] = []
        for key in newByKey.keys.sorted() {
            guard let o = oldByKey[key], let n = newByKey[key] else { continue }
            if o.structure == n.structure {
                if o.slotMap != n.slotMap { paramOnly.append(key) } else { same.append(key) }
                continue
            }
            var reasons = Set<Reason>()
            if o.clock != n.clock || o.devices != n.devices { reasons.insert(.clockChanged) }
            if o.taps.count != n.taps.count { reasons.insert(.tapListChanged) }
            for (ot, nt) in zip(o.taps, n.taps) where ot != nt {
                if ot.source != nt.source || ot.driftCompensation != nt.driftCompensation {
                    reasons.insert(.tapSourceChanged)
                }
                if ot.scope != nt.scope { reasons.insert(.tapProcessesChanged) }
            }
            if reasons.isEmpty { reasons.insert(.tapListChanged) }
            gen[key] = reasons
        }
        return BusPlanDiff(
            added: newByKey.keys.filter { oldByKey[$0] == nil }.sorted(),
            removed: oldByKey.keys.filter { newByKey[$0] == nil }.sorted(),
            newGeneration: gen,
            parameterOnly: paramOnly,
            unchanged: same
        )
    }

    static func between(_ old: BusPlanResult, _ new: BusPlanResult) -> BusPlanDiff {
        between(old.plans, new.plans)
    }
}

// FineTune/Audio/Bus/BusDegradation.swift
// BetterTune: the degradation ladder of one bus (design 10.4).
import Foundation

/// ```
/// L0 healthy
/// L1 rebuild the same plan (a new generation recovers HAL-side corruption)
/// L2 reduced plan: only the clock device
/// L3 bus without AU chains
/// L4 legacy per-app engine for this bus's apps (the owner switches engines)
/// L5 direct: no taps, raw audio
/// ```
/// The controller moves one bus one level at a time, after its build attempts at the current
/// level failed (backoff between attempts), or when a generation froze twice in a minute.
nonisolated enum BusLevel: Int, Comparable, Sendable, CustomStringConvertible {
    case healthy, rebuild, reduced, withoutAU, legacy, direct

    static func < (l: Self, r: Self) -> Bool { l.rawValue < r.rawValue }
    var next: BusLevel { BusLevel(rawValue: min(rawValue + 1, Self.direct.rawValue)) ?? .direct }
    /// True while the bus engine itself still carries the audio.
    var isBusLevel: Bool { self < .legacy }
    var description: String { "L\(rawValue)" }
}

extension BusPlan {
    /// The plan to build at `level`. From L2 on, a multi-device bus keeps only its clock
    /// device (the member most likely to fail is not the clock: the bus keeps playing there).
    func degraded(to level: BusLevel) -> BusPlan {
        guard level >= .reduced, devices.count > 1 else { return self }
        return BusPlan(key: key, role: role, devices: [devices[0]], taps: taps, slotMap: slotMap)
    }

    /// True when `other` can replace this plan on the same live generation: same devices and
    /// taps (nothing for the HAL to change) and the same tap positions for the slots. The
    /// identities may differ: `BusCore.relabel` rebinds them.
    func canAdopt(_ other: BusPlan) -> Bool {
        guard key == other.key, structure == other.structure,
              slotMap.restTapIndex == other.slotMap.restTapIndex, slotMap.tapCount == other.slotMap.tapCount,
              slotMap.entries.count == other.slotMap.entries.count else { return false }
        return Set(slotMap.entries.map(\.tapIndex)) == Set(other.slotMap.entries.map(\.tapIndex))
    }
}

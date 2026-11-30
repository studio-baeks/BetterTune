// FineTune/Audio/Bus/BusIdentifiers.swift
// BetterTune: containment identifiers for the mix bus (design section 2.3).
//
// TODO(merge): the HAL track creates FineTune/Audio/HAL/BusIdentifiers.swift with these
// same names. When both land, keep the HAL one and delete this file; `minted:` is the only
// initialiser the planner and its tests rely on.
import Foundation

/// A device that is a sub-device of a bus. Only `BusPlanner` mints these, so a HAL write
/// method that takes a `BusMemberUID` cannot be pointed at a device outside every bus.
nonisolated struct BusMemberUID: Hashable, Comparable, Sendable, CustomStringConvertible {
    let rawValue: String
    /// Planner-only. Do not call outside `BusPlanner` and its tests.
    init(minted rawValue: String) { self.rawValue = rawValue }
    static func < (l: Self, r: Self) -> Bool { l.rawValue < r.rawValue }
    var description: String { rawValue }
}

/// The device whose output stream a tap is scoped to. There is no way to build a tap
/// without one (invariant I5). Only `BusPlanner` mints these.
nonisolated struct CaptureSourceUID: Hashable, Comparable, Sendable, CustomStringConvertible {
    let rawValue: String
    /// Planner-only. Do not call outside `BusPlanner` and its tests.
    init(minted rawValue: String) { self.rawValue = rawValue }
    static func < (l: Self, r: Self) -> Bool { l.rawValue < r.rawValue }
    var description: String { rawValue }
}

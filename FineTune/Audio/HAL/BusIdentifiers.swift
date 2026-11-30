// FineTune/Audio/HAL/BusIdentifiers.swift
// Containment types for the mix-bus engine (design §2.3, invariants I1/I4/I5).
import Foundation

/// A device UID that belongs to a live bus. Every `AudioHAL` method that writes to a
/// hardware device, or builds an aggregate out of devices, takes this type and never a raw
/// `String`, so "write to a device that is not part of a bus" does not compile.
///
/// The initializer is `fileprivate`: the only way to obtain a value is
/// `BusMintingAuthority`, below. That function is called by `BusPlanner` and nowhere else
/// (see its documentation).
nonisolated struct BusMemberUID: Hashable, Comparable, Sendable, CustomStringConvertible {
    let rawValue: String
    fileprivate init(_ rawValue: String) { self.rawValue = rawValue }
    var description: String { rawValue }
}

/// The device whose output stream a tap is scoped to. A tap only reads that stream, so it
/// never writes a device property, but the scope still decides what audio is captured and
/// muted, so it is minted under the same authority (design §2.3).
nonisolated struct CaptureSourceUID: Hashable, Comparable, Sendable, CustomStringConvertible {
    let rawValue: String
    fileprivate init(_ rawValue: String) { self.rawValue = rawValue }
    var description: String { rawValue }
}

/// Identifies one bus ("system", "b1", ...). Plain value; carries no authority.
nonisolated struct BusID: Hashable, Sendable, CustomStringConvertible {
    let rawValue: String
    init(_ rawValue: String) { self.rawValue = rawValue }
    var description: String { rawValue }
}

/// The single place where `BusMemberUID` and `CaptureSourceUID` are created.
///
/// CONTRACT: only `BusPlanner` (the pure planner, design §2.2/§3) may call these functions
/// in production code. Nothing else may mint identifiers: not the HAL, not the controller,
/// not the UI. The functions validate their inputs; the planner is responsible for the
/// invariants that need global knowledge (I1 device disjointness, I2 process partition).
/// Tests may mint freely through the same functions.
///
/// `@testable` access cannot reach `fileprivate`, which is the point: a fake or a test
/// helper cannot forge an identifier either, it has to go through here.
nonisolated enum BusMintingAuthority {
    /// Mints a bus member. Returns `nil` for an empty UID (an unresolved device must never
    /// become a write target).
    static func member(deviceUID: String) -> BusMemberUID? {
        guard !deviceUID.isEmpty else { return nil }
        return BusMemberUID(deviceUID)
    }

    /// Case (a) of §2.3: the clock device of the bus the app belongs to.
    /// Taking a `BusMemberUID` makes it impossible to scope a tap to a non-member through
    /// this path.
    static func captureSource(clockOf member: BusMemberUID) -> CaptureSourceUID {
        CaptureSourceUID(member.rawValue)
    }

    /// Case (b) of §2.3: the current default output device, when it is not protected.
    /// `protectedDeviceUIDs` holds the interfaces the user marked plus every device that is
    /// not a system-default candidate. Returns `nil` for an empty or protected UID.
    static func captureSource(defaultOutputUID: String, protectedDeviceUIDs: Set<String>) -> CaptureSourceUID? {
        guard !defaultOutputUID.isEmpty, !protectedDeviceUIDs.contains(defaultOutputUID) else { return nil }
        return CaptureSourceUID(defaultOutputUID)
    }
}

extension BusMemberUID {
    static func < (lhs: BusMemberUID, rhs: BusMemberUID) -> Bool { lhs.rawValue < rhs.rawValue }
}

extension CaptureSourceUID {
    static func < (lhs: CaptureSourceUID, rhs: CaptureSourceUID) -> Bool { lhs.rawValue < rhs.rawValue }
}

extension BusMintingAuthority {
    /// Planner use only: a capture source the planner has already validated as either a
    /// member of the app's bus or the eligible (unprotected) default output.
    static func plannedCaptureSource(_ deviceUID: String) -> CaptureSourceUID? {
        guard !deviceUID.isEmpty else { return nil }
        return CaptureSourceUID(deviceUID)
    }
}

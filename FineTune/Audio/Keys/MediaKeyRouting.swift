// FineTune/Audio/Keys/MediaKeyRouting.swift
// BetterTune: decides what the volume keys and the HUD slider control.
import Foundation

/// What F10/F11/F12 and the HUD slider act on.
nonisolated enum MediaKeyTarget: Equatable, Sendable {
    /// The macOS default output device (FineTune behavior).
    case device
    /// The master volume of the engaged output group (GR-3, fixes FineTune #257).
    case group(id: UUID, name: String)
}

nonisolated enum MediaKeyRouting {
    /// Shown in the HUD when a group has no name.
    static let unnamedGroupTitle = "Output Group"

    /// Keys follow the group only while it is engaged (anchored on the macOS default output).
    /// A group that is on but momentarily disengaged leaves the keys on the default device.
    static func target(isGroupEngaged: Bool, activeGroup: OutputGroup?) -> MediaKeyTarget {
        guard isGroupEngaged, let group = activeGroup else { return .device }
        let trimmed = group.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return .group(id: group.id, name: trimmed.isEmpty ? unnamedGroupTitle : trimmed)
    }

    /// Mute edge rule shared by the HUD slider and the group master: ramping above zero from
    /// muted unmutes, dragging to zero while unmuted mutes. Returns the new mute state, or nil
    /// when nothing changes.
    static func muteChange(currentMute: Bool, sliderFraction: Double) -> Bool? {
        let willBeSilent = sliderFraction <= 0.001
        if currentMute && !willBeSilent { return false }
        if !currentMute && willBeSilent { return true }
        return nil
    }
}

// FineTune/Audio/Safety/MultiDeviceRestore.swift
import Foundation

/// BetterTune: decides when a reconnected device must be added back to a multi-device tap
/// (FineTune #127).
enum MultiDeviceRestore {
    /// A device needs restoring when the user's saved selection contains it, it is alive again,
    /// and the live tap is not actually playing through it. Checking the live tap, not only the
    /// in-memory selection, matters for Bluetooth: the first connect event often arrives before
    /// the device accepts an aggregate, the selection is already updated, and the alive-watcher
    /// retry would otherwise be skipped.
    static func needsRestore(
        persistedSelection: Set<String>?,
        liveTapDeviceUIDs: [String]?,
        deviceUID: String,
        isAlive: Bool
    ) -> Bool {
        guard isAlive, let persistedSelection, persistedSelection.contains(deviceUID) else { return false }
        guard let liveTapDeviceUIDs else { return true }  // no tap yet: create one
        return !liveTapDeviceUIDs.contains(deviceUID)
    }
}

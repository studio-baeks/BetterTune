// FineTune/Audio/Engine/CrashGuard.swift
import AudioToolbox
import os

// MARK: - Slot Table

/// What a tracked HAL object is. Aggregates are destroyed before taps (teardown order).
nonisolated enum CrashSlotKind: UInt32 {
    case aggregate = 1
    case tap = 2
}

/// Plain-old-data entry; no Swift runtime state, safe to read from a signal handler.
nonisolated struct CrashSlot {
    var id: UInt32
    var kind: UInt32
}

/// Fixed-capacity table over caller-owned memory. No locking here: `CrashGuard` serialises
/// writers and the signal handler reads once, after resetting the handler. Pure bookkeeping,
/// so it is unit-testable without installing signal handlers.
nonisolated struct CrashSlotTable {
    let slots: UnsafeMutablePointer<CrashSlot>
    let capacity: Int
    private(set) var count: Int = 0

    init(slots: UnsafeMutablePointer<CrashSlot>, capacity: Int) {
        self.slots = slots
        self.capacity = capacity
        slots.initialize(repeating: CrashSlot(id: 0, kind: 0), count: capacity)
    }

    /// Returns false when the table is full or the id is the unknown object (0).
    mutating func add(_ id: AudioObjectID, kind: CrashSlotKind) -> Bool {
        guard id != AudioObjectID(kAudioObjectUnknown), count < capacity else { return false }
        slots[count] = CrashSlot(id: id, kind: kind.rawValue)
        count += 1
        return true
    }

    /// Removes one entry with this id and kind (swap with last). Returns false if absent.
    mutating func remove(_ id: AudioObjectID, kind: CrashSlotKind) -> Bool {
        for i in 0..<count where slots[i].id == id && slots[i].kind == kind.rawValue {
            slots[i] = slots[count - 1]
            slots[count - 1] = CrashSlot(id: 0, kind: 0)
            count -= 1
            return true
        }
        return false
    }

    func contains(_ id: AudioObjectID, kind: CrashSlotKind) -> Bool {
        for i in 0..<count where slots[i].id == id && slots[i].kind == kind.rawValue { return true }
        return false
    }

    /// Ids in the order the crash handler destroys them: every aggregate, then every tap.
    func destructionOrder() -> [(id: AudioObjectID, kind: CrashSlotKind)] {
        var out: [(AudioObjectID, CrashSlotKind)] = []
        for kind in [CrashSlotKind.aggregate, .tap] {
            for i in 0..<count where slots[i].kind == kind.rawValue { out.append((slots[i].id, kind)) }
        }
        return out
    }
}

// MARK: - Signal-Safe Globals

// Fixed-size buffer for async-signal-safe access from crash handler.
// Allocated once at install(), never freed (process-lifetime).
// Written from main/utility threads under lock, read from signal handler (single execution).
// Held behind a raw pointer, not as a Swift global struct: a global's mutating access is
// exclusivity-checked, so a signal landing on the thread that is inside `track` (a mutating
// access) would trap on the handler's read and skip the cleanup.
private nonisolated(unsafe) var gTable: UnsafeMutablePointer<CrashSlotTable>?
private nonisolated(unsafe) var gTableLock = os_unfair_lock()
private nonisolated let gMaxSlots = 128

// MARK: - Crash Signal Handler

/// C-compatible crash signal handler. Destroys all tracked aggregate devices first, then all
/// tracked process taps, via IPC to coreaudiod, then re-raises the signal for default crash
/// behavior.
///
/// ASYNC-SIGNAL-SAFETY: AudioHardwareDestroyAggregateDevice and AudioHardwareDestroyProcessTap
/// are Mach IPC calls to coreaudiod and don't depend on in-process heap state. The fixed-size
/// C buffer avoids any Swift or libc heap operations (no arrays are built here).
private nonisolated func crashSignalHandler(_ sig: Int32) {
    // Reset to default FIRST to prevent infinite recursion if cleanup itself crashes
    signal(sig, SIG_DFL)

    if let table = gTable {
        let slots = table.pointee.slots
        let n = table.pointee.count
        for i in 0..<n where slots[i].kind == CrashSlotKind.aggregate.rawValue {
            AudioHardwareDestroyAggregateDevice(slots[i].id)
        }
        for i in 0..<n where slots[i].kind == CrashSlotKind.tap.rawValue {
            AudioHardwareDestroyProcessTap(slots[i].id)
        }
    }

    // Re-raise with default handler for normal crash behavior (crash report, core dump)
    raise(sig)
}

private nonisolated let logger = Logger(subsystem: "com.studiobaeks.BetterTune", category: "CrashGuard")

// MARK: - Public API

/// Tracks live aggregate device and process tap IDs and destroys them on crash signals
/// (SIGABRT, SIGSEGV, SIGBUS, SIGTRAP): aggregates first, then taps.
///
/// Uses a fixed-size C buffer (not Swift collections) so the signal handler
/// only touches async-signal-safe memory.
nonisolated enum CrashGuard {
    /// Allocates the tracking buffer and installs crash signal handlers.
    /// Call once on app startup, before creating any taps.
    static func install() {
        let buffer = UnsafeMutablePointer<CrashSlot>.allocate(capacity: gMaxSlots)
        let table = UnsafeMutablePointer<CrashSlotTable>.allocate(capacity: 1)
        table.initialize(to: CrashSlotTable(slots: buffer, capacity: gMaxSlots))
        gTable = table

        signal(SIGABRT, crashSignalHandler)
        signal(SIGSEGV, crashSignalHandler)
        signal(SIGBUS, crashSignalHandler)
        signal(SIGTRAP, crashSignalHandler)
    }

    /// Registers an aggregate device for crash-safe cleanup.
    /// Call immediately after successful `AudioHardwareCreateAggregateDevice`.
    static func trackDevice(_ deviceID: AudioObjectID) {
        track(deviceID, kind: .aggregate)
    }

    /// Removes an aggregate device from crash-safe tracking.
    /// Call immediately before `AudioHardwareDestroyAggregateDevice`.
    static func untrackDevice(_ deviceID: AudioObjectID) {
        untrack(deviceID, kind: .aggregate)
    }

    /// Registers a process tap for crash-safe cleanup (bus engine, design §10.1).
    /// Call immediately after successful `AudioHardwareCreateProcessTap`.
    static func trackTap(_ tapID: AudioObjectID) {
        track(tapID, kind: .tap)
    }

    /// Removes a process tap from crash-safe tracking.
    /// Call immediately before `AudioHardwareDestroyProcessTap`.
    static func untrackTap(_ tapID: AudioObjectID) {
        untrack(tapID, kind: .tap)
    }

    private static func track(_ id: AudioObjectID, kind: CrashSlotKind) {
        os_unfair_lock_lock(&gTableLock)
        defer { os_unfair_lock_unlock(&gTableLock) }
        guard let table = gTable else { return }
        if !table.pointee.add(id, kind: kind) {
            logger.error("Slot limit (\(gMaxSlots)) reached or invalid id: \(id) not tracked for crash cleanup")
        }
    }

    private static func untrack(_ id: AudioObjectID, kind: CrashSlotKind) {
        os_unfair_lock_lock(&gTableLock)
        defer { os_unfair_lock_unlock(&gTableLock) }
        _ = gTable?.pointee.remove(id, kind: kind)
    }
}

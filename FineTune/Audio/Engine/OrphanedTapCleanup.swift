// FineTune/Audio/Engine/OrphanedTapCleanup.swift
import AppKit
import AudioToolbox
import os

private let logger = Logger(subsystem: "com.studiobaeks.BetterTune", category: "OrphanedTapCleanup")

/// Scans CoreAudio for orphaned FineTune aggregate devices and destroys them.
/// Orphans occur when FineTune crashes or is force-killed (`kill -9`), leaving
/// aggregate devices with `.mutedWhenTapped` process taps that silently mute apps.
enum OrphanedTapCleanup {
    /// True when another BetterTune process (same bundle id, not this one) is running.
    static func otherInstanceRunning() -> Bool {
        guard let bundleID = Bundle.main.bundleIdentifier else { return false }
        let me = getpid()
        return NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .contains { $0.processIdentifier != me && !$0.isTerminated }
    }

    /// Destroys aggregate devices named "BetterTune-*" left over from a previous session.
    /// Bus aggregates (`BetterTune-bus-<pid>-<bus>-g<gen>`) are destroyed only when their owner
    /// pid is gone; legacy per-app aggregates are destroyed only when no other BetterTune
    /// instance is alive (see `OrphanSweepPolicy`). Call on startup before creating any taps.
    static func destroyOrphanedDevices() {
        let ownPID = getpid()
        let otherInstance = otherInstanceRunning()
        let devices: [AudioDeviceID]
        do {
            devices = try AudioObjectID.readDeviceList()
        } catch {
            logger.error("[CLEANUP] Failed to read device list: \(error.localizedDescription)")
            return
        }

        var destroyedCount = 0

        for device in devices {
            let transportType = device.readTransportType()
            guard transportType == .aggregate else { continue }

            guard let name = try? device.readDeviceName(),
                  name.hasPrefix(BusAggregateName.legacyPrefix) else { continue }
            guard OrphanSweepPolicy.shouldDestroy(
                name: name,
                ownPID: ownPID,
                otherInstanceRunning: otherInstance,
                isPIDAlive: ProcessLiveness.isAlive
            ) else {
                logger.info("[CLEANUP] Keeping \(name) (owner or sibling instance still alive)")
                continue
            }

            let err = AudioHardwareDestroyAggregateDevice(device)
            if err == noErr {
                destroyedCount += 1
                logger.info("[CLEANUP] Destroyed orphaned aggregate device: \(name) (ID \(device))")
            } else {
                logger.error("[CLEANUP] Failed to destroy \(name) (ID \(device)): OSStatus \(err)")
            }
        }

        if destroyedCount == 0 {
            logger.info("[CLEANUP] No orphaned BetterTune devices found")
        } else {
            logger.info("[CLEANUP] Destroyed \(destroyedCount) orphaned device(s)")
        }
    }
}

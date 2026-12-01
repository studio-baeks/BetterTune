// FineTune/Audio/Engine/AudioEngine+Alert.swift
// BetterTune: macOS alert sounds as a source of their own, so boost and EQ work on them.
import Foundation
import os

extension AudioEngine {
    /// systemsoundserverd while it exists. It idles between alerts, so it is tapped whenever it is
    /// alive and an alert is processed from its first sample.
    var alertApp: AudioApp? { processMonitor.alertApp }

    /// Stand-in while the daemon is absent, so the row can still read and write its settings.
    var alertSourceApp: AudioApp { alertApp ?? AudioApp.alertSource(pid: 0) }

    var alertBoost: BoostLevel {
        settingsManager.getBoost(for: AudioApp.alertSourceIdentifier) ?? .x1
    }

    func setAlertBoost(_ boost: BoostLevel) {
        setBoost(for: alertSourceApp, to: boost)
        syncAlertTap()
    }

    var alertEQSettings: EQSettings { getEQSettings(for: alertSourceApp) }

    func setAlertEQSettings(_ settings: EQSettings) {
        settingsManager.setEQSettings(settings, for: AudioApp.alertSourceIdentifier)
        setEQSettings(settings, for: alertSourceApp)
        syncAlertTap()
    }

    func alertIsConfigured(_ app: AudioApp) -> Bool {
        let eq = settingsManager.getEQSettings(for: app.persistenceIdentifier)
        if volumeState.getBoost(for: app.id) != .x1 || (eq.isEnabled && !eq.isFlat) { return true }
        return alertNeedsGroupFanOut
    }

    /// Alerts go to the system device (the group's clock) and would never reach the other members
    /// unless a tap carries them there.
    var alertNeedsGroupFanOut: Bool {
        guard let group = activeOutputGroup, group.includeSystemSounds,
              let target = alertTarget(), target.followsDefault else { return false }
        return followDefaultOutputUIDs(defaultUID: target.uid).count > 1
    }

    /// Where alerts play: the system sound device, or the default output when it follows the default.
    func alertTarget() -> (uid: String, followsDefault: Bool)? {
        let follow = deviceVolumeMonitor.isSystemFollowingDefault
        if !follow, let uid = deviceVolumeMonitor.systemDeviceUID, deviceMonitor.device(for: uid) != nil {
            return (uid, false)
        }
        guard let defaultUID = deviceVolumeMonitor.defaultDeviceUID else { return nil }
        return (defaultUID, true)
    }

    /// The alert output (device or follow-default mode) changed.
    func alertRouteChanged() {
        syncAlertTap()
        busSync()
    }

    /// Keeps one tap on the alert daemon, on the alert output. A restarted daemon (new pid) gets a
    /// fresh tap; an untappable one is left alone, so alerts play normally.
    func syncAlertTap() {
        guard let app = alertApp else { return }
        for (pid, tap) in taps where pid != app.id && tap.app.isAlertSource {
            taps.removeValue(forKey: pid)
            tap.invalidate()
            appDeviceRouting.removeValue(forKey: pid)
            followsDefault.remove(pid)
        }
        guard permission.status == .authorized, let target = alertTarget() else { return }
        let pid = app.id
        if settingsManager.isIgnored(app.persistenceIdentifier) {
            if let tap = taps.removeValue(forKey: pid) { tap.invalidate() }
            return
        }

        _ = volumeState.loadSavedBoost(for: pid, identifier: app.persistenceIdentifier)
        // Untouched alerts stay untapped: a tap on the always-running daemon keeps the
        // output busy (and can keep the Mac awake, FineTune #465) for no audible change.
        guard alertIsConfigured(app) else {
            if let tap = taps.removeValue(forKey: pid) {
                tap.invalidate()
                appDeviceRouting.removeValue(forKey: pid)
                followsDefault.remove(pid)
            }
            return
        }

        // The slider is the macOS alert volume, so the tap itself stays at unity.
        volumeState.setVolume(for: pid, to: 1, identifier: app.persistenceIdentifier)
        volumeState.setMute(for: pid, to: false, identifier: app.persistenceIdentifier)
        if target.followsDefault { followsDefault.insert(pid) } else { followsDefault.remove(pid) }
        appDeviceRouting[pid] = target.uid

        let fansOut = target.followsDefault && (activeOutputGroup?.includeSystemSounds ?? true)
        let wanted = fansOut ? followDefaultOutputUIDs(defaultUID: target.uid) : [target.uid]
        if let tap = taps[pid] {
            guard tap.currentDeviceUIDs != wanted else { return }
            let preferred = preferredTapSourceDeviceUID(forOutputUIDs: wanted, isFollowsDefault: target.followsDefault)
            prepareLanes(tap, deviceUIDs: wanted, pid: pid)
            Task {
                do {
                    try await tap.updateDevices(to: wanted, preferredTapSourceDeviceUID: preferred)
                    self.applyTapOutputState(to: tap, for: pid, deviceUIDs: wanted)
                    self.applyAutoEQToTap(tap)
                } catch {
                    self.logger.error("Failed to re-route alert sounds to \(target.uid): \(error.localizedDescription)")
                }
            }
            return
        }
        ensureTapExists(for: app, deviceUID: target.uid)
    }
}

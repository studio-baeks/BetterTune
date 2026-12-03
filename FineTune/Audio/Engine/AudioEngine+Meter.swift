// FineTune/Audio/Engine/AudioEngine+Meter.swift
// BetterTune: drives the listen-only meter taps of playing Direct apps (see DirectMeter.swift).
import AudioToolbox
import Foundation

extension AudioEngine {
    /// Turns the meters on (the app does this once; tests leave them off) and starts the 1 s pass
    /// that creates a meter when a Direct app starts playing and destroys it when it stops.
    func enableDirectMeters(hal: any AudioHAL, startLoop: Bool = true) {
        guard directMeters == nil else { return }
        directMeters = DirectMeterManager(hal: hal)
        guard startLoop else { return }
        directMeterTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.directMeterSweep()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    func stopDirectMeters() {
        directMeterTask?.cancel()
        directMeterTask = nil
        directMeters?.stopAllBlocking()
    }

    /// Which Direct apps are metered right now (pure input assembly; the policy decides).
    func directMeterTargets() -> [DirectMeterManager.Target] {
        let protectedIDs = Set(settingsManager.appSettings.performanceModeAutoDeviceUIDs.compactMap {
            deviceMonitor.device(for: $0)?.id
        })
        var targets: [DirectMeterManager.Target] = []
        for app in apps where settingsManager.isIgnored(app.persistenceIdentifier) {
            let input = DirectMeterInput(
                isRunningOutput: app.processObjectIDs.contains(where: meterProcessRunning),
                performanceModeActive: performanceState.isActive,
                isCallApp: appListCoordinator.directRules.rule(for: app.bundleID)?.category == .call,
                onProtectedDevice: app.processObjectIDs.contains { !protectedIDs.isDisjoint(with: meterProcessDevices($0)) },
                isOwnProcess: app.id == ownProcessID,
                isHidden: settingsManager.isAppHidden(app.persistenceIdentifier))
            if DirectMeterPolicy.allows(input) {
                targets.append(.init(pid: app.id, processObjects: app.processObjectIDs))
            }
        }
        return targets
    }

    func directMeterSweep() {
        guard let meters = directMeters else { return }
        meters.reconcile(directMeterTargets())
    }

    /// The live level of a Direct app, or nil when it has no meter (idle meter in the row).
    func directMeterLevel(forIdentifier id: String) -> Float? {
        guard let meters = directMeters,
              let app = apps.first(where: { $0.persistenceIdentifier == id }) else { return nil }
        return meters.level(for: app.id)
    }
}

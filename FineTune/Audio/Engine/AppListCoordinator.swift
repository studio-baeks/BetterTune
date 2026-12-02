// FineTune/Audio/Engine/AppListCoordinator.swift
import Foundation

/// Owns the app-list surface that is pure `SettingsManager` persistence: pinning,
/// the persistence half of ignoring, and per-inactive-app settings. Live tap/engine
/// state (tap teardown on ignore, re-provisioning on unignore) stays in `AudioEngine`,
/// which holds this coordinator and forwards its public app-list API here.
@MainActor
final class AppListCoordinator {
    private let settingsManager: SettingsManager
    /// BetterTune: apps that are ignored automatically (amp sims, DAWs, call apps; PS-3).
    let directRules: DirectAppRules

    init(settingsManager: SettingsManager, directRules: DirectAppRules = .default) {
        self.settingsManager = settingsManager
        self.directRules = directRules
    }

    // MARK: - Pinning

    func pinApp(_ app: AudioApp) {
        let info = PinnedAppInfo(
            persistenceIdentifier: app.persistenceIdentifier,
            displayName: app.name,
            bundleID: app.bundleID
        )
        settingsManager.pinApp(app.persistenceIdentifier, info: info)
    }

    func unpinApp(_ identifier: String) {
        settingsManager.unpinApp(identifier)
    }

    func isPinned(_ app: AudioApp) -> Bool {
        settingsManager.isPinned(app.persistenceIdentifier)
    }

    func isPinned(identifier: String) -> Bool {
        settingsManager.isPinned(identifier)
    }

    func pinnedAppInfo() -> [PinnedAppInfo] {
        settingsManager.getPinnedAppInfo()
    }

    // MARK: - Ignored Apps (persistence half; tap teardown stays in AudioEngine)

    func recordIgnore(_ app: AudioApp, keepPin: Bool = false) {
        let info = IgnoredAppInfo(
            persistenceIdentifier: app.persistenceIdentifier,
            displayName: app.name,
            bundleID: app.bundleID
        )
        settingsManager.ignoreApp(app.persistenceIdentifier, info: info, keepPin: keepPin)
    }

    func clearIgnore(_ identifier: String) {
        settingsManager.unignoreApp(identifier)
        // BetterTune: taking an app off the direct list is a decision — default rules must not re-add it.
        if directRules.matches(bundleID: identifier) {
            settingsManager.addDirectAppOptOut(identifier)
        }
    }

    /// Ignores `app` when a default direct rule matches and the user has not opted out (PS-3).
    /// Returns true when the app was newly ignored, so the caller can tear down a live tap.
    @discardableResult
    func autoIgnoreIfDirect(_ app: AudioApp, performanceActive: Bool = false) -> Bool {
        guard directRules.shouldAutoIgnore(
            bundleID: app.bundleID,
            isIgnored: settingsManager.isIgnored(app.persistenceIdentifier),
            isOptedOut: settingsManager.isDirectAppOptOut(app.persistenceIdentifier),
            sendToGroups: settingsManager.sendsToGroupsWhileInput(app.persistenceIdentifier),
            performanceActive: performanceActive
        ) else { return false }
        recordIgnore(app, keepPin: true)
        return true
    }

    func isIgnored(identifier: String) -> Bool {
        settingsManager.isIgnored(identifier)
    }

    // MARK: - Inactive App Settings (by persistence identifier)

    func getVolumeForInactive(identifier: String) -> Float {
        settingsManager.getVolume(for: identifier) ?? 1.0
    }

    func setVolumeForInactive(identifier: String, to volume: Float) {
        settingsManager.setVolume(for: identifier, to: volume)
    }

    func getBoostForInactive(identifier: String) -> BoostLevel {
        settingsManager.getBoost(for: identifier) ?? .x1
    }

    func setBoostForInactive(identifier: String, to boost: BoostLevel) {
        settingsManager.setBoost(for: identifier, to: boost)
    }

    func getMuteForInactive(identifier: String) -> Bool {
        settingsManager.getMute(for: identifier) ?? false
    }

    func setMuteForInactive(identifier: String, to muted: Bool) {
        settingsManager.setMute(for: identifier, to: muted)
    }

    func getEQSettingsForInactive(identifier: String) -> EQSettings {
        settingsManager.getEQSettings(for: identifier)
    }

    func setEQSettingsForInactive(_ settings: EQSettings, identifier: String) {
        settingsManager.setEQSettings(settings, for: identifier)
    }

    func getDeviceRoutingForInactive(identifier: String) -> String? {
        settingsManager.getDeviceRouting(for: identifier)
    }

    func setDeviceRoutingForInactive(identifier: String, deviceUID: String?) {
        if let deviceUID = deviceUID {
            settingsManager.setDeviceRouting(for: identifier, deviceUID: deviceUID)
        } else {
            settingsManager.setFollowDefault(for: identifier)
        }
    }

    func isFollowingDefaultForInactive(identifier: String) -> Bool {
        settingsManager.isFollowingDefault(for: identifier)
    }

    func getDeviceSelectionModeForInactive(identifier: String) -> DeviceSelectionMode {
        settingsManager.getDeviceSelectionMode(for: identifier) ?? .single
    }

    func setDeviceSelectionModeForInactive(identifier: String, to mode: DeviceSelectionMode) {
        settingsManager.setDeviceSelectionMode(for: identifier, to: mode)
    }

    func getSelectedDeviceUIDsForInactive(identifier: String) -> Set<String> {
        settingsManager.getSelectedDeviceUIDs(for: identifier) ?? []
    }

    func setSelectedDeviceUIDsForInactive(identifier: String, to uids: Set<String>) {
        settingsManager.setSelectedDeviceUIDs(for: identifier, to: uids)
    }
}

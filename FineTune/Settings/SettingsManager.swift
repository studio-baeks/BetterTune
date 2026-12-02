// FineTune/Settings/SettingsManager.swift
import Foundation
import os
import ServiceManagement
import AppKit

// MARK: - Lenient decoding

extension KeyedDecodingContainer {
    /// Decodes a value, yielding nil for a missing, null or undecodable field so one bad
    /// field cannot discard the whole settings file.
    func lenient<T: Decodable>(_ type: T.Type, forKey key: Key) -> T? {
        do {
            return try decodeIfPresent(type, forKey: key)
        } catch {
            LenientDecodeDiagnostics.recordDrop()
            return nil
        }
    }

    /// Decodes a string-keyed dictionary, skipping only the entries that fail to decode.
    func lenientDict<V: Decodable>(_ type: V.Type, forKey key: Key) -> [String: V]? {
        guard contains(key) else { return nil }
        guard let nested = try? nestedContainer(keyedBy: LenientDynamicKey.self, forKey: key) else {
            LenientDecodeDiagnostics.recordDrop()
            return nil
        }
        var result: [String: V] = [:]
        for k in nested.allKeys {
            if let value = try? nested.decode(V.self, forKey: k) {
                result[k.stringValue] = value
            } else {
                LenientDecodeDiagnostics.recordDrop()
            }
        }
        return result
    }
}

private struct LenientDynamicKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

/// Counts values dropped by lenient decoding so the loader can keep the original file.
nonisolated enum LenientDecodeDiagnostics {
    private static let drops = OSAllocatedUnfairLock(initialState: 0)
    static func recordDrop() { drops.withLock { $0 += 1 } }
    static func reset() { drops.withLock { $0 = 0 } }
    static var dropCount: Int { drops.withLock { $0 } }
}

/// An array whose undecodable elements are skipped instead of failing the whole array.
nonisolated struct LossyArray<Element: Decodable>: Decodable {
    let elements: [Element]

    private struct Skip: Decodable { init(from decoder: Decoder) throws {} }

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var result: [Element] = []
        while !container.isAtEnd {
            if let element = try? container.decode(Element.self) {
                result.append(element)
            } else {
                _ = try? container.decode(Skip.self)
            }
        }
        elements = result
    }
}

/// The login-item registration behind "Launch at Login"; a seam so tests never touch the system.
@MainActor
protocol LoginItemService {
    func register() throws
    func unregister() throws
    /// True when the item is enabled or waiting for the user's approval in System Settings.
    var isActive: Bool { get }
}

@MainActor
struct SystemLoginItemService: LoginItemService {
    func register() throws { try SMAppService.mainApp.register() }
    func unregister() throws { try SMAppService.mainApp.unregister() }
    var isActive: Bool {
        let status = SMAppService.mainApp.status
        return status == .enabled || status == .requiresApproval
    }
}

/// Serialises settings writes and drops any write older than one already on disk, so a
/// slow background write cannot overwrite the newer data a quit-time flush just wrote.
nonisolated final class OrderedFileWriter: @unchecked Sendable {
    private let lock = NSLock()
    private var lastGeneration: UInt64 = 0

    /// Writes `data` unless a newer generation was already written. Returns whether it wrote.
    @discardableResult
    func write(_ data: Data, to url: URL, generation: UInt64) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard generation >= lastGeneration else { return false }
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        lastGeneration = generation
        return true
    }
}

// MARK: - Pinned App Info

struct PinnedAppInfo: Codable, Equatable {
    let persistenceIdentifier: String
    let displayName: String
    let bundleID: String?
}

// MARK: - Ignored App Info

struct IgnoredAppInfo: Codable, Equatable {
    let persistenceIdentifier: String
    let displayName: String
    let bundleID: String?
}

// MARK: - App-Wide Settings Model

nonisolated struct AppSettings: Codable, Equatable {
    // General
    var launchAtLogin: Bool = false
    var menuBarIconStyle: MenuBarIconStyle = .default

    // Audio
    var defaultNewAppVolume: Float = 1.0      // 100% (unity gain)

    // Input Device Lock
    // BetterTune: off by default — reverting the default input fights audio interfaces (FineTune #442, #459)
    var lockInputDevice: Bool = false         // Prevent auto-switching input device

    // Notifications
    var showDeviceDisconnectAlerts: Bool = true

    // Audio Processing
    var loudnessCompensationEnabled: Bool = false  // ISO 226:2023 equal-loudness contour compensation
    var loudnessEqualizationEnabled: Bool = false  // Real-time loudness equalization

    // Media Keys & HUD
    var hudStyle: HUDStyle = .tahoe                // Visual style of the volume HUD
    var mediaKeyControlEnabled: Bool = true        // Intercept F10/F11/F12 to drive the default output device
    var volumeHotkeyStep: VolumeHotkeyStep = .normal  // Slider-domain step per keypress; user-configurable

    // Global Hotkeys
    // Keyed by ShortcutAction.rawValue. Values mirror what KeyboardShortcuts persists in
    // its UserDefaults; settings.json is the source of truth.
    var customShortcuts: [String: ShortcutCodable] = [:]

    // Appearance
    var appearance: AppearancePreference = .system  // Follow system appearance, or lock light/dark

    // Language: the popup and the Settings window each pick their own, applied live.
    var popupLanguage: AppLanguage = .system
    var settingsLanguage: AppLanguage = .system

    // Popup
    var popupSize: MenuBarPopupSize = .comfortable  // Overall menu bar popup size and density

    // BetterTune: performance safety
    var sendToGroupsWhileInputApps: Set<String> = []  // Per-app exception: in performance mode these stay tapped (routed to groups) while they use input
    var performanceDirectInputApps: Bool = true     // Performance mode: apps that use input play directly (untapped)
    var performanceBypassEffects: Bool = true       // Performance mode: EQ, AutoEQ and Audio Unit effects off
    var performanceBypassLoudness: Bool = true      // Performance mode: loudness compensation and leveler off
    var ioBufferFrames: Int = 0                     // Lane aggregate IO buffer; 0 = device default
    var performanceModeAutoDeviceUIDs: [String] = []  // Enter performance mode while one of these runs elsewhere
    var performanceModeAutoBundleIDs: [String] = []   // Enter performance mode while one of these apps runs

    // BetterTune: audio engine selector ("legacy" per-app taps | "bus" shared mix bus). Default legacy.
    var engineMode: EngineMode = .legacy

    // BetterTune: stop capture IO while nothing plays, so the Mac can idle-sleep (default on).
    var pauseWhenIdle: Bool = true

    // BetterTune: the first-run Starter is still to be shown. Set only on a fresh install, so a
    // settings file from an earlier version (no such key) never opens it.
    var starterPending: Bool = false

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        launchAtLogin = c.lenient(Bool.self, forKey: .launchAtLogin) ?? false
        menuBarIconStyle = c.lenient(MenuBarIconStyle.self, forKey: .menuBarIconStyle) ?? .default
        defaultNewAppVolume = c.lenient(Float.self, forKey: .defaultNewAppVolume) ?? 1.0
        lockInputDevice = c.lenient(Bool.self, forKey: .lockInputDevice) ?? false
        showDeviceDisconnectAlerts = c.lenient(Bool.self, forKey: .showDeviceDisconnectAlerts) ?? true
        loudnessCompensationEnabled = c.lenient(Bool.self, forKey: .loudnessCompensationEnabled) ?? false
        loudnessEqualizationEnabled = c.lenient(Bool.self, forKey: .loudnessEqualizationEnabled) ?? false
        hudStyle = c.lenient(HUDStyle.self, forKey: .hudStyle) ?? .tahoe
        mediaKeyControlEnabled = c.lenient(Bool.self, forKey: .mediaKeyControlEnabled) ?? true
        volumeHotkeyStep = c.lenient(VolumeHotkeyStep.self, forKey: .volumeHotkeyStep) ?? .normal
        customShortcuts = c.lenientDict(ShortcutCodable.self, forKey: .customShortcuts) ?? [:]
        appearance = c.lenient(AppearancePreference.self, forKey: .appearance) ?? .system
        popupLanguage = c.lenient(AppLanguage.self, forKey: .popupLanguage) ?? .system
        settingsLanguage = c.lenient(AppLanguage.self, forKey: .settingsLanguage) ?? .system
        popupSize = c.lenient(MenuBarPopupSize.self, forKey: .popupSize) ?? .comfortable
        sendToGroupsWhileInputApps = c.lenient(Set<String>.self, forKey: .sendToGroupsWhileInputApps) ?? []
        performanceDirectInputApps = c.lenient(Bool.self, forKey: .performanceDirectInputApps) ?? true
        performanceBypassEffects = c.lenient(Bool.self, forKey: .performanceBypassEffects) ?? true
        performanceBypassLoudness = c.lenient(Bool.self, forKey: .performanceBypassLoudness) ?? true
        let frames = c.lenient(Int.self, forKey: .ioBufferFrames) ?? 0
        ioBufferFrames = [0, 64, 128, 256, 512, 1024].contains(frames) ? frames : 0
        performanceModeAutoDeviceUIDs = c.lenient([String].self, forKey: .performanceModeAutoDeviceUIDs) ?? []
        performanceModeAutoBundleIDs = c.lenient([String].self, forKey: .performanceModeAutoBundleIDs) ?? []
        // EngineMode's own decoder never throws, so a corrupt value falls back to legacy
        // instead of failing the whole settings file.
        engineMode = c.lenient(EngineMode.self, forKey: .engineMode) ?? .legacy
        pauseWhenIdle = c.lenient(Bool.self, forKey: .pauseWhenIdle) ?? true
        starterPending = c.lenient(Bool.self, forKey: .starterPending) ?? false
    }
}

// MARK: - Settings Manager

@Observable
@MainActor
final class SettingsManager {
    private var settings: Settings
    private var saveTask: Task<Void, Never>?
    private let writer = OrderedFileWriter()
    private var writeGeneration: UInt64 = 0
    private let settingsURL: URL
    private let loginItems: LoginItemService
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "BetterTune", category: "SettingsManager")

    struct Settings: Codable {
        var version: Int = 19
        var appVolumes: [String: Float] = [:]
        var appDeviceRouting: [String: String] = [:]  // bundleID → deviceUID
        var appMutes: [String: Bool] = [:]  // bundleID → isMuted
        var appBoosts: [String: Float] = [:]  // bundleID → boost rawValue (1.0, 2.0, 3.0, 4.0)
        var appEQSettings: [String: EQSettings] = [:]  // bundleID → EQ settings
        var appSettings: AppSettings = AppSettings()  // App-wide settings
        var systemSoundsFollowsDefault: Bool?  // nil = never chosen; Whether system sounds follows macOS default
        var appDeviceSelectionMode: [String: DeviceSelectionMode] = [:]  // bundleID → selection mode
        var appSelectedDeviceUIDs: [String: [String]] = [:]  // bundleID → array of device UIDs for multi mode
        var lockedInputDeviceUID: String? = nil  // Current locked input device (updated on fallback)
        var preferredInputDeviceUID: String? = nil  // User's intended input device (survives disconnect)
        var pinnedApps: Set<String> = []  // Persistence identifiers of pinned apps
        var pinnedAppInfo: [String: PinnedAppInfo] = [:]  // Persistence identifier → app metadata
        var ignoredApps: Set<String> = []  // Persistence identifiers of hidden apps
        var ignoredAppInfo: [String: IgnoredAppInfo] = [:]  // Persistence identifier → app metadata

        // DDC monitor speaker volumes (keyed by CoreAudio device UID for stability across reboots)
        var ddcVolumes: [String: Int] = [:]       // device UID → volume (0-100)
        var ddcMuteStates: [String: Bool] = [:]   // device UID → software mute state
        var ddcSavedVolumes: [String: Int] = [:]  // device UID → volume before mute

        // Software-backed output volumes for devices without native volume control
        var softwareDeviceVolumes: [String: Float] = [:]      // device UID → visible volume (0.0-1.0)
        var softwareDeviceMuteStates: [String: Bool] = [:]    // device UID → software mute state
        var softwareDeviceSavedVolumes: [String: Float] = [:] // device UID → volume before mute

        // Per-device volume control tier override (overrides auto-detection).
        // nil/missing → auto-detect (hardware/ddc/software). Populated only by
        // the user via the device detail sheet's manual override toggle.
        var deviceVolumeTierOverride: [String: VolumeControlTier] = [:]
        var deviceIconOverrides: [String: String] = [:]  // device UID → SF Symbol name

        // Device priority (ordered device UIDs, highest priority first)
        var outputDevicePriority: [String] = []
        var inputDevicePriority: [String] = []

        // Hidden devices (UIDs of devices suppressed from the main view)
        var hiddenOutputDeviceUIDs: Set<String> = []
        var hiddenInputDeviceUIDs: Set<String> = []

        // Per-device AutoEQ headphone correction
        var deviceAutoEQ: [String: AutoEQSelection] = [:]  // deviceUID → selection
        var favoriteAutoEQProfiles: Set<String> = []  // profile IDs
        var autoEQPreampEnabled: Bool = true  // Use profile preamp vs bypass (rely on limiter)

        // User-created EQ presets (named EQ curves)
        var userEQPresets: [UserEQPreset] = []

        // BetterTune: output groups (system-wide multi-device output with per-device lanes)
        var outputGroups: [OutputGroup] = []
        var activeOutputGroupID: UUID? = nil
        var masterVolume: Float = 1.0
        var masterMuted: Bool = false
        var masterEQ: EQSettings = EQSettings(isEnabled: false)
        var deviceEQSettings: [String: EQSettings] = [:]  // device UID → device EQ
        // Apps the user took off the direct (untapped) list; default rules never re-add them.
        var directAppOptOuts: Set<String> = []
        // Popup sections the user chose to show outside edit mode (both visible by default).
        var showAppsSection: Bool = true
        var showDirectSection: Bool = true
        // The alert-volume row of the Sounds list, hidden from edit mode.
        var showAlertRow: Bool = true
        // Apps hidden from the normal popup list. Audio is untouched: still tapped, settings kept.
        var hiddenApps: Set<String> = []
        // The user's order of pinned Sounds rows (app persistence ids, and the alert row once placed).
        var soundsOrder: [String] = []
        var fineTuneImportCompleted: Bool = false
        // BetterTune: balance (-1 left … +1 right), per-app leveler, Audio Unit chains
        var appBalance: [String: Float] = [:]          // app persistence id → balance
        var deviceBalance: [String: Float] = [:]       // device UID → balance
        var appLevelerEnabled: [String: Bool] = [:]    // app persistence id → per-app leveler
        var effectChains: [String: [AUSlotState]] = [:] // EffectsLocation.key → slots in order
        var effectsBypassed: Bool = false              // global A/B: bypass every AU chain
        var metronome: MetronomeSettings = MetronomeSettings()
        /// App persistence id -> output group the app plays on (mix-bus engine; legacy ignores it).
        var appGroupRoutes: [String: UUID] = [:]

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            version = c.lenient(Int.self, forKey: .version) ?? 9
            appVolumes = (c.lenientDict(Float.self, forKey: .appVolumes) ?? [:])
                .filter { $0.value.isFinite && $0.value >= 0 }
                .mapValues { min($0, 1.0) }  // Clamp old volumes > 1.0 (boost is now per-app)
            appDeviceRouting = c.lenientDict(String.self, forKey: .appDeviceRouting) ?? [:]
            appMutes = c.lenientDict(Bool.self, forKey: .appMutes) ?? [:]
            appBoosts = c.lenientDict(Float.self, forKey: .appBoosts) ?? [:]
            appEQSettings = c.lenientDict(EQSettings.self, forKey: .appEQSettings) ?? [:]
            var decodedAppSettings = c.lenient(AppSettings.self, forKey: .appSettings) ?? AppSettings()
            if !decodedAppSettings.defaultNewAppVolume.isFinite || decodedAppSettings.defaultNewAppVolume < 0 {
                decodedAppSettings.defaultNewAppVolume = 1.0
            } else {
                decodedAppSettings.defaultNewAppVolume = min(max(decodedAppSettings.defaultNewAppVolume, 0.1), 1.0)
            }

            appSettings = decodedAppSettings
            systemSoundsFollowsDefault = c.lenient(Bool.self, forKey: .systemSoundsFollowsDefault)
            appDeviceSelectionMode = c.lenientDict(DeviceSelectionMode.self, forKey: .appDeviceSelectionMode) ?? [:]
            appSelectedDeviceUIDs = c.lenientDict([String].self, forKey: .appSelectedDeviceUIDs) ?? [:]
            lockedInputDeviceUID = c.lenient(String.self, forKey: .lockedInputDeviceUID)
            preferredInputDeviceUID = c.lenient(String.self, forKey: .preferredInputDeviceUID)
            pinnedApps = c.lenient(Set<String>.self, forKey: .pinnedApps) ?? []
            pinnedAppInfo = c.lenientDict(PinnedAppInfo.self, forKey: .pinnedAppInfo) ?? [:]
            ignoredApps = c.lenient(Set<String>.self, forKey: .ignoredApps) ?? []
            ignoredAppInfo = c.lenientDict(IgnoredAppInfo.self, forKey: .ignoredAppInfo) ?? [:]
            ddcVolumes = c.lenientDict(Int.self, forKey: .ddcVolumes) ?? [:]
            ddcMuteStates = c.lenientDict(Bool.self, forKey: .ddcMuteStates) ?? [:]
            ddcSavedVolumes = c.lenientDict(Int.self, forKey: .ddcSavedVolumes) ?? [:]
            softwareDeviceVolumes = (c.lenientDict(Float.self, forKey: .softwareDeviceVolumes) ?? [:])
                .filter { $0.value.isFinite && $0.value >= 0 }
                .mapValues { min($0, 1.0) }
            softwareDeviceMuteStates = c.lenientDict(Bool.self, forKey: .softwareDeviceMuteStates) ?? [:]
            softwareDeviceSavedVolumes = (c.lenientDict(Float.self, forKey: .softwareDeviceSavedVolumes) ?? [:])
                .filter { $0.value.isFinite && $0.value >= 0 }
                .mapValues { min($0, 1.0) }
            deviceVolumeTierOverride = c.lenientDict(VolumeControlTier.self, forKey: .deviceVolumeTierOverride) ?? [:]
            deviceIconOverrides = c.lenientDict(String.self, forKey: .deviceIconOverrides) ?? [:]
            outputDevicePriority = c.lenient([String].self, forKey: .outputDevicePriority) ?? []
            inputDevicePriority = c.lenient([String].self, forKey: .inputDevicePriority) ?? []
            hiddenOutputDeviceUIDs = c.lenient(Set<String>.self, forKey: .hiddenOutputDeviceUIDs) ?? []
            hiddenInputDeviceUIDs = c.lenient(Set<String>.self, forKey: .hiddenInputDeviceUIDs) ?? []
            deviceAutoEQ = c.lenientDict(AutoEQSelection.self, forKey: .deviceAutoEQ) ?? [:]
            favoriteAutoEQProfiles = c.lenient(Set<String>.self, forKey: .favoriteAutoEQProfiles) ?? []
            autoEQPreampEnabled = c.lenient(Bool.self, forKey: .autoEQPreampEnabled) ?? true
            userEQPresets = c.lenient(LossyArray<UserEQPreset>.self, forKey: .userEQPresets)?.elements ?? []
            outputGroups = c.lenient(LossyArray<OutputGroup>.self, forKey: .outputGroups)?.elements ?? []
            activeOutputGroupID = c.lenient(UUID.self, forKey: .activeOutputGroupID)
            if let active = activeOutputGroupID, !outputGroups.contains(where: { $0.id == active }) {
                activeOutputGroupID = nil
            }
            // v16: groups sit in the output priority order as "group:<UUID>" entries. Groups
            // without an entry (older settings) go to the top in their current order.
            outputDevicePriority = SettingsManager.reconcileGroupEntries(outputDevicePriority, groups: outputGroups)
            hiddenOutputDeviceUIDs = hiddenOutputDeviceUIDs.filter { uid in
                OutputGroup.id(fromPriorityEntry: uid).map { id in outputGroups.contains { $0.id == id } } ?? true
            }
            let decodedMaster = c.lenient(Float.self, forKey: .masterVolume) ?? 1.0
            masterVolume = decodedMaster.isFinite ? min(max(decodedMaster, 0), 1) : 1.0
            masterMuted = c.lenient(Bool.self, forKey: .masterMuted) ?? false
            masterEQ = c.lenient(EQSettings.self, forKey: .masterEQ) ?? EQSettings(isEnabled: false)
            deviceEQSettings = c.lenientDict(EQSettings.self, forKey: .deviceEQSettings) ?? [:]
            directAppOptOuts = c.lenient(Set<String>.self, forKey: .directAppOptOuts) ?? []
            showAppsSection = c.lenient(Bool.self, forKey: .showAppsSection) ?? true
            showDirectSection = c.lenient(Bool.self, forKey: .showDirectSection) ?? true
            showAlertRow = c.lenient(Bool.self, forKey: .showAlertRow) ?? true
            hiddenApps = c.lenient(Set<String>.self, forKey: .hiddenApps) ?? []
            soundsOrder = c.lenient([String].self, forKey: .soundsOrder) ?? []
            fineTuneImportCompleted = c.lenient(Bool.self, forKey: .fineTuneImportCompleted) ?? false
            func clampedBalances(_ raw: [String: Float]?) -> [String: Float] {
                (raw ?? [:]).filter { $0.value.isFinite }.mapValues { min(max($0, -1), 1) }
            }
            appBalance = clampedBalances(try? c.decodeIfPresent([String: Float].self, forKey: .appBalance))
            deviceBalance = clampedBalances(try? c.decodeIfPresent([String: Float].self, forKey: .deviceBalance))
            appLevelerEnabled = (try? c.decodeIfPresent([String: Bool].self, forKey: .appLevelerEnabled)) ?? [:]
            // Unknown location keys are dropped; a bad slot or location only loses itself.
            // A bad slot is skipped, a non-array location is skipped; chains are capped and de-duplicated.
            let rawChains = (try? c.decodeIfPresent([String: AUChainState.LossyChain].self, forKey: .effectChains)) ?? [:]
            effectChains = rawChains.reduce(into: [:]) { out, pair in
                if EffectsLocation(key: pair.key) != nil, let slots = pair.value.slots { out[pair.key] = slots }
            }
            effectsBypassed = c.lenient(Bool.self, forKey: .effectsBypassed) ?? false
            metronome = (try? c.decodeIfPresent(MetronomeSettings.self, forKey: .metronome)) ?? MetronomeSettings()
            appGroupRoutes = (try? c.decodeIfPresent([String: UUID].self, forKey: .appGroupRoutes)) ?? [:]
        }
    }

    init(directory: URL? = nil, loginItems: LoginItemService = SystemLoginItemService()) {
        self.loginItems = loginItems
        let baseDir = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!.appendingPathComponent("BetterTune")
        self.settingsURL = baseDir.appendingPathComponent("settings.json")
        self.settings = Settings()
        loadFromDisk()
        L10n.popup = settings.appSettings.popupLanguage.locale
    }

    func getVolume(for identifier: String) -> Float? {
        settings.appVolumes[identifier]
    }

    func setVolume(for identifier: String, to volume: Float) {
        settings.appVolumes[identifier] = volume
        scheduleSave()
    }

    // MARK: - Per-App Boost

    func getBoost(for identifier: String) -> BoostLevel? {
        guard let raw = settings.appBoosts[identifier] else { return nil }
        return BoostLevel(rawValue: raw)
    }

    func setBoost(for identifier: String, to boost: BoostLevel) {
        settings.appBoosts[identifier] = boost.rawValue
        scheduleSave()
    }

    func getDeviceRouting(for identifier: String) -> String? {
        settings.appDeviceRouting[identifier]
    }

    func setDeviceRouting(for identifier: String, deviceUID: String) {
        settings.appDeviceRouting[identifier] = deviceUID
        scheduleSave()
    }

    /// Returns true if the app follows system default (no explicit device routing saved)
    func isFollowingDefault(for identifier: String) -> Bool {
        settings.appDeviceRouting[identifier] == nil
    }

    /// Clears device routing for an app, making it follow system default
    func setFollowDefault(for identifier: String) {
        settings.appDeviceRouting.removeValue(forKey: identifier)
        scheduleSave()
    }

    // MARK: - System Sounds Settings

    /// Returns whether system sounds should follow the macOS default output device
    var isSystemSoundsFollowingDefault: Bool {
        settings.systemSoundsFollowsDefault ?? true
    }

    /// The user's saved choice, or nil if never made (so startup must not enforce anything).
    var systemSoundsFollowChoice: Bool? {
        settings.systemSoundsFollowsDefault
    }

    /// Sets whether system sounds should follow the macOS default output device
    func setSystemSoundsFollowDefault(_ follows: Bool) {
        settings.systemSoundsFollowsDefault = follows
        scheduleSave()
    }

    func getMute(for identifier: String) -> Bool? {
        settings.appMutes[identifier]
    }

    func setMute(for identifier: String, to muted: Bool) {
        settings.appMutes[identifier] = muted
        scheduleSave()
    }

    func getEQSettings(for appIdentifier: String) -> EQSettings {
        return settings.appEQSettings[appIdentifier] ?? EQSettings.flat
    }

    func setEQSettings(_ eqSettings: EQSettings, for appIdentifier: String) {
        settings.appEQSettings[appIdentifier] = eqSettings
        scheduleSave()
    }

    // MARK: - Device Selection Mode

    func getDeviceSelectionMode(for identifier: String) -> DeviceSelectionMode? {
        settings.appDeviceSelectionMode[identifier]
    }

    func setDeviceSelectionMode(for identifier: String, to mode: DeviceSelectionMode) {
        settings.appDeviceSelectionMode[identifier] = mode
        scheduleSave()
    }

    // MARK: - Selected Device UIDs (Multi Mode)

    func getSelectedDeviceUIDs(for identifier: String) -> Set<String>? {
        guard let uids = settings.appSelectedDeviceUIDs[identifier] else { return nil }
        return Set(uids)
    }

    func setSelectedDeviceUIDs(for identifier: String, to uids: Set<String>) {
        settings.appSelectedDeviceUIDs[identifier] = Array(uids)
        scheduleSave()
    }

    // MARK: - Input Device Lock

    var lockedInputDeviceUID: String? {
        settings.lockedInputDeviceUID
    }

    func setLockedInputDeviceUID(_ uid: String?) {
        settings.lockedInputDeviceUID = uid
        scheduleSave()
    }

    var preferredInputDeviceUID: String? {
        settings.preferredInputDeviceUID
    }

    func setPreferredInputDeviceUID(_ uid: String?) {
        settings.preferredInputDeviceUID = uid
        scheduleSave()
    }

    // MARK: - Pinned Apps

    func pinApp(_ identifier: String, info: PinnedAppInfo) {
        settings.pinnedApps.insert(identifier)
        settings.pinnedAppInfo[identifier] = info
        scheduleSave()
    }

    func unpinApp(_ identifier: String) {
        settings.pinnedApps.remove(identifier)
        settings.pinnedAppInfo.removeValue(forKey: identifier)
        scheduleSave()
    }

    func isPinned(_ identifier: String) -> Bool {
        settings.pinnedApps.contains(identifier)
    }

    /// Returns metadata for all pinned apps
    func getPinnedAppInfo() -> [PinnedAppInfo] {
        settings.pinnedApps.compactMap { settings.pinnedAppInfo[$0] }
    }

    // MARK: - Sounds order

    var soundsOrder: [String] { settings.soundsOrder }

    func setSoundsOrder(_ order: [String]) {
        guard settings.soundsOrder != order else { return }
        settings.soundsOrder = order
        scheduleSave()
    }

    // MARK: - Hidden Apps

    /// Hide only changes what the popup lists; volume, EQ, boost and the tap are not touched.
    func isAppHidden(_ identifier: String) -> Bool {
        settings.hiddenApps.contains(identifier)
    }

    func setAppHidden(_ identifier: String, hidden: Bool) {
        let changed = hidden ? settings.hiddenApps.insert(identifier).inserted
                             : settings.hiddenApps.remove(identifier) != nil
        if changed { scheduleSave() }
    }

    // MARK: - Ignored Apps

    /// `keepPin` is for automatic ignores (default direct rules): the user's pin survives so it
    /// is still there when the app is taken off the direct list. A manual ignore unpins.
    func ignoreApp(_ identifier: String, info: IgnoredAppInfo, keepPin: Bool = false) {
        settings.ignoredApps.insert(identifier)
        settings.ignoredAppInfo[identifier] = info
        if !keepPin {
            // Hiding is mutually exclusive with pinning
            settings.pinnedApps.remove(identifier)
            settings.pinnedAppInfo.removeValue(forKey: identifier)
        }
        // BetterTune keeps the app's volume/EQ/routing so they come back if it is un-ignored.
        settings.directAppOptOuts.remove(identifier)
        scheduleSave()
    }

    func unignoreApp(_ identifier: String) {
        settings.ignoredApps.remove(identifier)
        settings.ignoredAppInfo.removeValue(forKey: identifier)
        scheduleSave()
    }

    func isIgnored(_ identifier: String) -> Bool {
        settings.ignoredApps.contains(identifier)
    }

    func getIgnoredAppInfo() -> [IgnoredAppInfo] {
        settings.ignoredApps.compactMap { settings.ignoredAppInfo[$0] }
    }

    // MARK: - Popup section visibility

    var isAppsSectionVisible: Bool { settings.showAppsSection }
    var isDirectSectionVisible: Bool { settings.showDirectSection }
    var isAlertRowVisible: Bool { settings.showAlertRow }

    func setAppsSectionVisible(_ visible: Bool) {
        guard settings.showAppsSection != visible else { return }
        settings.showAppsSection = visible
        scheduleSave()
    }

    func setAlertRowVisible(_ visible: Bool) {
        guard settings.showAlertRow != visible else { return }
        settings.showAlertRow = visible
        scheduleSave()
    }

    func setDirectSectionVisible(_ visible: Bool) {
        guard settings.showDirectSection != visible else { return }
        settings.showDirectSection = visible
        scheduleSave()
    }

    // MARK: - DDC Monitor Volume

    func getDDCVolume(for deviceUID: String) -> Int? {
        settings.ddcVolumes[deviceUID]
    }

    func setDDCVolume(for deviceUID: String, to volume: Int) {
        settings.ddcVolumes[deviceUID] = volume
        scheduleSave()
    }

    func getDDCMuteState(for deviceUID: String) -> Bool {
        settings.ddcMuteStates[deviceUID] ?? false
    }

    func setDDCMuteState(for deviceUID: String, to muted: Bool) {
        settings.ddcMuteStates[deviceUID] = muted
        scheduleSave()
    }

    func getDDCSavedVolume(for deviceUID: String) -> Int? {
        settings.ddcSavedVolumes[deviceUID]
    }

    func setDDCSavedVolume(for deviceUID: String, to volume: Int) {
        settings.ddcSavedVolumes[deviceUID] = volume
        scheduleSave()
    }

    // MARK: - Software Output Device Volume

    func getSoftwareDeviceVolume(for deviceUID: String) -> Float? {
        settings.softwareDeviceVolumes[deviceUID]
    }

    func setSoftwareDeviceVolume(for deviceUID: String, to volume: Float) {
        settings.softwareDeviceVolumes[deviceUID] = normalizedDeviceVolume(volume)
        scheduleSave()
    }

    func getSoftwareDeviceMuteState(for deviceUID: String) -> Bool {
        settings.softwareDeviceMuteStates[deviceUID] ?? false
    }

    func setSoftwareDeviceMuteState(for deviceUID: String, to muted: Bool) {
        settings.softwareDeviceMuteStates[deviceUID] = muted
        scheduleSave()
    }

    func getSoftwareDeviceSavedVolume(for deviceUID: String) -> Float? {
        settings.softwareDeviceSavedVolumes[deviceUID]
    }

    func setSoftwareDeviceSavedVolume(for deviceUID: String, to volume: Float) {
        settings.softwareDeviceSavedVolumes[deviceUID] = normalizedDeviceVolume(volume)
        scheduleSave()
    }

    // MARK: - Per-Device Volume Tier Override

    /// Returns the user-set override tier for a device, or nil when
    /// auto-detection should take effect.
    func getDeviceVolumeTierOverride(for deviceUID: String) -> VolumeControlTier? {
        settings.deviceVolumeTierOverride[deviceUID]
    }

    /// Sets or clears the volume tier override for a device. Passing `nil` removes
    /// the override, returning the device to auto-detection.
    func setDeviceVolumeTierOverride(for deviceUID: String, to tier: VolumeControlTier?) {
        if let tier {
            settings.deviceVolumeTierOverride[deviceUID] = tier
        } else {
            settings.deviceVolumeTierOverride.removeValue(forKey: deviceUID)
        }
        scheduleSave()
    }

    // MARK: - Per-Device Icon Override

    /// Returns the user-chosen SF Symbol override for a device, or nil when
    /// the automatic icon should take effect.
    func getDeviceIconOverride(for deviceUID: String) -> String? {
        settings.deviceIconOverrides[deviceUID]
    }

    /// All UID → symbol overrides, for views that render many devices.
    var deviceIconOverrides: [String: String] {
        settings.deviceIconOverrides
    }

    /// Sets or clears the icon override for a device. Passing `nil` removes
    /// the override, returning the device to its automatic icon.
    func setDeviceIconOverride(for deviceUID: String, to symbol: String?) {
        if let symbol {
            settings.deviceIconOverrides[deviceUID] = symbol
        } else {
            settings.deviceIconOverrides.removeValue(forKey: deviceUID)
        }
        scheduleSave()
    }

    // MARK: - Device Priority

    var devicePriorityOrder: [String] {
        settings.outputDevicePriority
    }

    func setDevicePriorityOrder(_ uids: [String]) {
        settings.outputDevicePriority = uids
        scheduleSave()
    }

    /// Drops entries of groups that no longer exist and puts groups without an entry at the top
    /// (in `groups` order). Device entries keep their relative order.
    nonisolated static func reconcileGroupEntries(_ order: [String], groups: [OutputGroup]) -> [String] {
        let known = Set(groups.map(\.priorityEntry))
        var seen = Set<String>()
        var kept: [String] = []
        for entry in order {
            if OutputGroup.id(fromPriorityEntry: entry) != nil, !known.contains(entry) { continue }
            if seen.insert(entry).inserted { kept.append(entry) }
        }
        let missing = groups.map(\.priorityEntry).filter { !seen.contains($0) }
        return missing + kept
    }

    /// Appends `uid` unless listed. With `aheadOf`, it is inserted before the first of those
    /// UIDs already in the list instead (existing entries keep their relative order).
    func ensureDeviceInPriority(_ uid: String, aheadOf: Set<String> = []) {
        guard !settings.outputDevicePriority.contains(uid) else { return }
        if let index = settings.outputDevicePriority.firstIndex(where: { aheadOf.contains($0) }) {
            settings.outputDevicePriority.insert(uid, at: index)
        } else {
            settings.outputDevicePriority.append(uid)
        }
        scheduleSave()
    }

    var inputDevicePriorityOrder: [String] {
        settings.inputDevicePriority
    }

    func setInputDevicePriorityOrder(_ uids: [String]) {
        settings.inputDevicePriority = uids
        scheduleSave()
    }

    func ensureInputDeviceInPriority(_ uid: String) {
        guard !settings.inputDevicePriority.contains(uid) else { return }
        settings.inputDevicePriority.append(uid)
        scheduleSave()
    }

    // MARK: - Hidden Devices

    /// Hides an output device from the main view. Has no effect when the device is the current default.
    func hideOutputDevice(uid: String) {
        settings.hiddenOutputDeviceUIDs.insert(uid)
        scheduleSave()
    }

    /// Reveals a previously hidden output device in the main view.
    func unhideOutputDevice(uid: String) {
        settings.hiddenOutputDeviceUIDs.remove(uid)
        scheduleSave()
    }

    /// Returns true if the output device is hidden from the main view.
    func isOutputDeviceHidden(_ uid: String) -> Bool {
        settings.hiddenOutputDeviceUIDs.contains(uid)
    }

    /// All UIDs of hidden output devices.
    var hiddenOutputDeviceUIDs: Set<String> {
        settings.hiddenOutputDeviceUIDs
    }

    /// Flips the hidden state of an output device based on the persisted set.
    /// Prefer this over read-then-hide/unhide from the view layer, which can
    /// desync under rapid taps that re-read stale captured state.
    func toggleOutputDeviceHidden(uid: String) {
        if settings.hiddenOutputDeviceUIDs.contains(uid) {
            settings.hiddenOutputDeviceUIDs.remove(uid)
        } else {
            settings.hiddenOutputDeviceUIDs.insert(uid)
        }
        scheduleSave()
    }

    /// Hides an input device from the main view. Has no effect when the device is the current default.
    func hideInputDevice(uid: String) {
        settings.hiddenInputDeviceUIDs.insert(uid)
        scheduleSave()
    }

    /// Reveals a previously hidden input device in the main view.
    func unhideInputDevice(uid: String) {
        settings.hiddenInputDeviceUIDs.remove(uid)
        scheduleSave()
    }

    /// Returns true if the input device is hidden from the main view.
    func isInputDeviceHidden(_ uid: String) -> Bool {
        settings.hiddenInputDeviceUIDs.contains(uid)
    }

    /// All UIDs of hidden input devices.
    var hiddenInputDeviceUIDs: Set<String> {
        settings.hiddenInputDeviceUIDs
    }

    /// Flips the hidden state of an input device based on the persisted set.
    func toggleInputDeviceHidden(uid: String) {
        if settings.hiddenInputDeviceUIDs.contains(uid) {
            settings.hiddenInputDeviceUIDs.remove(uid)
        } else {
            settings.hiddenInputDeviceUIDs.insert(uid)
        }
        scheduleSave()
    }

    /// Merges reordered connected devices into the full priority list, preserving
    /// disconnected device positions via an anchor algorithm.
    ///
    /// Each disconnected UID is anchored to the last connected UID that preceded it
    /// in `oldPriority`. When rebuilding, disconnected UIDs are inserted after their
    /// anchor (or at the start if no anchor exists).
    ///
    /// - Parameters:
    ///   - oldPriority: The full saved priority list (connected + disconnected UIDs).
    ///   - connectedOrder: The user's reordered list of currently-connected UIDs.
    /// - Returns: Merged priority list preserving disconnected positions relative to connected anchors.
    func mergeDevicePriorityOrder(oldPriority: [String], connectedOrder: [String]) {
        settings.outputDevicePriority = Self.mergePriorityOrder(oldPriority: oldPriority, connectedOrder: connectedOrder)
        scheduleSave()
    }

    /// Input device variant of `mergeDevicePriorityOrder`.
    func mergeInputDevicePriorityOrder(oldPriority: [String], connectedOrder: [String]) {
        settings.inputDevicePriority = Self.mergePriorityOrder(oldPriority: oldPriority, connectedOrder: connectedOrder)
        scheduleSave()
    }

    /// Pure function: merges reordered connected UIDs back into the full priority list.
    ///
    /// Algorithm:
    /// 1. Walk `oldPriority` and assign each disconnected UID an "anchor" — the last
    ///    connected UID that preceded it.  UIDs with no preceding connected UID use
    ///    `nil` anchor (inserted at the front).
    /// 2. Build result from `connectedOrder`, inserting disconnected groups after
    ///    their anchor.
    /// 3. Append any connected UIDs not in `oldPriority` at the end (brand new devices).
    static func mergePriorityOrder(oldPriority: [String], connectedOrder: [String]) -> [String] {
        let connectedSet = Set(connectedOrder)

        // Step 1: Build anchor map — disconnected UID → last connected UID before it (or nil)
        // Also collect ordering of disconnected UIDs per anchor to preserve relative order
        var anchoredGroups: [String?: [String]] = [:]  // anchor → [disconnected UIDs]
        var currentAnchor: String? = nil

        for uid in oldPriority {
            if connectedSet.contains(uid) {
                currentAnchor = uid
            } else {
                anchoredGroups[currentAnchor, default: []].append(uid)
            }
        }

        // Step 2: Build result — insert disconnected groups after their anchors
        var result: [String] = []

        // First, insert any disconnected UIDs anchored to nil (they were before all connected devices)
        if let prefixGroup = anchoredGroups[nil] {
            result.append(contentsOf: prefixGroup)
        }

        for uid in connectedOrder {
            result.append(uid)
            if let group = anchoredGroups[uid] {
                result.append(contentsOf: group)
            }
        }

        return result
    }

    /// Removes per-app settings for apps that are no longer active, not pinned,
    /// and have only default values. Preserves device routing (explicit user intent).
    ///
    /// - Parameter activeIdentifiers: Persistence identifiers of currently active apps.
    func pruneStaleSettings(keeping activeIdentifiers: Set<String>) {
        let allIdentifiers = Set(settings.appVolumes.keys)
            .union(settings.appBoosts.keys)
            .union(settings.appMutes.keys)
            .union(settings.appEQSettings.keys)
            .union(settings.appDeviceSelectionMode.keys)
            .union(settings.appSelectedDeviceUIDs.keys)

        var pruned = 0
        for identifier in allIdentifiers {
            // Keep active apps
            if activeIdentifiers.contains(identifier) { continue }
            // Keep pinned apps
            if settings.pinnedApps.contains(identifier) { continue }
            // Keep apps with explicit device routing (user intent)
            if settings.appDeviceRouting[identifier] != nil { continue }

            // Check if all remaining settings are default values
            let volume = settings.appVolumes[identifier]
            let mute = settings.appMutes[identifier]
            let eq = settings.appEQSettings[identifier]
            let selectionMode = settings.appDeviceSelectionMode[identifier]
            let selectedUIDs = settings.appSelectedDeviceUIDs[identifier]

            let boost = settings.appBoosts[identifier]

            let isDefaultVolume = volume == nil || volume == 1.0
            let isDefaultBoost = boost == nil || boost == BoostLevel.x1.rawValue
            let isDefaultMute = mute == nil || mute == false
            let isDefaultEQ = eq == nil || eq == .flat
            let isDefaultSelectionMode = selectionMode == nil
            let isDefaultSelectedUIDs = selectedUIDs == nil || selectedUIDs?.isEmpty == true

            guard isDefaultVolume && isDefaultBoost && isDefaultMute && isDefaultEQ
                    && isDefaultSelectionMode && isDefaultSelectedUIDs else {
                continue
            }

            // All values are defaults — safe to prune
            settings.appVolumes.removeValue(forKey: identifier)
            settings.appBoosts.removeValue(forKey: identifier)
            settings.appMutes.removeValue(forKey: identifier)
            settings.appEQSettings.removeValue(forKey: identifier)
            settings.appDeviceSelectionMode.removeValue(forKey: identifier)
            settings.appSelectedDeviceUIDs.removeValue(forKey: identifier)
            pruned += 1
        }

        if pruned > 0 {
            logger.info("Pruned \(pruned) stale app settings entries")
            scheduleSave()
        }
    }

    // MARK: - Per-Device AutoEQ

    func getAutoEQSelection(for deviceUID: String) -> AutoEQSelection? {
        settings.deviceAutoEQ[deviceUID]
    }

    func setAutoEQSelection(for deviceUID: String, to selection: AutoEQSelection?) {
        settings.deviceAutoEQ[deviceUID] = selection
        scheduleSave()
    }

    func favoriteAutoEQProfile(id: String) {
        settings.favoriteAutoEQProfiles.insert(id)
        scheduleSave()
    }

    func unfavoriteAutoEQProfile(id: String) {
        settings.favoriteAutoEQProfiles.remove(id)
        scheduleSave()
    }

    func isAutoEQFavorite(id: String) -> Bool {
        settings.favoriteAutoEQProfiles.contains(id)
    }

    var favoriteAutoEQProfileIDs: Set<String> {
        settings.favoriteAutoEQProfiles
    }

    var autoEQPreampEnabled: Bool {
        get { settings.autoEQPreampEnabled }
        set {
            settings.autoEQPreampEnabled = newValue
            scheduleSave()
        }
    }

    // MARK: - User EQ Presets

    /// Returns all user-created EQ presets, ordered by creation date (newest first).
    func getUserPresets() -> [UserEQPreset] {
        settings.userEQPresets.sorted { $0.createdAt > $1.createdAt }
    }

    /// Creates a new user EQ preset with the given name and band gains.
    /// Trims whitespace, falls back to "Untitled" for empty names,
    /// and auto-suffixes duplicates Finder-style: "Name (2)", "Name (3)", etc.
    /// Returns the created preset.
    @discardableResult
    func createUserPreset(name: String, settings eqSettings: EQSettings) -> UserEQPreset {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName = trimmed.isEmpty ? "Untitled" : trimmed
        let finalName = uniquePresetName(baseName)
        let preset = UserEQPreset(name: finalName, settings: eqSettings)
        settings.userEQPresets.append(preset)
        scheduleSave()
        return preset
    }

    /// Renames an existing user preset. Trims whitespace; rejects empty names (no-op).
    /// Auto-suffixes if the new name collides with another preset.
    /// No-op if the preset ID is not found.
    func updateUserPreset(id: UUID, name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let index = settings.userEQPresets.firstIndex(where: { $0.id == id }) else { return }
        let finalName = uniquePresetName(trimmed, excluding: id)
        settings.userEQPresets[index].name = finalName
        scheduleSave()
    }

    /// Generates a unique preset name by appending (2), (3), etc. if the name
    /// already exists among user presets. Follows Finder duplicate naming convention.
    /// - Parameters:
    ///   - name: The desired base name.
    ///   - excludeID: A preset ID to exclude from collision checks (used during rename).
    /// - Returns: A unique name, either the original or with a numeric suffix.
    private func uniquePresetName(_ name: String, excluding excludeID: UUID? = nil) -> String {
        let existingNames = Set(
            settings.userEQPresets
                .filter { $0.id != excludeID }
                .map { $0.name }
        )
        guard existingNames.contains(name) else { return name }

        var counter = 2
        while true {
            let candidate = "\(name) (\(counter))"
            if !existingNames.contains(candidate) { return candidate }
            counter += 1
        }
    }

    /// Deletes a user preset by ID. No-op if the preset ID is not found.
    func deleteUserPreset(id: UUID) {
        settings.userEQPresets.removeAll { $0.id == id }
        scheduleSave()
    }

    // MARK: - BetterTune: Output Groups

    var outputGroups: [OutputGroup] { settings.outputGroups }

    func outputGroup(id: UUID) -> OutputGroup? {
        settings.outputGroups.first { $0.id == id }
    }

    /// Inserts or replaces a group (matched by id).
    func upsertOutputGroup(_ group: OutputGroup) {
        if let index = settings.outputGroups.firstIndex(where: { $0.id == group.id }) {
            settings.outputGroups[index] = group
        } else {
            settings.outputGroups.append(group)
            // A new group starts at the top of the output priority order.
            settings.outputDevicePriority.removeAll { $0 == group.priorityEntry }
            settings.outputDevicePriority.insert(group.priorityEntry, at: 0)
        }
        scheduleSave()
    }

    func deleteOutputGroup(id: UUID) {
        settings.outputGroups.removeAll { $0.id == id }
        let entry = OutputGroup.priorityEntry(for: id)
        settings.outputDevicePriority.removeAll { $0 == entry }
        settings.hiddenOutputDeviceUIDs.remove(entry)
        if settings.activeOutputGroupID == id { settings.activeOutputGroupID = nil }
        settings.appGroupRoutes = settings.appGroupRoutes.filter { $0.value != id }
        scheduleSave()
    }

    /// Same semantics as SwiftUI's `move(fromOffsets:toOffset:)`.
    func moveOutputGroups(fromOffsets source: IndexSet, toOffset destination: Int) {
        let groups = settings.outputGroups
        let moving = source.filter { $0 < groups.count }.map { groups[$0] }
        var remaining = groups.enumerated().filter { !source.contains($0.offset) }.map(\.element)
        let insertAt = destination - source.filter { $0 < destination }.count
        remaining.insert(contentsOf: moving, at: min(max(insertAt, 0), remaining.count))
        settings.outputGroups = remaining
        scheduleSave()
    }

    /// Replaces one member's lane settings inside a group.
    func updateGroupMember(groupID: UUID, member: GroupMember) {
        guard let g = settings.outputGroups.firstIndex(where: { $0.id == groupID }),
              let m = settings.outputGroups[g].members.firstIndex(where: { $0.deviceUID == member.deviceUID }) else { return }
        settings.outputGroups[g].members[m] = member
        scheduleSave()
    }

    func isOutputGroupHidden(_ id: UUID) -> Bool {
        settings.hiddenOutputDeviceUIDs.contains(OutputGroup.priorityEntry(for: id))
    }

    func toggleOutputGroupHidden(_ id: UUID) {
        toggleOutputDeviceHidden(uid: OutputGroup.priorityEntry(for: id))
    }

    var activeOutputGroupID: UUID? { settings.activeOutputGroupID }

    func setActiveOutputGroupID(_ id: UUID?) {
        settings.activeOutputGroupID = id.flatMap { id in outputGroup(id: id) != nil ? id : nil }
        scheduleSave()
    }

    // MARK: - BetterTune: Master Bus

    var masterVolume: Float { settings.masterVolume }

    func setMasterVolume(_ volume: Float) {
        settings.masterVolume = volume.isFinite ? min(max(volume, 0), 1) : 1
        scheduleSave()
    }

    var isMasterMuted: Bool { settings.masterMuted }

    func setMasterMuted(_ muted: Bool) {
        settings.masterMuted = muted
        scheduleSave()
    }

    var masterEQ: EQSettings { settings.masterEQ }

    func setMasterEQ(_ eq: EQSettings) {
        settings.masterEQ = eq
        scheduleSave()
    }

    // MARK: - BetterTune: Device EQ

    func deviceEQ(for deviceUID: String) -> EQSettings {
        settings.deviceEQSettings[deviceUID] ?? EQSettings(isEnabled: false)
    }

    func setDeviceEQ(_ eq: EQSettings, for deviceUID: String) {
        settings.deviceEQSettings[deviceUID] = eq
        scheduleSave()
    }

    // MARK: - BetterTune: Direct App Opt-Outs

    /// Per-app exception: in performance mode the app stays tapped (routed to groups) while it uses input.
    func sendsToGroupsWhileInput(_ identifier: String) -> Bool {
        settings.appSettings.sendToGroupsWhileInputApps.contains(identifier)
    }

    func setSendsToGroupsWhileInput(_ identifier: String, _ on: Bool) {
        if on { settings.appSettings.sendToGroupsWhileInputApps.insert(identifier) }
        else { settings.appSettings.sendToGroupsWhileInputApps.remove(identifier) }
        scheduleSave()
    }

    func isDirectAppOptOut(_ identifier: String) -> Bool {
        settings.directAppOptOuts.contains(identifier)
    }

    func addDirectAppOptOut(_ identifier: String) {
        settings.directAppOptOuts.insert(identifier)
        scheduleSave()
    }

    // MARK: - BetterTune: Balance, Leveler, Effects

    /// -1 = full left, 0 = centre, +1 = full right.
    func appBalance(for identifier: String) -> Float { settings.appBalance[identifier] ?? 0 }

    func setAppBalance(_ balance: Float, for identifier: String) {
        let value = balance.isFinite ? min(max(balance, -1), 1) : 0
        if abs(value) < 0.0001 { settings.appBalance.removeValue(forKey: identifier) } else { settings.appBalance[identifier] = value }
        scheduleSave()
        onEffectsChanged?()
    }

    func deviceBalance(for deviceUID: String) -> Float { settings.deviceBalance[deviceUID] ?? 0 }

    func setDeviceBalance(_ balance: Float, for deviceUID: String) {
        let value = balance.isFinite ? min(max(balance, -1), 1) : 0
        if abs(value) < 0.0001 { settings.deviceBalance.removeValue(forKey: deviceUID) } else { settings.deviceBalance[deviceUID] = value }
        scheduleSave()
        onEffectsChanged?()
    }

    func isAppLevelerEnabled(for identifier: String) -> Bool { settings.appLevelerEnabled[identifier] ?? false }

    func setAppLevelerEnabled(_ enabled: Bool, for identifier: String) {
        if enabled { settings.appLevelerEnabled[identifier] = true } else { settings.appLevelerEnabled.removeValue(forKey: identifier) }
        scheduleSave()
        onEffectsChanged?()
    }

    // MARK: - BetterTune: per-app output group routes

    /// Called after balance and leveler settings change, which only the mix-bus engine renders.
    @ObservationIgnored var onEffectsChanged: (() -> Void)?

    /// The output group this app is routed to, if that group still exists.
    func appGroupRoute(for identifier: String) -> UUID? {
        settings.appGroupRoutes[identifier].flatMap { id in settings.outputGroups.contains { $0.id == id } ? id : nil }
    }

    var appGroupRoutes: [String: UUID] {
        settings.appGroupRoutes.filter { entry in settings.outputGroups.contains { $0.id == entry.value } }
    }

    func setAppGroupRoute(_ groupID: UUID?, for identifier: String) {
        if let groupID { settings.appGroupRoutes[identifier] = groupID } else { settings.appGroupRoutes.removeValue(forKey: identifier) }
        scheduleSave()
    }

    func effectChain(for location: EffectsLocation) -> [AUSlotState] { settings.effectChains[location.key] ?? [] }

    func setEffectChain(_ slots: [AUSlotState], for location: EffectsLocation) {
        if slots.isEmpty { settings.effectChains.removeValue(forKey: location.key) } else { settings.effectChains[location.key] = slots }
        scheduleSave()
    }

    /// Every stored chain, keyed by location.
    var allEffectChains: [EffectsLocation: [AUSlotState]] {
        Dictionary(uniqueKeysWithValues: settings.effectChains.compactMap { key, slots in
            EffectsLocation(key: key).map { ($0, slots) }
        })
    }

    var effectsBypassed: Bool { settings.effectsBypassed }

    func setEffectsBypassed(_ bypassed: Bool) {
        settings.effectsBypassed = bypassed
        scheduleSave()
    }

    // MARK: - BetterTune: Metronome

    var metronomeSettings: MetronomeSettings {
        get { settings.metronome }
        set { settings.metronome = newValue; scheduleSave() }
    }

    // MARK: - BetterTune: FineTune Import

    var fineTuneImportCompleted: Bool { settings.fineTuneImportCompleted }

    func setFineTuneImportCompleted(_ done: Bool) {
        settings.fineTuneImportCompleted = done
        scheduleSave()
    }

    /// Applies settings parsed from FineTune. Per-app and per-device entries replace matching
    /// keys; everything BetterTune-only (output groups, master bus, opt-outs of other apps, input
    /// lock) is left alone. Re-applying the same payload gives the same result.
    @discardableResult
    func applyFineTuneImport(_ p: FineTuneImportPayload) -> FineTuneImportSummary {
        settings.appVolumes.merge(p.appVolumes) { _, new in new }
        settings.appBoosts.merge(p.appBoosts) { _, new in new }
        settings.appMutes.merge(p.appMutes) { _, new in new }
        settings.appEQSettings.merge(p.appEQSettings) { _, new in new }
        settings.appDeviceRouting.merge(p.appDeviceRouting) { _, new in new }
        settings.appDeviceSelectionMode.merge(p.appDeviceSelectionMode) { _, new in new }
        settings.appSelectedDeviceUIDs.merge(p.appSelectedDeviceUIDs) { _, new in new }

        // Ignored apps become direct apps; direct wins over pinned and clears any opt-out.
        settings.ignoredApps.formUnion(p.ignoredApps)
        settings.ignoredAppInfo.merge(p.ignoredAppInfo) { _, new in new }
        settings.pinnedApps.subtract(p.ignoredApps)
        for id in p.ignoredApps {
            settings.pinnedAppInfo.removeValue(forKey: id)
            settings.directAppOptOuts.remove(id)
        }
        let newPins = p.pinnedApps.subtracting(settings.ignoredApps)
        settings.pinnedApps.formUnion(newPins)
        for id in newPins {
            if let info = p.pinnedAppInfo[id] { settings.pinnedAppInfo[id] = info }
        }

        settings.deviceAutoEQ.merge(p.deviceAutoEQ) { _, new in new }
        settings.favoriteAutoEQProfiles.formUnion(p.favoriteAutoEQProfiles)
        if let preamp = p.autoEQPreampEnabled { settings.autoEQPreampEnabled = preamp }

        for preset in p.userEQPresets {
            if let index = settings.userEQPresets.firstIndex(where: { $0.id == preset.id }) {
                var updated = preset
                updated.name = uniquePresetName(preset.name, excluding: preset.id)
                settings.userEQPresets[index] = updated
            } else {
                var added = preset
                let trimmed = preset.name.trimmingCharacters(in: .whitespacesAndNewlines)
                added.name = uniquePresetName(trimmed.isEmpty ? "Untitled" : trimmed)
                settings.userEQPresets.append(added)
            }
        }

        // Priority: FineTune's order first, then devices only BetterTune knew about.
        if !p.outputDevicePriority.isEmpty {
            settings.outputDevicePriority = Self.mergedImportOrder(imported: p.outputDevicePriority, existing: settings.outputDevicePriority)
        }
        if !p.inputDevicePriority.isEmpty {
            settings.inputDevicePriority = Self.mergedImportOrder(imported: p.inputDevicePriority, existing: settings.inputDevicePriority)
        }
        settings.hiddenOutputDeviceUIDs.formUnion(p.hiddenOutputDeviceUIDs)
        settings.hiddenInputDeviceUIDs.formUnion(p.hiddenInputDeviceUIDs)
        settings.deviceIconOverrides.merge(p.deviceIconOverrides) { _, new in new }
        settings.deviceVolumeTierOverride.merge(p.deviceVolumeTierOverride) { _, new in new }

        settings.ddcVolumes.merge(p.ddcVolumes) { _, new in new }
        settings.ddcMuteStates.merge(p.ddcMuteStates) { _, new in new }
        settings.ddcSavedVolumes.merge(p.ddcSavedVolumes) { _, new in new }
        settings.softwareDeviceVolumes.merge(p.softwareDeviceVolumes) { _, new in new }
        settings.softwareDeviceMuteStates.merge(p.softwareDeviceMuteStates) { _, new in new }
        settings.softwareDeviceSavedVolumes.merge(p.softwareDeviceSavedVolumes) { _, new in new }

        // App preferences go through the normal path so launch-at-login logic is untouched
        // (the patch never sets it) and lockInputDevice stays as the user had it.
        if !p.appSettings.isEmpty {
            var next = settings.appSettings
            p.appSettings.apply(to: &next)
            settings.appSettings = next
        }

        scheduleSave()

        var summary = FineTuneImportSummary()
        summary.appCount = p.perAppIdentifiers.count
        summary.deviceCount = p.deviceIdentifiers.count
        summary.presetCount = p.userEQPresets.count
        summary.directAppCount = p.ignoredApps.count
        summary.pinnedAppCount = p.pinnedApps.subtracting(p.ignoredApps).count
        summary.appSettingsImported = !p.appSettings.isEmpty
        return summary
    }

    private static func mergedImportOrder(imported: [String], existing: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for uid in imported + existing where seen.insert(uid).inserted { out.append(uid) }
        return out
    }

    // MARK: - App-Wide Settings

    var appSettings: AppSettings {
        get { settings.appSettings }
        set { updateAppSettings(newValue) }
    }

    func updateAppSettings(_ newSettings: AppSettings) {
        // Handle launch at login separately via ServiceManagement
        var newSettings = newSettings
        if newSettings.launchAtLogin != settings.appSettings.launchAtLogin {
            // Store what the system actually did, so a failed registration cannot leave the toggle on.
            newSettings.launchAtLogin = setLaunchAtLogin(newSettings.launchAtLogin)
        }
        settings.appSettings = newSettings
        L10n.popup = newSettings.popupLanguage.locale
        scheduleSave()
    }

    /// Registers or unregisters the login item and returns the resulting real state.
    private func setLaunchAtLogin(_ enabled: Bool) -> Bool {
        do {
            if enabled {
                try loginItems.register()
                logger.info("Registered for launch at login")
            } else {
                try loginItems.unregister()
                logger.info("Unregistered from launch at login")
            }
        } catch {
            logger.error("Failed to set launch at login: \(error.localizedDescription)")
        }
        return loginItems.isActive
    }

    /// Aligns the saved flag with the system's login-item state (the user may have removed
    /// the item in System Settings). Does not register anything.
    func syncLaunchAtLoginFromSystem() {
        let actual = loginItems.isActive
        guard settings.appSettings.launchAtLogin != actual else { return }
        settings.appSettings.launchAtLogin = actual
        scheduleSave()
    }

    /// Returns the actual launch at login status from the system
    var isLaunchAtLoginEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    // MARK: - Reset All Settings

    /// Resets all per-app settings and app-wide settings to defaults
    func resetAllSettings() {
        settings.appVolumes.removeAll()
        settings.appBoosts.removeAll()
        settings.appDeviceRouting.removeAll()
        settings.appMutes.removeAll()
        settings.appEQSettings.removeAll()
        settings.pinnedApps.removeAll()
        settings.pinnedAppInfo.removeAll()
        settings.hiddenApps.removeAll()
        settings.soundsOrder.removeAll()
        settings.ignoredApps.removeAll()
        settings.ignoredAppInfo.removeAll()
        settings.appSettings = AppSettings()
        L10n.popup = settings.appSettings.popupLanguage.locale
        settings.systemSoundsFollowsDefault = nil
        settings.lockedInputDeviceUID = nil
        settings.preferredInputDeviceUID = nil
        settings.ddcVolumes.removeAll()
        settings.ddcMuteStates.removeAll()
        settings.ddcSavedVolumes.removeAll()
        settings.softwareDeviceVolumes.removeAll()
        settings.softwareDeviceMuteStates.removeAll()
        settings.softwareDeviceSavedVolumes.removeAll()
        settings.deviceVolumeTierOverride.removeAll()
        settings.deviceIconOverrides.removeAll()
        settings.outputDevicePriority.removeAll()
        settings.inputDevicePriority.removeAll()
        settings.hiddenOutputDeviceUIDs.removeAll()
        settings.hiddenInputDeviceUIDs.removeAll()
        settings.autoEQPreampEnabled = true
        settings.deviceAutoEQ.removeAll()
        settings.favoriteAutoEQProfiles.removeAll()
        settings.appDeviceSelectionMode.removeAll()
        settings.appSelectedDeviceUIDs.removeAll()
        settings.userEQPresets.removeAll()
        settings.outputGroups.removeAll()
        settings.activeOutputGroupID = nil
        settings.masterVolume = 1.0
        settings.masterMuted = false
        settings.masterEQ = EQSettings(isEnabled: false)
        settings.deviceEQSettings.removeAll()
        settings.directAppOptOuts.removeAll()
        settings.appBalance.removeAll()
        settings.deviceBalance.removeAll()
        settings.appLevelerEnabled.removeAll()
        settings.effectChains.removeAll()
        settings.effectsBypassed = false
        settings.metronome = MetronomeSettings()

        // Also unregister from launch at login
        try? loginItems.unregister()

        scheduleSave()
        logger.info("Reset all settings to defaults")
    }

    private func loadFromDisk() {
        guard FileManager.default.fileExists(atPath: settingsURL.path) else { return }

        do {
            let data = try Data(contentsOf: settingsURL)
            LenientDecodeDiagnostics.reset()
            settings = try JSONDecoder().decode(Settings.self, from: data)
            if LenientDecodeDiagnostics.dropCount > 0 {
                // Entries this build cannot read were skipped; the next save would erase them.
                backUpSettingsFile()
                logger.warning("Dropped unreadable settings entries; original file backed up")
            }
            logger.debug("Loaded settings with \(self.settings.appVolumes.count) volumes, \(self.settings.appDeviceRouting.count) device routings, \(self.settings.appMutes.count) mutes, \(self.settings.appEQSettings.count) EQ settings")
        } catch {
            logger.error("Failed to load settings: \(error.localizedDescription)")
            // Backup corrupted file before resetting
            backUpSettingsFile()
            settings = Settings()
        }
    }

    /// Copies settings.json aside. Never overwrites an earlier backup: a second bad file must not destroy the first.
    private func backUpSettingsFile() {
        var backupURL = settingsURL.deletingPathExtension().appendingPathExtension("backup.json")
        if FileManager.default.fileExists(atPath: backupURL.path) {
            let stamp = Int(Date().timeIntervalSince1970)
            var candidate = settingsURL.deletingLastPathComponent().appendingPathComponent("settings.backup-\(stamp).json")
            var n = 1
            while FileManager.default.fileExists(atPath: candidate.path) {
                candidate = settingsURL.deletingLastPathComponent().appendingPathComponent("settings.backup-\(stamp)-\(n).json")
                n += 1
            }
            backupURL = candidate
        }
        try? FileManager.default.copyItem(at: settingsURL, to: backupURL)
        logger.warning("Backed up settings to \(backupURL.lastPathComponent)")
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            let snapshot = settings
            let url = settingsURL
            let data = try? JSONEncoder().encode(snapshot)
            guard let data else { return }
            writeGeneration += 1
            let generation = writeGeneration
            let writer = self.writer
            Task.detached(priority: .utility) {
                do {
                    try writer.write(data, to: url, generation: generation)
                } catch {
                    // Avoid actor hops/logging on audio-critical paths; failures are
                    // non-fatal and will retry on the next settings mutation.
                }
            }
        }
    }

    /// Immediately writes pending changes to disk.
    /// Call this on app termination to prevent data loss.
    func flushSync() {
        saveTask?.cancel()
        saveTask = nil
        writeToDisk()
    }

    private func writeToDisk() {
        do {
            let data = try JSONEncoder().encode(settings)
            writeGeneration += 1
            try writer.write(data, to: settingsURL, generation: writeGeneration)

            logger.debug("Saved settings")
        } catch {
            logger.error("Failed to save settings: \(error.localizedDescription)")
        }
    }

    private func normalizedDeviceVolume(_ volume: Float) -> Float {
        guard volume.isFinite else { return 1.0 }
        return max(0.0, min(1.0, volume))
    }
}

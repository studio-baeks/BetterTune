// FineTune/Settings/FineTuneImporter.swift
import Foundation
import AppKit
import UserNotifications

// MARK: - Payload

/// App-wide settings carried over from FineTune. Only the keys that were present and valid are set.
/// `lockInputDevice` is deliberately absent: BetterTune keeps it off.
nonisolated struct FineTuneAppSettingsPatch: Equatable {
    var menuBarIconStyle: MenuBarIconStyle?
    var popupSize: MenuBarPopupSize?
    var appearance: AppearancePreference?
    var hudStyle: HUDStyle?
    var volumeHotkeyStep: VolumeHotkeyStep?
    var defaultNewAppVolume: Float?
    var loudnessCompensationEnabled: Bool?
    var loudnessEqualizationEnabled: Bool?
    var mediaKeyControlEnabled: Bool?
    var customShortcuts: [String: ShortcutCodable]?

    var isEmpty: Bool { self == FineTuneAppSettingsPatch() }

    func apply(to settings: inout AppSettings) {
        if let v = menuBarIconStyle { settings.menuBarIconStyle = v }
        if let v = popupSize { settings.popupSize = v }
        if let v = appearance { settings.appearance = v }
        if let v = hudStyle { settings.hudStyle = v }
        if let v = volumeHotkeyStep { settings.volumeHotkeyStep = v }
        if let v = defaultNewAppVolume { settings.defaultNewAppVolume = v }
        if let v = loudnessCompensationEnabled { settings.loudnessCompensationEnabled = v }
        if let v = loudnessEqualizationEnabled { settings.loudnessEqualizationEnabled = v }
        if let v = mediaKeyControlEnabled { settings.mediaKeyControlEnabled = v }
        if let v = customShortcuts { settings.customShortcuts.merge(v) { _, new in new } }
    }
}

/// Everything BetterTune takes from a FineTune settings file, already validated.
nonisolated struct FineTuneImportPayload {
    var sourceVersion: Int = 9

    var appVolumes: [String: Float] = [:]
    var appBoosts: [String: Float] = [:]
    var appMutes: [String: Bool] = [:]
    var appEQSettings: [String: EQSettings] = [:]
    var appDeviceRouting: [String: String] = [:]
    var appDeviceSelectionMode: [String: DeviceSelectionMode] = [:]
    var appSelectedDeviceUIDs: [String: [String]] = [:]

    var pinnedApps: Set<String> = []
    var pinnedAppInfo: [String: PinnedAppInfo] = [:]
    /// FineTune "ignored" apps; BetterTune treats them as direct (untapped) apps.
    var ignoredApps: Set<String> = []
    var ignoredAppInfo: [String: IgnoredAppInfo] = [:]

    var deviceAutoEQ: [String: AutoEQSelection] = [:]
    var favoriteAutoEQProfiles: Set<String> = []
    var autoEQPreampEnabled: Bool?
    var userEQPresets: [UserEQPreset] = []

    var outputDevicePriority: [String] = []
    var inputDevicePriority: [String] = []
    var hiddenOutputDeviceUIDs: Set<String> = []
    var hiddenInputDeviceUIDs: Set<String> = []
    var deviceIconOverrides: [String: String] = [:]
    var deviceVolumeTierOverride: [String: VolumeControlTier] = [:]

    var ddcVolumes: [String: Int] = [:]
    var ddcMuteStates: [String: Bool] = [:]
    var ddcSavedVolumes: [String: Int] = [:]
    var softwareDeviceVolumes: [String: Float] = [:]
    var softwareDeviceMuteStates: [String: Bool] = [:]
    var softwareDeviceSavedVolumes: [String: Float] = [:]

    var appSettings = FineTuneAppSettingsPatch()

    /// Identifiers of every app that has at least one per-app value.
    var perAppIdentifiers: Set<String> {
        Set(appVolumes.keys).union(appBoosts.keys).union(appMutes.keys)
            .union(appEQSettings.keys).union(appDeviceRouting.keys)
            .union(appDeviceSelectionMode.keys).union(appSelectedDeviceUIDs.keys)
    }

    /// Identifiers of every device that has at least one per-device value.
    var deviceIdentifiers: Set<String> {
        Set(deviceAutoEQ.keys).union(deviceIconOverrides.keys).union(deviceVolumeTierOverride.keys)
            .union(ddcVolumes.keys).union(softwareDeviceVolumes.keys)
            .union(outputDevicePriority).union(inputDevicePriority)
            .union(hiddenOutputDeviceUIDs).union(hiddenInputDeviceUIDs)
    }
}

// MARK: - Result

nonisolated struct FineTuneImportSummary: Equatable {
    var appCount = 0
    var deviceCount = 0
    var presetCount = 0
    var directAppCount = 0
    var pinnedAppCount = 0
    var appSettingsImported = false
    var autoEQFilesCopied = 0

    /// Short, user-facing lines for the result alert.
    func lines(_ locale: Locale) -> [String] {
        var out: [String] = []
        if appCount > 0 { out.append(l10n("\(appCount) apps with volume, EQ or routing", locale)) }
        if deviceCount > 0 { out.append(l10n("\(deviceCount) devices with saved settings", locale)) }
        if presetCount > 0 { out.append(l10n("\(presetCount) EQ presets", locale)) }
        if pinnedAppCount > 0 { out.append(l10n("\(pinnedAppCount) pinned apps", locale)) }
        if directAppCount > 0 { out.append(l10n("\(directAppCount) ignored apps now direct", locale)) }
        if autoEQFilesCopied > 0 { out.append(l10n("\(autoEQFilesCopied) AutoEQ profile files", locale)) }
        if appSettingsImported { out.append(l10n("App preferences", locale)) }
        return out
    }

    var isEmpty: Bool {
        appCount == 0 && deviceCount == 0 && presetCount == 0 && pinnedAppCount == 0
            && directAppCount == 0 && autoEQFilesCopied == 0 && !appSettingsImported
    }
}

enum FineTuneImportError: Error, Equatable {
    case notFound
    case unreadable
    case corrupt
    case unsupportedVersion(Int)

    func message(_ locale: Locale) -> String {
        switch self {
        case .notFound: l10n("No FineTune settings were found.", locale)
        case .unreadable: l10n("The FineTune settings file could not be read.", locale)
        case .corrupt: l10n("The FineTune settings file is damaged.", locale)
        case .unsupportedVersion(let v): l10n("FineTune settings version \(v) is not supported.", locale)
        }
    }
}

// MARK: - Importer

nonisolated enum FineTuneImporter {
    static let supportedVersions = 9...12
    static let fineTuneBundleID = "com.finetuneapp.FineTune"

    static var applicationSupport: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
    }
    static var defaultSourceDirectory: URL { applicationSupport.appendingPathComponent("FineTune") }
    static var defaultDestinationDirectory: URL { applicationSupport.appendingPathComponent("BetterTune") }

    static func settingsFileURL(in directory: URL) -> URL {
        directory.appendingPathComponent("settings.json")
    }

    static func isAvailable(sourceDirectory: URL = defaultSourceDirectory) -> Bool {
        FileManager.default.fileExists(atPath: settingsFileURL(in: sourceDirectory).path)
    }

    // MARK: Parsing

    static func load(from sourceDirectory: URL = defaultSourceDirectory) throws -> FineTuneImportPayload {
        let url = settingsFileURL(in: sourceDirectory)
        guard FileManager.default.fileExists(atPath: url.path) else { throw FineTuneImportError.notFound }
        guard let data = try? Data(contentsOf: url) else { throw FineTuneImportError.unreadable }
        return try parse(data)
    }

    static func parse(_ data: Data) throws -> FineTuneImportPayload {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw FineTuneImportError.corrupt
        }
        var payload = FineTuneImportPayload()
        let version = (root["version"] as? Int) ?? 9
        guard supportedVersions.contains(version) else { throw FineTuneImportError.unsupportedVersion(version) }
        payload.sourceVersion = version

        // Per-app
        payload.appVolumes = floatMap(root["appVolumes"]).filter { $0.value >= 0 }.mapValues { min($0, 1.0) }
        payload.appBoosts = floatMap(root["appBoosts"]).filter { BoostLevel(rawValue: $0.value) != nil }
        payload.appMutes = boolMap(root["appMutes"])
        payload.appEQSettings = decodedMap(root["appEQSettings"], as: EQSettings.self)
        payload.appDeviceRouting = stringMap(root["appDeviceRouting"])
        payload.appDeviceSelectionMode = decodedMap(root["appDeviceSelectionMode"], as: DeviceSelectionMode.self)
        payload.appSelectedDeviceUIDs = (root["appSelectedDeviceUIDs"] as? [String: Any] ?? [:])
            .compactMapValues { ($0 as? [Any])?.compactMap { $0 as? String } }

        // Pinned / ignored. Info entries are kept only when their identifier is in the set.
        payload.pinnedApps = Set(stringArray(root["pinnedApps"]))
        payload.pinnedAppInfo = decodedMap(root["pinnedAppInfo"], as: PinnedAppInfo.self)
            .filter { payload.pinnedApps.contains($0.key) }
        payload.ignoredApps = Set(stringArray(root["ignoredApps"]))
        payload.ignoredAppInfo = decodedMap(root["ignoredAppInfo"], as: IgnoredAppInfo.self)
            .filter { payload.ignoredApps.contains($0.key) }
        // Pinning and ignoring are mutually exclusive; ignoring wins (as in ignoreApp).
        payload.pinnedApps.subtract(payload.ignoredApps)
        for key in payload.ignoredApps { payload.pinnedAppInfo.removeValue(forKey: key) }

        // AutoEQ / presets
        payload.deviceAutoEQ = decodedMap(root["deviceAutoEQ"], as: AutoEQSelection.self)
        payload.favoriteAutoEQProfiles = Set(stringArray(root["favoriteAutoEQProfiles"]))
        payload.autoEQPreampEnabled = root["autoEQPreampEnabled"] as? Bool
        payload.userEQPresets = decodedArray(root["userEQPresets"], as: UserEQPreset.self)

        // Devices
        payload.outputDevicePriority = stringArray(root["outputDevicePriority"])
        payload.inputDevicePriority = stringArray(root["inputDevicePriority"])
        payload.hiddenOutputDeviceUIDs = Set(stringArray(root["hiddenOutputDeviceUIDs"]))
        payload.hiddenInputDeviceUIDs = Set(stringArray(root["hiddenInputDeviceUIDs"]))
        payload.deviceIconOverrides = stringMap(root["deviceIconOverrides"])
        payload.deviceVolumeTierOverride = decodedMap(root["deviceVolumeTierOverride"], as: VolumeControlTier.self)
        payload.ddcVolumes = intMap(root["ddcVolumes"]).filter { (0...100).contains($0.value) }
        payload.ddcMuteStates = boolMap(root["ddcMuteStates"])
        payload.ddcSavedVolumes = intMap(root["ddcSavedVolumes"]).filter { (0...100).contains($0.value) }
        payload.softwareDeviceVolumes = floatMap(root["softwareDeviceVolumes"]).filter { $0.value >= 0 }.mapValues { min($0, 1.0) }
        payload.softwareDeviceMuteStates = boolMap(root["softwareDeviceMuteStates"])
        payload.softwareDeviceSavedVolumes = floatMap(root["softwareDeviceSavedVolumes"]).filter { $0.value >= 0 }.mapValues { min($0, 1.0) }

        payload.appSettings = parseAppSettings(root["appSettings"] as? [String: Any] ?? [:])
        return payload
    }

    private static func parseAppSettings(_ dict: [String: Any]) -> FineTuneAppSettingsPatch {
        var patch = FineTuneAppSettingsPatch()
        patch.menuBarIconStyle = decoded(dict["menuBarIconStyle"], as: MenuBarIconStyle.self)
        patch.popupSize = decoded(dict["popupSize"], as: MenuBarPopupSize.self)
        patch.appearance = decoded(dict["appearance"], as: AppearancePreference.self)
        patch.hudStyle = decoded(dict["hudStyle"], as: HUDStyle.self)
        patch.volumeHotkeyStep = decoded(dict["volumeHotkeyStep"], as: VolumeHotkeyStep.self)
        if let v = float(dict["defaultNewAppVolume"]), v.isFinite, v >= 0 { patch.defaultNewAppVolume = min(max(v, 0.1), 1.0) }
        patch.loudnessCompensationEnabled = dict["loudnessCompensationEnabled"] as? Bool
        patch.loudnessEqualizationEnabled = dict["loudnessEqualizationEnabled"] as? Bool
        patch.mediaKeyControlEnabled = dict["mediaKeyControlEnabled"] as? Bool
        let shortcuts = decodedMap(dict["customShortcuts"], as: ShortcutCodable.self)
        if !shortcuts.isEmpty { patch.customShortcuts = shortcuts }
        return patch
    }

    // MARK: Tolerant decoding helpers

    private static func float(_ any: Any?) -> Float? {
        guard let n = any as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let v = n.floatValue
        return v.isFinite ? v : nil
    }

    private static func floatMap(_ any: Any?) -> [String: Float] {
        (any as? [String: Any] ?? [:]).compactMapValues { float($0) }
    }

    private static func intMap(_ any: Any?) -> [String: Int] {
        (any as? [String: Any] ?? [:]).compactMapValues { value in
            guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
            return n.intValue
        }
    }

    private static func boolMap(_ any: Any?) -> [String: Bool] {
        (any as? [String: Any] ?? [:]).compactMapValues { $0 as? Bool }
    }

    private static func stringMap(_ any: Any?) -> [String: String] {
        (any as? [String: Any] ?? [:]).compactMapValues { $0 as? String }
    }

    private static func stringArray(_ any: Any?) -> [String] {
        (any as? [Any] ?? []).compactMap { $0 as? String }
    }

    private static func decoded<T: Decodable>(_ any: Any?, as type: T.Type) -> T? {
        guard let any, JSONSerialization.isValidJSONObject([any]),
              let data = try? JSONSerialization.data(withJSONObject: [any]),
              let wrapped = try? JSONDecoder().decode([T].self, from: data) else { return nil }
        return wrapped.first
    }

    private static func decodedMap<T: Decodable>(_ any: Any?, as type: T.Type) -> [String: T] {
        (any as? [String: Any] ?? [:]).compactMapValues { decoded($0, as: T.self) }
    }

    private static func decodedArray<T: Decodable>(_ any: Any?, as type: T.Type) -> [T] {
        (any as? [Any] ?? []).compactMap { decoded($0, as: T.self) }
    }

    // MARK: File copy

    /// Copies imported AutoEQ profiles (`AutoEQ/*.txt` and `*.name`) and the fetched cache
    /// (`AutoEQ/fetched/*`) into BetterTune's folder. Existing files are never overwritten.
    /// Returns the number of profile files (`.txt`) copied.
    @discardableResult
    static func copyAutoEQFiles(from source: URL = defaultSourceDirectory,
                                to destination: URL = defaultDestinationDirectory) -> Int {
        let fm = FileManager.default
        let srcRoot = source.appendingPathComponent("AutoEQ")
        let dstRoot = destination.appendingPathComponent("AutoEQ")
        var copiedProfiles = 0

        func copyFlat(from src: URL, to dst: URL, allowed: Set<String>) {
            guard let items = try? fm.contentsOfDirectory(at: src, includingPropertiesForKeys: [.isRegularFileKey]) else { return }
            for item in items where allowed.contains(item.pathExtension) {
                guard (try? item.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
                let target = dst.appendingPathComponent(item.lastPathComponent)
                if fm.fileExists(atPath: target.path) { continue }
                do {
                    try fm.createDirectory(at: dst, withIntermediateDirectories: true)
                    try fm.copyItem(at: item, to: target)
                    if item.pathExtension == "txt" { copiedProfiles += 1 }
                } catch { continue }
            }
        }

        copyFlat(from: srcRoot, to: dstRoot, allowed: ["txt", "name"])
        copyFlat(from: srcRoot.appendingPathComponent("fetched"),
                 to: dstRoot.appendingPathComponent("fetched"), allowed: ["txt"])
        return copiedProfiles
    }

    // MARK: Orchestration

    /// Reads FineTune's settings, applies them to `settings`, copies AutoEQ files and marks the
    /// import as completed. Throws before touching anything when the source cannot be parsed.
    @MainActor
    static func performImport(
        settings: SettingsManager,
        source: URL = defaultSourceDirectory,
        destination: URL = defaultDestinationDirectory
    ) throws -> FineTuneImportSummary {
        let payload = try load(from: source)
        var summary = settings.applyFineTuneImport(payload)
        summary.autoEQFilesCopied = copyAutoEQFiles(from: source, to: destination)
        settings.setFineTuneImportCompleted(true)
        return summary
    }

    // MARK: First launch

    /// True when this launch has no BetterTune settings file yet (checked before SettingsManager loads).
    static func isFirstLaunch(destination: URL = defaultDestinationDirectory) -> Bool {
        !FileManager.default.fileExists(atPath: settingsFileURL(in: destination).path)
    }

    static func runningFineTune() -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: fineTuneBundleID).first
    }

    /// One-time warning when FineTune is running next to BetterTune. Call on the main thread.
    @MainActor
    static func presentRunningAlertIfNeeded() {
        guard let app = runningFineTune() else { return }
        let alert = NSAlert()
        alert.messageText = l10n("FineTune is running")
        alert.informativeText = l10n("FineTune and BetterTune would both process the same audio, which can cause doubled volume changes and echo. Quit FineTune, or keep both if you know what you are doing.")
        alert.addButton(withTitle: l10n("Quit FineTune"))
        alert.addButton(withTitle: l10n("Keep Both"))
        NSApp.activate()
        if alert.runModal() == .alertFirstButtonReturn {
            app.terminate()
        }
    }

    static func postImportedNotification() {
        let content = UNMutableNotificationContent()
        content.title = "BetterTune"
        content.body = l10n("Imported your FineTune settings")
        content.sound = nil
        let request = UNNotificationRequest(identifier: "finetune-import", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { _ in }
    }
}

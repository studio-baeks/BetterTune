// FineTuneTests/FineTuneImporterTests.swift
// FineTune -> BetterTune settings import. Temp directories only; the real
// FineTune and BetterTune folders are never touched.

import Testing
import Foundation
@testable import FineTune

private let presetID = "11111111-2222-3333-4444-555555555555"

private let fullJSON = """
{
  "version": 12,
  "appVolumes": {"com.a": 0.5, "com.bad": -1, "com.big": 3.0},
  "appBoosts": {"com.a": 2.0, "com.b": 7.5},
  "appMutes": {"com.a": true, "com.b": "yes"},
  "appEQSettings": {"com.a": {"bandGains": [1,2,3,4,5,6,7,8,9,10], "isEnabled": true}, "com.b": 12},
  "appDeviceRouting": {"com.a": "uid-1"},
  "appDeviceSelectionMode": {"com.a": "multi", "com.b": "nonsense"},
  "appSelectedDeviceUIDs": {"com.a": ["uid-1", "uid-2"]},
  "pinnedApps": ["com.pin", "com.ign"],
  "pinnedAppInfo": {"com.pin": {"persistenceIdentifier": "com.pin", "displayName": "Pin", "bundleID": "com.pin"},
                    "com.ign": {"persistenceIdentifier": "com.ign", "displayName": "Ign", "bundleID": "com.ign"}},
  "ignoredApps": ["com.ign"],
  "ignoredAppInfo": {"com.ign": {"persistenceIdentifier": "com.ign", "displayName": "Ign", "bundleID": "com.ign"}},
  "deviceAutoEQ": {"uid-1": {"profileID": "p1", "isEnabled": true}},
  "favoriteAutoEQProfiles": ["p1", "p2"],
  "autoEQPreampEnabled": false,
  "userEQPresets": [{"id": "\(presetID)", "name": "Bass", "settings": {"bandGains": [3,3,0,0,0,0,0,0,0,0], "isEnabled": true}, "createdAt": 1000}, "garbage"],
  "outputDevicePriority": ["uid-2", "uid-1"],
  "inputDevicePriority": ["in-1"],
  "hiddenOutputDeviceUIDs": ["uid-9"],
  "hiddenInputDeviceUIDs": ["in-9"],
  "deviceIconOverrides": {"uid-1": "hifispeaker"},
  "deviceVolumeTierOverride": {"uid-1": "software", "uid-2": "bogus"},
  "ddcVolumes": {"uid-d": 40, "uid-x": 400},
  "ddcMuteStates": {"uid-d": true},
  "ddcSavedVolumes": {"uid-d": 55},
  "softwareDeviceVolumes": {"uid-s": 0.6},
  "softwareDeviceMuteStates": {"uid-s": false},
  "softwareDeviceSavedVolumes": {"uid-s": 0.7},
  "lockedInputDeviceUID": "in-1",
  "preferredInputDeviceUID": "in-1",
  "futureKey": {"anything": [1,2,3]},
  "appSettings": {
    "menuBarIconStyle": "Waveform",
    "popupSize": "compact",
    "appearance": "dark",
    "hudStyle": "classic",
    "volumeHotkeyStep": "fine",
    "defaultNewAppVolume": 0.8,
    "loudnessCompensationEnabled": true,
    "loudnessEqualizationEnabled": true,
    "mediaKeyControlEnabled": false,
    "lockInputDevice": true,
    "launchAtLogin": true,
    "customShortcuts": {"togglePopup": {"keyCode": 40, "modifiers": 256}}
  }
}
"""

private func fixtureData(_ name: String) throws -> Data {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("Fixtures/\(name).json")
    return try Data(contentsOf: url)
}

private func makeDirs() throws -> (root: URL, src: URL, dst: URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("ft-import-\(UUID().uuidString)")
    let src = root.appendingPathComponent("FineTune")
    let dst = root.appendingPathComponent("BetterTune")
    try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
    return (root, src, dst)
}

private func write(_ s: String, _ url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(s.utf8).write(to: url)
}

@Suite("FineTuneImporter — parsing")
struct FineTuneImporterParsingTests {

    @Test("Maps every supported field from a full file")
    func fullMapping() throws {
        let p = try FineTuneImporter.parse(Data(fullJSON.utf8))
        #expect(p.sourceVersion == 12)
        #expect(p.appVolumes == ["com.a": 0.5, "com.big": 1.0])        // negative dropped, >1 clamped
        #expect(p.appBoosts == ["com.a": 2.0])                           // invalid boost dropped
        #expect(p.appMutes == ["com.a": true])
        #expect(p.appEQSettings.keys.sorted() == ["com.a"])
        #expect(p.appDeviceRouting == ["com.a": "uid-1"])
        #expect(p.appDeviceSelectionMode == ["com.a": .multi])
        #expect(p.appSelectedDeviceUIDs == ["com.a": ["uid-1", "uid-2"]])
        #expect(p.deviceAutoEQ["uid-1"]?.profileID == "p1")
        #expect(p.favoriteAutoEQProfiles == ["p1", "p2"])
        #expect(p.autoEQPreampEnabled == false)
        #expect(p.userEQPresets.count == 1)
        #expect(p.userEQPresets.first?.name == "Bass")
        #expect(p.outputDevicePriority == ["uid-2", "uid-1"])
        #expect(p.inputDevicePriority == ["in-1"])
        #expect(p.hiddenOutputDeviceUIDs == ["uid-9"])
        #expect(p.hiddenInputDeviceUIDs == ["in-9"])
        #expect(p.deviceIconOverrides == ["uid-1": "hifispeaker"])
        #expect(p.deviceVolumeTierOverride == ["uid-1": .software])
        #expect(p.ddcVolumes == ["uid-d": 40])
        #expect(p.ddcMuteStates == ["uid-d": true])
        #expect(p.ddcSavedVolumes == ["uid-d": 55])
        #expect(p.softwareDeviceVolumes == ["uid-s": 0.6])
        #expect(p.softwareDeviceSavedVolumes == ["uid-s": 0.7])
    }

    @Test("App settings: mapped fields set")
    func appSettingsMapping() throws {
        let a = try FineTuneImporter.parse(Data(fullJSON.utf8)).appSettings
        #expect(a.menuBarIconStyle == .waveform)
        #expect(a.popupSize == .compact)
        #expect(a.appearance == .dark)
        #expect(a.hudStyle == .classic)
        #expect(a.volumeHotkeyStep == .fine)
        #expect(a.defaultNewAppVolume == 0.8)
        #expect(a.loudnessCompensationEnabled == true)
        #expect(a.loudnessEqualizationEnabled == true)
        #expect(a.mediaKeyControlEnabled == false)
        #expect(a.customShortcuts?["togglePopup"] == ShortcutCodable(keyCode: 40, modifiers: 256))
    }

    @Test("Ignored apps are not also pinned")
    func ignoredWinsOverPinned() throws {
        let p = try FineTuneImporter.parse(Data(fullJSON.utf8))
        #expect(p.ignoredApps == ["com.ign"])
        #expect(p.pinnedApps == ["com.pin"])
        #expect(p.pinnedAppInfo.keys.sorted() == ["com.pin"])
    }

    @Test("Versions 9 to 12 parse", arguments: [9, 10, 11, 12])
    func supportedVersions(_ v: Int) throws {
        let p = try FineTuneImporter.parse(Data("{\"version\": \(v), \"appVolumes\": {\"x\": 0.3}}".utf8))
        #expect(p.appVolumes == ["x": 0.3])
        #expect(p.sourceVersion == v)
    }

    @Test("Unsupported versions throw; missing version is treated as 9")
    func unsupportedVersions() throws {
        #expect(throws: FineTuneImportError.unsupportedVersion(13)) {
            try FineTuneImporter.parse(Data("{\"version\": 13}".utf8))
        }
        #expect(throws: FineTuneImportError.unsupportedVersion(4)) {
            try FineTuneImporter.parse(Data("{\"version\": 4}".utf8))
        }
        let p = try FineTuneImporter.parse(Data("{\"appMutes\": {\"x\": true}}".utf8))
        #expect(p.sourceVersion == 9)
    }

    @Test("Corrupt or non-object JSON throws")
    func corrupt() {
        #expect(throws: FineTuneImportError.corrupt) { try FineTuneImporter.parse(Data("{not json".utf8)) }
        #expect(throws: FineTuneImportError.corrupt) { try FineTuneImporter.parse(Data("[1,2]".utf8)) }
        #expect(throws: FineTuneImportError.corrupt) { try FineTuneImporter.parse(Data()) }
    }

    @Test("Partial file: a wrong type in one key does not affect the others")
    func partial() throws {
        let json = """
        {"version": 11, "appVolumes": "oops", "appMutes": {"x": true}, "appSettings": {"hudStyle": 5, "popupSize": "spacious"}}
        """
        let p = try FineTuneImporter.parse(Data(json.utf8))
        #expect(p.appVolumes.isEmpty)
        #expect(p.appMutes == ["x": true])
        #expect(p.appSettings.hudStyle == nil)
        #expect(p.appSettings.popupSize == .spacious)
    }

    @Test("Bundled v10 and v11 fixtures parse")
    func bundledFixtures() throws {
        let v10 = try FineTuneImporter.parse(try fixtureData("settings-v10"))
        #expect(v10.sourceVersion == 10)
        #expect(v10.appSettings.menuBarIconStyle == .default)
        let v11 = try FineTuneImporter.parse(try fixtureData("settings-v11"))
        #expect(v11.sourceVersion == 11)
        #expect(v11.deviceVolumeTierOverride == ["uid-usb-interface": .software, "uid-external-display": .ddc])
        #expect(v11.softwareDeviceVolumes == ["uid-usb-interface": 0.6])
        #expect(v11.appSettings.mediaKeyControlEnabled == true)
        #expect(v11.appSettings.hudStyle == .tahoe)
    }

    @Test("load(from:) reports a missing file")
    func missingFile() throws {
        let dirs = try makeDirs()
        defer { try? FileManager.default.removeItem(at: dirs.root) }
        #expect(!FineTuneImporter.isAvailable(sourceDirectory: dirs.src))
        #expect(throws: FineTuneImportError.notFound) { try FineTuneImporter.load(from: dirs.src) }
    }
}

@Suite("FineTuneImporter — apply")
@MainActor
struct FineTuneImporterApplyTests {

    private func manager() throws -> (SettingsManager, URL) {
        let dirs = try makeDirs()
        return (SettingsManager(directory: dirs.dst), dirs.root)
    }

    @Test("Applies per-app, device and app settings; never imports lockInputDevice")
    func apply() throws {
        let (m, root) = try manager()
        defer { try? FileManager.default.removeItem(at: root) }
        let summary = m.applyFineTuneImport(try FineTuneImporter.parse(Data(fullJSON.utf8)))

        #expect(m.getVolume(for: "com.a") == 0.5)
        #expect(m.getBoost(for: "com.a") == .x2)
        #expect(m.getMute(for: "com.a") == true)
        #expect(m.getDeviceRouting(for: "com.a") == "uid-1")
        #expect(m.getDeviceSelectionMode(for: "com.a") == .multi)
        #expect(m.getSelectedDeviceUIDs(for: "com.a") == ["uid-1", "uid-2"])
        #expect(m.getAutoEQSelection(for: "uid-1")?.profileID == "p1")
        #expect(m.isAutoEQFavorite(id: "p2"))
        #expect(m.autoEQPreampEnabled == false)
        #expect(m.getUserPresets().count == 1)
        #expect(m.getDDCVolume(for: "uid-d") == 40)
        #expect(m.getSoftwareDeviceVolume(for: "uid-s") == 0.6)
        #expect(m.getDeviceVolumeTierOverride(for: "uid-1") == .software)
        #expect(m.getDeviceIconOverride(for: "uid-1") == "hifispeaker")
        #expect(m.isPinned("com.pin"))

        #expect(m.appSettings.menuBarIconStyle == .waveform)
        #expect(m.appSettings.popupSize == .compact)
        #expect(m.appSettings.defaultNewAppVolume == 0.8)
        #expect(m.appSettings.loudnessCompensationEnabled)
        #expect(!m.appSettings.mediaKeyControlEnabled)
        #expect(m.appSettings.customShortcuts["togglePopup"] != nil)
        #expect(m.appSettings.lockInputDevice == false)
        #expect(m.appSettings.launchAtLogin == false)
        #expect(m.lockedInputDeviceUID == nil)
        #expect(m.preferredInputDeviceUID == nil)

        #expect(summary.appCount == 2)
        #expect(summary.presetCount == 1)
        #expect(summary.directAppCount == 1)
        #expect(summary.pinnedAppCount == 1)
        #expect(summary.appSettingsImported)
    }

    @Test("Ignored apps become direct: ignored, unpinned, opt-out cleared")
    func ignoredBecomesDirect() throws {
        let (m, root) = try manager()
        defer { try? FileManager.default.removeItem(at: root) }
        m.pinApp("com.ign", info: PinnedAppInfo(persistenceIdentifier: "com.ign", displayName: "Ign", bundleID: nil))
        m.addDirectAppOptOut("com.ign")
        m.applyFineTuneImport(try FineTuneImporter.parse(Data(fullJSON.utf8)))
        #expect(m.isIgnored("com.ign"))
        #expect(!m.isPinned("com.ign"))
        #expect(!m.isDirectAppOptOut("com.ign"))
        #expect(m.getIgnoredAppInfo().first?.displayName == "Ign")
    }

    @Test("Keeps BetterTune-only settings and unrelated apps")
    func keepsBetterTuneState() throws {
        let (m, root) = try manager()
        defer { try? FileManager.default.removeItem(at: root) }
        m.setVolume(for: "com.mine", to: 0.2)
        m.setMasterVolume(0.4)
        var s = m.appSettings
        s.ioBufferFrames = 128
        m.appSettings = s
        m.applyFineTuneImport(try FineTuneImporter.parse(Data(fullJSON.utf8)))
        #expect(m.getVolume(for: "com.mine") == 0.2)
        #expect(m.appSettings.ioBufferFrames == 128)
    }

    @Test("Replaces matching per-app values")
    func replacesMatching() throws {
        let (m, root) = try manager()
        defer { try? FileManager.default.removeItem(at: root) }
        m.setVolume(for: "com.a", to: 0.9)
        m.applyFineTuneImport(try FineTuneImporter.parse(Data(fullJSON.utf8)))
        #expect(m.getVolume(for: "com.a") == 0.5)
    }

    @Test("Priority: imported order first, existing extras appended")
    func priorityMerge() throws {
        let (m, root) = try manager()
        defer { try? FileManager.default.removeItem(at: root) }
        m.setDevicePriorityOrder(["uid-1", "uid-extra"])
        m.applyFineTuneImport(try FineTuneImporter.parse(Data(fullJSON.utf8)))
        #expect(m.devicePriorityOrder == ["uid-2", "uid-1", "uid-extra"])
    }

    @Test("Re-import is idempotent")
    func idempotent() throws {
        let (m, root) = try manager()
        defer { try? FileManager.default.removeItem(at: root) }
        let p = try FineTuneImporter.parse(Data(fullJSON.utf8))
        m.applyFineTuneImport(p)
        let presets1 = m.getUserPresets()
        let priority1 = m.devicePriorityOrder
        m.applyFineTuneImport(p)
        #expect(m.getUserPresets() == presets1)
        #expect(m.getUserPresets().count == 1)
        #expect(m.devicePriorityOrder == priority1)
        #expect(m.getIgnoredAppInfo().count == 1)
        #expect(m.getPinnedAppInfo().count == 1)
    }

    @Test("Preset with the same name but a different id is renamed, not dropped")
    func presetNameCollision() throws {
        let (m, root) = try manager()
        defer { try? FileManager.default.removeItem(at: root) }
        m.createUserPreset(name: "Bass", settings: EQSettings())
        m.applyFineTuneImport(try FineTuneImporter.parse(Data(fullJSON.utf8)))
        #expect(m.getUserPresets().map(\.name).sorted() == ["Bass", "Bass (2)"])
    }

    @Test("Empty payload changes nothing and reports nothing")
    func emptyPayload() throws {
        let (m, root) = try manager()
        defer { try? FileManager.default.removeItem(at: root) }
        let summary = m.applyFineTuneImport(FineTuneImportPayload())
        #expect(summary.isEmpty)
        #expect(m.appSettings == AppSettings())
    }

    @Test("performImport marks completion and copies files; failure leaves state untouched")
    func performImport() throws {
        let dirs = try makeDirs()
        defer { try? FileManager.default.removeItem(at: dirs.root) }
        let m = SettingsManager(directory: dirs.dst)
        try write("{not json", FineTuneImporter.settingsFileURL(in: dirs.src))
        #expect(throws: FineTuneImportError.corrupt) {
            try FineTuneImporter.performImport(settings: m, source: dirs.src, destination: dirs.dst)
        }
        #expect(!m.fineTuneImportCompleted)

        try write(fullJSON, FineTuneImporter.settingsFileURL(in: dirs.src))
        try write("Preamp: -3 dB", dirs.src.appendingPathComponent("AutoEQ/p1.txt"))
        let summary = try FineTuneImporter.performImport(settings: m, source: dirs.src, destination: dirs.dst)
        #expect(m.fineTuneImportCompleted)
        #expect(summary.autoEQFilesCopied == 1)
        #expect(FileManager.default.fileExists(atPath: dirs.dst.appendingPathComponent("AutoEQ/p1.txt").path))
    }
}

@Suite("FineTuneImporter — file copy and first launch")
struct FineTuneImporterFileTests {

    @Test("Copies txt, name and fetched files; ignores other files")
    func copies() throws {
        let dirs = try makeDirs()
        defer { try? FileManager.default.removeItem(at: dirs.root) }
        try write("a", dirs.src.appendingPathComponent("AutoEQ/p1.txt"))
        try write("Name 1", dirs.src.appendingPathComponent("AutoEQ/p1.name"))
        try write("x", dirs.src.appendingPathComponent("AutoEQ/readme.md"))
        try write("f", dirs.src.appendingPathComponent("AutoEQ/fetched/f1.txt"))
        let n = FineTuneImporter.copyAutoEQFiles(from: dirs.src, to: dirs.dst)
        #expect(n == 2)
        let fm = FileManager.default
        #expect(fm.fileExists(atPath: dirs.dst.appendingPathComponent("AutoEQ/p1.txt").path))
        #expect(fm.fileExists(atPath: dirs.dst.appendingPathComponent("AutoEQ/p1.name").path))
        #expect(fm.fileExists(atPath: dirs.dst.appendingPathComponent("AutoEQ/fetched/f1.txt").path))
        #expect(!fm.fileExists(atPath: dirs.dst.appendingPathComponent("AutoEQ/readme.md").path))
    }

    @Test("Never overwrites existing files, and a second run copies nothing")
    func noOverwrite() throws {
        let dirs = try makeDirs()
        defer { try? FileManager.default.removeItem(at: dirs.root) }
        try write("from finetune", dirs.src.appendingPathComponent("AutoEQ/p1.txt"))
        try write("mine", dirs.dst.appendingPathComponent("AutoEQ/p1.txt"))
        try write("new", dirs.src.appendingPathComponent("AutoEQ/p2.txt"))
        #expect(FineTuneImporter.copyAutoEQFiles(from: dirs.src, to: dirs.dst) == 1)
        let kept = try String(contentsOf: dirs.dst.appendingPathComponent("AutoEQ/p1.txt"), encoding: .utf8)
        #expect(kept == "mine")
        #expect(FineTuneImporter.copyAutoEQFiles(from: dirs.src, to: dirs.dst) == 0)
    }

    @Test("Missing AutoEQ folder is a no-op")
    func missingSource() throws {
        let dirs = try makeDirs()
        defer { try? FileManager.default.removeItem(at: dirs.root) }
        #expect(FineTuneImporter.copyAutoEQFiles(from: dirs.src, to: dirs.dst) == 0)
        #expect(!FileManager.default.fileExists(atPath: dirs.dst.path))
    }

    @Test("isFirstLaunch follows the settings file")
    func firstLaunch() throws {
        let dirs = try makeDirs()
        defer { try? FileManager.default.removeItem(at: dirs.root) }
        #expect(FineTuneImporter.isFirstLaunch(destination: dirs.dst))
        try write("{}", FineTuneImporter.settingsFileURL(in: dirs.dst))
        #expect(!FineTuneImporter.isFirstLaunch(destination: dirs.dst))
    }

    @Test("Summary lines pluralise and skip zero counts")
    func summaryLines() {
        var s = FineTuneImportSummary()
        #expect(s.isEmpty)
        s.appCount = 1
        s.presetCount = 2
        s.directAppCount = 1
        #expect(s.lines(enLocale) == ["1 app with volume, EQ or routing", "2 EQ presets", "1 ignored app now direct"])
    }
}

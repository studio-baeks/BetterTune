// FineTune/Models/AudioApp.swift
import AppKit
import AudioToolbox

struct AudioApp: Identifiable, Hashable {
    let id: pid_t
    let processObjectIDs: [AudioObjectID]
    let name: String
    let icon: NSImage
    let bundleID: String?
    let isHelperBacked: Bool

    init(
        id: pid_t,
        processObjectIDs: [AudioObjectID],
        name: String,
        icon: NSImage,
        bundleID: String?,
        isHelperBacked: Bool = false
    ) {
        self.id = id
        self.processObjectIDs = processObjectIDs
        self.name = name
        self.icon = icon
        self.bundleID = bundleID
        self.isHelperBacked = isHelperBacked
    }

    /// BetterTune: the daemon that plays macOS alert sounds, handled as a source of its own.
    static let alertSourceIdentifier = "systemsoundserverd"

    static func alertSource(pid: pid_t, objectIDs: [AudioObjectID] = []) -> AudioApp {
        AudioApp(
            id: pid,
            processObjectIDs: objectIDs,
            name: l10n("Alert Sounds"),
            icon: NSImage(systemSymbolName: "bell.fill", accessibilityDescription: nil) ?? NSImage(),
            bundleID: alertSourceIdentifier
        )
    }

    var isAlertSource: Bool { bundleID == Self.alertSourceIdentifier }

    /// BetterTune: system voices (Siri, dictation, speech synthesis, Voice Control). They are tapped
    /// while they speak so their sound reaches every group member, but never listed as apps.
    static let systemVoicePrefixes = [
        "com.apple.siri", "com.apple.Siri", "com.apple.assistant", "com.apple.speech.",
        "com.apple.dictation", "com.apple.VoiceControl", "com.apple.voicecontrol",
    ]

    var isSystemVoice: Bool {
        guard let bundleID else { return false }
        return Self.systemVoicePrefixes.contains { bundleID.hasPrefix($0) }
    }

    var persistenceIdentifier: String {
        bundleID ?? "name:\(name)"
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    static func == (lhs: AudioApp, rhs: AudioApp) -> Bool {
        lhs.id == rhs.id
    }
}

// FineTune/Shortcuts/ShortcutAction.swift
import Foundation

/// Actions that can be bound to a user-recordable global keyboard shortcut.
///
/// Adding a new action here is a single enum case + a corresponding arm
/// in `ShortcutsRegistry.dispatch(_:)`. The `rawValue` is the persistence key
/// in `AppSettings.customShortcuts` and must be stable across releases.
enum ShortcutAction: String, CaseIterable, Codable, Sendable {
    case togglePopup
    case targetAppVolumeUp = "frontmostAppVolumeUp"
    case targetAppVolumeDown = "frontmostAppVolumeDown"
    case targetAppMuteToggle = "frontmostAppMuteToggle"
    case toggleOutputGroup
    case nextOutputGroup
    case togglePerformanceMode
    case toggleMetronome

    func displayName(_ locale: Locale) -> String {
        switch self {
        case .togglePopup: l10n("Toggle BetterTune Popup", locale)
        case .targetAppVolumeUp: l10n("App Volume Up", locale)
        case .targetAppVolumeDown: l10n("App Volume Down", locale)
        case .targetAppMuteToggle: l10n("App Mute", locale)
        case .toggleOutputGroup: l10n("Toggle Output Group", locale)
        case .nextOutputGroup: l10n("Next Output Group", locale)
        case .togglePerformanceMode: l10n("Toggle Performance Mode", locale)
        case .toggleMetronome: l10n("Toggle Metronome", locale)
        }
    }

    /// Whether holding the chord should keep firing the action while held,
    /// matching macOS media-key auto-repeat. Toggles must not repeat
    /// (would flip-flop state every interval).
    var supportsRepeat: Bool {
        switch self {
        case .targetAppVolumeUp, .targetAppVolumeDown: true
        case .togglePopup, .targetAppMuteToggle, .toggleOutputGroup, .nextOutputGroup, .togglePerformanceMode, .toggleMetronome: false
        }
    }
}

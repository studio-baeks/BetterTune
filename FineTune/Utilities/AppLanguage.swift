// FineTune/Utilities/AppLanguage.swift
// BetterTune: the interface language of the menu bar popup and of the Settings window, chosen
// separately and applied live (no relaunch).
import Foundation
import SwiftUI

/// Follow macOS, or pin English or Korean. "Follow macOS" is the process language, which already
/// honours macOS's per-app language setting (System Settings › General › Language & Region).
nonisolated enum AppLanguage: String, CaseIterable, Identifiable, Codable, Sendable {
    case system
    case english = "en"
    case korean = "ko"

    var id: String { rawValue }

    /// Language names are written in their own language, as macOS does. "Follow macOS" is a
    /// phrase of the surface the row is on, so it takes that surface's locale.
    func title(in locale: Locale) -> String {
        switch self {
        case .system: l10n("Follow macOS", locale)
        case .english: "English"
        case .korean: "한국어"
        }
    }

    /// The locale the surface runs in. `.system` is the process language, never the region.
    var locale: Locale {
        switch self {
        case .system: L10n.processLocale
        case .english: Locale(identifier: "en")
        case .korean: Locale(identifier: "ko")
        }
    }
}

/// Looks code-built strings up in the `<lang>.lproj` of the app bundle, so a window can show a
/// language other than the process language. SwiftUI literals follow `\.locale` by themselves.
nonisolated enum L10n {
    /// The language this process localizes in (what Bundle.main picks).
    static let processLocale = Locale(identifier: Bundle.main.preferredLocalizations.first ?? "en")

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: Bundle?] = [:]
    nonisolated(unsafe) private static var popupLocale = processLocale

    /// What strings made by non-view code (notifications, stored errors) are written in.
    /// SettingsManager keeps it in step with the popup language setting.
    static var popup: Locale {
        get { lock.withLock { popupLocale } }
        set { lock.withLock { popupLocale = newValue } }
    }

    /// The lproj bundle of a locale's language, nil when Bundle.main already is that language.
    static func bundle(for locale: Locale) -> Bundle? {
        let code = locale.language.languageCode?.identifier ?? "en"
        if code == processLocale.language.languageCode?.identifier { return nil }
        return lock.withLock {
            if let hit = cache[code] { return hit }
            let bundle = Bundle.main.path(forResource: code, ofType: "lproj").flatMap { Bundle(path: $0) }
            cache[code] = .some(bundle)
            return bundle
        }
    }

    static func string(_ resource: LocalizedStringResource, _ locale: Locale) -> String {
        // The process language needs no lookup of its own (and this path is hot: the HUD runs it per key repeat).
        guard let bundle = bundle(for: locale) else { return String(localized: resource) }
        // A resource's bundle cannot be changed, so look its key and arguments up in the cached
        // lproj bundle directly (going through `.atURL` re-resolved the bundle on every call,
        // about 6x slower, and the HUD runs this per key repeat when the popup language is not
        // the process language).
        return String(localized: resource.defaultValue, table: resource.table, bundle: bundle, locale: locale)
    }

    /// The one entry with a named key, "output.followDefault" (English "Default").
    static func followDefaultOutput(_ locale: Locale) -> String {
        String(localized: "output.followDefault", defaultValue: "Default", bundle: bundle(for: locale) ?? .main, locale: locale)
    }
}

/// `String(localized:)` in a chosen language. Format placeholders work as they do there.
nonisolated func l10n(_ resource: LocalizedStringResource, _ locale: Locale = L10n.popup) -> String {
    L10n.string(resource, locale)
}

/// The two places the interface language is chosen separately.
enum UISurface {
    /// The menu bar popup, its menus, the HUD and notifications.
    case popup
    /// The Settings window, the Starter window and alerts raised from Settings.
    case settings
}

/// Sets the surface's language on a window root; it follows the setting live.
private struct UILanguageModifier: ViewModifier {
    let settings: SettingsManager
    let surface: UISurface

    func body(content: Content) -> some View {
        let app = settings.appSettings
        content.environment(\.locale, (surface == .popup ? app.popupLanguage : app.settingsLanguage).locale)
    }
}

extension View {
    func uiLanguage(_ surface: UISurface, _ settings: SettingsManager) -> some View {
        modifier(UILanguageModifier(settings: settings, surface: surface))
    }
}

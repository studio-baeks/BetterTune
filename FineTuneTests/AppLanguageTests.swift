// FineTuneTests/AppLanguageTests.swift
import Foundation
import Testing
@testable import FineTune

/// English, for tests that compare against the catalog keys.
let enLocale = Locale(identifier: "en")

@Suite("App language")
@MainActor
struct AppLanguageTests {
    static let en = Locale(identifier: "en")
    static let ko = Locale(identifier: "ko")

    @Test("code-built strings resolve in the asked language, whatever the process language is")
    func helperResolvesPerLocale() {
        #expect(l10n("Quit", Self.en) == "Quit")
        #expect(l10n("Quit", Self.ko) == "종료")
        #expect(l10n("Settings", Self.ko) == "설정")
    }

    @Test("format placeholders survive the lookup")
    func placeholders() {
        let count = 3
        #expect(l10n("\(count) devices", Self.en) == "3 devices")
        let korean = l10n("\(count) devices", Self.ko)
        #expect(korean.contains("3") && korean != "3 devices")
    }

    @Test("the language rows' own names")
    func titles() {
        #expect(AppLanguage.korean.title(in: Self.en) == "한국어")
        #expect(AppLanguage.english.title(in: Self.ko) == "English")
        #expect(AppLanguage.system.title(in: Self.ko) == "macOS 설정 따르기")
        #expect(AppLanguage.system.title(in: Self.en) == "Follow macOS")
        #expect(AppLanguage.system.locale == L10n.processLocale)
    }

    @Test("both choices default to Follow macOS, decode leniently and round-trip")
    func settingsFields() throws {
        #expect(AppSettings().popupLanguage == .system && AppSettings().settingsLanguage == .system)
        let old = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        #expect(old.popupLanguage == .system && old.settingsLanguage == .system)
        let bad = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"popupLanguage":"xx","settingsLanguage":7}"#.utf8))
        #expect(bad.popupLanguage == .system && bad.settingsLanguage == .system)
        var s = AppSettings()
        s.popupLanguage = .english
        s.settingsLanguage = .korean
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s))
        #expect(back.popupLanguage == .english && back.settingsLanguage == .korean)
    }

    @Test("the popup language reaches code that has no view (notifications, stored errors)")
    func popupLocaleFollowsSettings() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lang-\(UUID().uuidString)")
        let manager = SettingsManager(directory: dir)
        manager.appSettings.popupLanguage = .korean
        #expect(l10n("Quit") == "종료")
        manager.appSettings.popupLanguage = .english
        #expect(l10n("Quit") == "Quit")
        manager.appSettings.popupLanguage = .system
        #expect(L10n.popup == L10n.processLocale)
    }

    @Test("the app no longer writes AppleLanguages")
    func noProcessLanguageOverride() {
        let before = UserDefaults.standard.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "")?["AppleLanguages"]
        let manager = SettingsManager(directory: FileManager.default.temporaryDirectory.appendingPathComponent("lang-\(UUID().uuidString)"))
        manager.appSettings.settingsLanguage = .korean
        let after = UserDefaults.standard.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "")?["AppleLanguages"]
        #expect(String(describing: before) == String(describing: after))
    }
}

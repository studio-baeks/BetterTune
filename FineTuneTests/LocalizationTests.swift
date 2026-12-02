// FineTuneTests/LocalizationTests.swift
// Korean localization guard: every catalog key has a finished Korean translation with the same
// placeholders, the catalog is built into the app, and the main views do not bypass it with
// plain string literals.

import Foundation
import Testing
@testable import FineTune

@Suite("Localization")
struct LocalizationTests {
    private static let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    private static let sourceRoot = repoRoot.appendingPathComponent("FineTune")

    private typealias Catalog = [String: [String: Any]]

    private static func loadCatalog(_ name: String) throws -> Catalog {
        let data = try Data(contentsOf: sourceRoot.appendingPathComponent(name))
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return (json?["strings"] as? Catalog) ?? [:]
    }

    /// All `stringUnit`s of one localization (plain, plural variations and substitutions).
    private static func units(of localization: [String: Any]) -> [[String: Any]] {
        var out: [[String: Any]] = []
        if let unit = localization["stringUnit"] as? [String: Any] { out.append(unit) }
        if let variations = localization["variations"] as? [String: Any] {
            for (_, group) in variations {
                for (_, entry) in (group as? [String: Any]) ?? [:] {
                    out += units(of: entry as? [String: Any] ?? [:])
                }
            }
        }
        if let substitutions = localization["substitutions"] as? [String: Any] {
            for (_, sub) in substitutions { out += units(of: sub as? [String: Any] ?? [:]) }
        }
        return out
    }

    private static func specifiers(_ s: String) -> [String] {
        let regex = try! NSRegularExpression(pattern: "%(?:\\d+\\$)?(?:\\.\\d+)?(@|lld|ld|d|u|f|lf)")
        return regex.matches(in: s, range: NSRange(s.startIndex..., in: s)).map {
            String(s[Range($0.range(at: 1), in: s)!])
        }.sorted()
    }

    // MARK: - Catalog

    @Test("every Localizable key has a translated Korean string with matching placeholders")
    func koreanComplete() throws {
        let catalog = try Self.loadCatalog("Localizable.xcstrings")
        #expect(catalog.count > 400)
        for (key, entry) in catalog where !key.isEmpty {
            if (entry["shouldTranslate"] as? Bool) == false { continue }
            #expect(entry["extractionState"] as? String != "stale", "stale: \(key)")
            let localizations = entry["localizations"] as? [String: Any] ?? [:]
            guard let ko = localizations["ko"] as? [String: Any] else {
                Issue.record("missing ko: \(key)")
                continue
            }
            let units = Self.units(of: ko)
            #expect(!units.isEmpty, "no ko unit: \(key)")
            let hasSubstitutions = ko["substitutions"] != nil
            for unit in units {
                #expect(unit["state"] as? String == "translated", "ko not translated: \(key)")
                let value = unit["value"] as? String ?? ""
                #expect(!value.isEmpty, "empty ko: \(key)")
                if !hasSubstitutions {
                    #expect(Self.specifiers(value) == Self.specifiers(key), "placeholder mismatch: \(key) -> \(value)")
                }
            }
        }
    }

    @Test("InfoPlist catalog has Korean permission texts")
    func infoPlistKorean() throws {
        let catalog = try Self.loadCatalog("InfoPlist.xcstrings")
        for key in ["NSAudioCaptureUsageDescription", "NSMicrophoneUsageDescription", "NSBluetoothAlwaysUsageDescription"] {
            let ko = ((catalog[key]?["localizations"] as? [String: Any])?["ko"] as? [String: Any]) ?? [:]
            #expect(!Self.units(of: ko).isEmpty, "missing ko: \(key)")
        }
    }

    @Test("Korean is a known region and a bundle localization")
    func regions() throws {
        let project = try String(contentsOf: Self.repoRoot.appendingPathComponent("FineTune.xcodeproj/project.pbxproj"), encoding: .utf8)
        #expect(project.contains("knownRegions = (\n\t\t\t\ten,\n\t\t\t\tko,"))
        let plist = try String(contentsOf: Self.sourceRoot.appendingPathComponent("Info.plist"), encoding: .utf8)
        #expect(plist.contains("<key>CFBundleLocalizations</key>") && plist.contains("<string>ko</string>"))
    }

    @Test("the built app ships the Korean strings")
    func builtIn() throws {
        #expect(Bundle.main.localizations.contains("ko"))
        let path = try #require(Bundle.main.path(forResource: "Localizable", ofType: "strings", inDirectory: nil, forLocalization: "ko"))
        let table = try #require(NSDictionary(contentsOfFile: path) as? [String: String])
        #expect(table["Quit"] == "종료")
        #expect(table["Settings"] == "설정")
    }

    // MARK: - No bypass

    /// Swift string literals (raw source text between the quotes) that follow `prefix` in `line`.
    private static func literals(after prefix: String, in line: String) -> [String] {
        var out: [String] = []
        var search = line.startIndex
        while let r = line.range(of: prefix, range: search..<line.endIndex) {
            search = r.upperBound
            var i = r.upperBound
            var text = ""
            var closed = false
            while i < line.endIndex {
                let c = line[i]
                if c == "\\" {
                    let next = line.index(after: i)
                    guard next < line.endIndex else { break }
                    if line[next] == "(" {
                        // Interpolation: skip to the matching parenthesis (nested string literals included).
                        var depth = 0
                        var j = next
                        var inString = false
                        while j < line.endIndex {
                            let d = line[j]
                            if inString {
                                if d == "\\" { j = line.index(after: j) } else if d == "\"" { inString = false }
                            } else if d == "\"" { inString = true }
                            else if d == "(" { depth += 1 }
                            else if d == ")" { depth -= 1; if depth == 0 { break } }
                            if j < line.endIndex { j = line.index(after: j) }
                        }
                        text += "%@"
                        i = j < line.endIndex ? line.index(after: j) : line.endIndex
                        continue
                    }
                    switch line[next] {
                    case "\"": text += "\""
                    case "n": text += "\n"
                    case "u":
                        // \u{2192}
                        if let close = line[next...].firstIndex(of: "}"),
                           let open = line[next...].firstIndex(of: "{"),
                           let code = UInt32(line[line.index(after: open)..<close], radix: 16),
                           let scalar = Unicode.Scalar(code) {
                            text.unicodeScalars.append(scalar)
                            i = line.index(after: close)
                            continue
                        }
                    default: text.append(line[next])
                    }
                    i = line.index(after: next)
                    continue
                }
                if c == "\"" { closed = true; break }
                text.append(c)
                i = line.index(after: i)
            }
            if closed { out.append(text) }
        }
        return out
    }

    private static func normalized(_ s: String) -> String {
        let regex = try! NSRegularExpression(pattern: "%(?:\\d+\\$)?(?:\\.\\d+)?(?:@|lld|ld|d|u|f|lf)")
        let single = s.replacingOccurrences(of: "%%", with: "%")
        return regex.stringByReplacingMatches(in: single, range: NSRange(single.startIndex..., in: single), withTemplate: "%@")
    }

    private static func swiftFiles(under dir: String) -> [URL] {
        let base = sourceRoot.appendingPathComponent(dir)
        let files = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        return files.filter { $0.pathExtension == "swift" }
    }

    @Test("literals of user-facing view APIs are catalog keys")
    func viewLiteralsAreKeys() throws {
        let keys = Set(try Self.loadCatalog("Localizable.xcstrings").keys.map(Self.normalized))
        let prefixes = [
            "Text(\"", "Button(\"", "Label(\"", "Toggle(\"", "TextField(\"", "Picker(\"", "Menu(\"",
            ".help(\"", ".accessibilityLabel(\"", ".accessibilityHint(\"", "SectionHeader(title: \"",
            "SettingsSection(\"", "SettingsRow(\"", "PanelLabel(\"", "PanelNote(text: \"", "GroupActionLink(title: \"",
        ]
        var checked = 0
        for file in Self.swiftFiles(under: "Views") {
            let text = try String(contentsOf: file, encoding: .utf8)
            for (n, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let l = String(line)
                if l.trimmingCharacters(in: .whitespaces).hasPrefix("//") { continue }
                for prefix in prefixes {
                    for literal in Self.literals(after: prefix, in: l) where !literal.isEmpty {
                        checked += 1
                        #expect(keys.contains(Self.normalized(literal)),
                                "\(file.lastPathComponent):\(n + 1) literal not in catalog: \(literal)")
                    }
                }
            }
        }
        #expect(checked > 150)
    }

    /// `String(localized:)` follows the process language, so a view that used it would ignore the
    /// language chosen for its window. Views use `l10n(_, locale)` (FineTune/Utilities/AppLanguage.swift).
    /// Allow-list: lines that deliberately stay in the process language.
    private static let processLanguageAllowList: [String] = []

    @Test("views do not build UI strings with String(localized:)")
    func viewsUseLocaleAwareHelper() throws {
        for file in Self.swiftFiles(under: "Views") {
            let text = try String(contentsOf: file, encoding: .utf8)
            for (n, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let l = String(line)
                if l.trimmingCharacters(in: .whitespaces).hasPrefix("//") { continue }
                guard l.contains("String(localized:") || l.contains("NSLocalizedString(") else { continue }
                if Self.processLanguageAllowList.contains(where: { l.contains($0) }) { continue }
                Issue.record("\(file.lastPathComponent):\(n + 1) uses the process language: \(l.trimmingCharacters(in: .whitespaces))")
            }
        }
    }

    @Test("alerts, notifications and errors are not plain string literals")
    func noPlainUserStrings() throws {
        let banned = [
            "messageText = \"", "informativeText = \"", "content.title = \"", "content.body = \"",
            "addButton(withTitle: \"", "lastError = \"", "panel.message = \"", "showGroupNotification(title: \"",
        ]
        let dirs = ["Audio", "Settings", "Views", "Utilities", "Shortcuts", "Coordination"]
        for dir in dirs {
            for file in Self.swiftFiles(under: dir) {
                let text = try String(contentsOf: file, encoding: .utf8)
                for (n, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                    for token in banned where line.contains(token) && !line.contains("= \"BetterTune\"") {
                        Issue.record("\(file.lastPathComponent):\(n + 1) bypasses localization: \(line.trimmingCharacters(in: .whitespaces))")
                    }
                }
            }
        }
    }
}

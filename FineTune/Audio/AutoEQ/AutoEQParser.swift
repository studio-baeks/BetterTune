// FineTune/Audio/AutoEQ/AutoEQParser.swift
import Foundation
import os

/// Parses EqualizerAPO ParametricEQ.txt files into AutoEQ profiles.
nonisolated enum AutoEQParser {
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "BetterTune", category: "AutoEQParser")

    // MARK: - Result Types

    /// A line that was not applied, with the reason (shown to the user on import).
    struct Issue: Equatable {
        let lineNumber: Int
        let text: String
        let reason: String
    }

    struct ParseResult {
        let profile: AutoEQProfile?
        let issues: [Issue]

        /// Short, human-readable list of what was skipped. Nil when nothing was.
        func issueSummary(maxItems: Int = 2) -> String? {
            guard !issues.isEmpty else { return nil }
            let shown = issues.prefix(maxItems).map { issue -> String in
                let snippet = issue.text.count > 28 ? String(issue.text.prefix(28)) + "…" : issue.text
                return "line \(issue.lineNumber) \"\(snippet)\" (\(issue.reason))"
            }
            var text = shown.joined(separator: "; ")
            if issues.count > maxItems { text += "; +\(issues.count - maxItems) more" }
            return text
        }
    }

    /// Default Q when a filter line gives neither Q nor BW (1/√2, as in EqualizerAPO).
    static let defaultQ: Double = 0.7071067811865476

    // MARK: - ParametricEQ.txt Parsing

    /// Parse an EqualizerAPO ParametricEQ.txt string into an AutoEQProfile.
    /// Returns nil if zero valid filters are found.
    /// - Parameters:
    ///   - id: Explicit ID to use. If nil, generates one (slug for fetched, UUID for imported).
    static func parse(text: String, name: String, source: AutoEQSource, id: String? = nil) -> AutoEQProfile? {
        parseDetailed(text: text, name: name, source: source, id: id).profile
    }

    /// Like `parse`, but also reports every line that was not applied.
    /// Disabled filters (`OFF`), blank lines and `#` comments are not reported.
    static func parseDetailed(text: String, name: String, source: AutoEQSource, id: String? = nil) -> ParseResult {
        var preampDB: Float = 0
        var filters: [AutoEQFilter] = []
        var issues: [Issue] = []

        let lines = text.components(separatedBy: .newlines)
        for (offset, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            let lineNumber = offset + 1
            let lower = trimmed.lowercased()

            if lower.hasPrefix("preamp:") {
                if let value = parsePreamp(trimmed) {
                    preampDB = value
                } else {
                    issues.append(Issue(lineNumber: lineNumber, text: trimmed, reason: "invalid preamp"))
                }
            } else if lower.hasPrefix("filter") {
                switch parseFilterLine(trimmed) {
                case .filter(let filter):
                    if filters.count < AutoEQProfile.maxFilters {
                        filters.append(filter)
                    } else {
                        issues.append(Issue(lineNumber: lineNumber, text: trimmed,
                                            reason: "over the \(AutoEQProfile.maxFilters)-filter limit"))
                    }
                case .disabled:
                    break
                case .invalid(let reason):
                    issues.append(Issue(lineNumber: lineNumber, text: trimmed, reason: reason))
                }
            } else {
                issues.append(Issue(lineNumber: lineNumber, text: trimmed, reason: "unsupported line"))
            }
        }

        guard !filters.isEmpty else { return ParseResult(profile: nil, issues: issues) }

        let resolvedID: String
        if let id {
            resolvedID = id
        } else {
            switch source {
            case .bundled, .fetched:
                resolvedID = slugify(name)
            case .imported:
                resolvedID = UUID().uuidString
            }
        }

        let profile = AutoEQProfile(
            id: resolvedID,
            name: name,
            source: source,
            preampDB: preampDB,
            filters: filters
        )
        return ParseResult(profile: profile, issues: issues)
    }

    // MARK: - Private Helpers

    private enum FilterLineResult {
        case filter(AutoEQFilter)
        case disabled
        case invalid(String)
    }

    /// Parse "Preamp: -6.2 dB" — handles irregular whitespace. Nil if no finite number.
    private static func parsePreamp(_ line: String) -> Float? {
        let parts = line.components(separatedBy: ":").dropFirst()
        guard let valuePart = parts.first else { return nil }
        let tokens = valuePart.split(whereSeparator: { $0.isWhitespace })
        guard let first = tokens.first, let value = Float(first), value.isFinite else { return nil }
        return max(-30, min(30, value))
    }

    /// Parse a filter line like:
    /// "Filter 1: ON PK Fc 100 Hz Gain -2.3 dB Q 1.41"
    /// "Filter 2: ON LSC Fc 105 Hz Gain 7.0 dB Q 0.71"
    /// "Filter 3: ON HP Fc 30 Hz"  /  "Filter 4: ON NO Fc 1000 Hz Q 10"
    private static func parseFilterLine(_ line: String) -> FilterLineResult {
        // Drop the "Filter 1:" label so its number never reads as a value.
        let body: Substring
        if let colon = line.firstIndex(of: ":") {
            body = line[line.index(after: colon)...]
        } else {
            body = line.drop(while: { !$0.isWhitespace })
        }
        let tokens = body.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let upper = tokens.map { $0.uppercased() }

        if upper.contains("OFF") { return .disabled }
        guard upper.contains("ON") else { return .invalid("missing ON/OFF") }

        guard let typeToken = upper.first(where: { knownTypes.contains($0) }) else {
            let guess = tokens.first(where: { $0.uppercased() != "ON" }) ?? "?"
            return .invalid("unsupported type \(guess)")
        }

        guard let frequency = extractValue(after: "Fc", in: tokens) else {
            return .invalid("missing Fc")
        }
        guard frequency.isFinite, frequency > 0 else { return .invalid("invalid Fc") }

        // Q, or bandwidth converted to Q.
        let qValue = extractValue(after: "Q", in: tokens)
        let bandwidthQ = qFromBandwidth(tokens: tokens, frequency: Double(frequency))
        if let qValue, !(qValue.isFinite && qValue > 0) { return .invalid("invalid Q") }
        let explicitQ: Double? = qValue.map(Double.init) ?? bandwidthQ

        let gain = extractValue(after: "Gain", in: tokens)
        if let gain, !gain.isFinite { return .invalid("invalid gain") }

        let type: AutoEQFilter.FilterType
        var q: Double
        var gainDB: Float = 0

        switch typeToken {
        case "PK", "PEQ":
            guard let g = gain else { return .invalid("missing Gain") }
            guard let explicitQ else { return .invalid("missing Q") }
            type = .peaking; q = explicitQ; gainDB = g
        case "LSC", "HSC":
            guard let g = gain else { return .invalid("missing Gain") }
            type = typeToken == "LSC" ? .lowShelf : .highShelf
            q = explicitQ ?? defaultQ; gainDB = g
        case "LS", "HS":
            guard let g = gain else { return .invalid("missing Gain") }
            gainDB = g
            if let explicitQ {
                // Older AutoEq files write second-order shelves as LS/HS with a Q.
                type = typeToken == "LS" ? .lowShelf : .highShelf
                q = explicitQ
            } else {
                type = typeToken == "LS" ? .lowShelfFirstOrder : .highShelfFirstOrder
                q = defaultQ
            }
        case "LP", "HP":
            type = typeToken == "LP" ? .lowPass : .highPass
            q = explicitQ ?? defaultQ
        case "LPQ", "HPQ":
            guard let explicitQ else { return .invalid("missing Q") }
            type = typeToken == "LPQ" ? .lowPass : .highPass
            q = explicitQ
        case "BP":
            type = .bandPass; q = explicitQ ?? defaultQ
        default: // "NO"
            type = .notch; q = explicitQ ?? defaultQ
        }

        guard abs(gainDB) <= 30 else { return .invalid("gain out of range") }
        guard q.isFinite, q > 0 else { return .invalid("invalid Q") }

        return .filter(AutoEQFilter(type: type, frequency: Double(frequency), gainDB: gainDB, q: q))
    }

    private static let knownTypes: Set<String> = [
        "PK", "PEQ", "LS", "LSC", "HS", "HSC", "LP", "LPQ", "HP", "HPQ", "BP", "NO"
    ]

    /// Convert "BW Oct x" or "BW Hz x" into Q. The octave form uses the RBJ relation
    /// at 48 kHz (the rate AutoEq profiles are optimized for).
    private static func qFromBandwidth(tokens: [String], frequency: Double) -> Double? {
        guard let index = tokens.firstIndex(where: { $0.caseInsensitiveCompare("BW") == .orderedSame }),
              index + 2 < tokens.count,
              let width = Double(tokens[index + 2]), width.isFinite, width > 0 else { return nil }
        switch tokens[index + 1].lowercased() {
        case "hz":
            return frequency / width
        case "oct":
            let w0 = 2.0 * .pi * frequency / 48000.0
            guard w0 > 0, w0 < .pi else { return nil }
            let q = 1.0 / (2.0 * sinh(log(2.0) / 2.0 * width * w0 / sin(w0)))
            return q.isFinite && q > 0 ? q : nil
        default:
            return nil
        }
    }

    /// Extract the numeric value following a keyword (e.g., "Fc" → 100).
    private static func extractValue(after keyword: String, in tokens: [String]) -> Float? {
        guard let index = tokens.firstIndex(where: { $0.caseInsensitiveCompare(keyword) == .orderedSame }),
              index + 1 < tokens.count else { return nil }
        return Float(tokens[index + 1])
    }

    /// Convert a profile name to a URL-safe slug.
    private static func slugify(_ name: String) -> String {
        name.lowercased()
            .replacingOccurrences(of: " ", with: "-")
            .filter { $0.isLetter || $0.isNumber || $0 == "-" }
    }
}

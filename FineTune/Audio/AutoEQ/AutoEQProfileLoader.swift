// FineTune/Audio/AutoEQ/AutoEQProfileLoader.swift
import Foundation
import os

/// Handles file I/O for AutoEQ profiles: managing imported profile files on disk.
nonisolated final class AutoEQProfileLoader {
    private let logger = Logger(subsystem: "com.studiobaeks.BetterTune", category: "AutoEQProfileLoader")

    private let importDirectoryOverride: URL?

    /// - Parameter importDirectory: Overrides the import folder (tests).
    init(importDirectory: URL? = nil) {
        importDirectoryOverride = importDirectory
    }

    private var importDirectory: URL {
        if let importDirectoryOverride { return importDirectoryOverride }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("BetterTune")
            .appendingPathComponent("AutoEQ")
    }

    // MARK: - Imported Profiles

    /// Loads imported profiles synchronously from the import directory.
    func loadImportedProfiles() -> [AutoEQProfile] {
        let dir = importDirectory
        guard FileManager.default.fileExists(atPath: dir.path) else { return [] }

        var profiles: [AutoEQProfile] = []
        do {
            let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "txt" }
            for file in files {
                let text: String
                do {
                    text = try String(contentsOf: file, encoding: .utf8)
                } catch {
                    logger.error("Skipping unreadable imported profile \(file.lastPathComponent): \(error.localizedDescription)")
                    continue
                }
                let stableID = file.deletingPathExtension().lastPathComponent

                let nameFile = dir.appendingPathComponent("\(stableID).name")
                let displayName = (try? String(contentsOf: nameFile, encoding: .utf8))?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? stableID

                if let profile = AutoEQParser.parse(text: text, name: displayName, source: .imported, id: stableID) {
                    profiles.append(profile)
                }
            }
            logger.info("Loaded \(profiles.count) imported AutoEQ profiles")
        } catch {
            logger.error("Failed to load imported profiles: \(error.localizedDescription)")
        }
        return profiles
    }

    // MARK: - Import / Delete on Disk

    /// Outcome of an import: the profile plus a note about any lines that were skipped.
    struct ImportSuccess {
        let profile: AutoEQProfile
        /// Short text naming skipped lines, or nil when every line was applied.
        let warning: String?
    }

    /// Import failure with text suitable for showing to the user.
    struct ImportFailure: Error, Equatable {
        let message: String
    }

    /// Import a ParametricEQ.txt file. Copies to import directory and returns parsed profile.
    func importProfile(from url: URL, name: String) -> AutoEQProfile? {
        try? importProfileDetailed(from: url, name: name).get().profile
    }

    /// Import a ParametricEQ.txt file, reporting skipped lines and failure reasons.
    func importProfileDetailed(from url: URL, name: String) -> Result<ImportSuccess, ImportFailure> {
        let text: String
        do {
            text = try String(contentsOf: url, encoding: .utf8)
        } catch {
            logger.error("Failed to read profile: \(error.localizedDescription)")
            return .failure(ImportFailure(message: String(localized: "Could not read file")))
        }

        let result = AutoEQParser.parseDetailed(text: text, name: name, source: .imported)
        guard let profile = result.profile else {
            logger.warning("Failed to parse imported file: \(name)")
            if let summary = result.issueSummary() {
                return .failure(ImportFailure(message: String(localized: "No usable filters. Skipped: \(summary)")))
            }
            return .failure(ImportFailure(message: String(localized: "No filters found — check file format")))
        }

        do {
            let dir = importDirectory
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let dest = dir.appendingPathComponent("\(profile.id).txt")
            try text.write(to: dest, atomically: true, encoding: .utf8)
            let nameFile = dir.appendingPathComponent("\(profile.id).name")
            try name.write(to: nameFile, atomically: true, encoding: .utf8)
        } catch {
            logger.error("Failed to import profile: \(error.localizedDescription)")
            return .failure(ImportFailure(message: String(localized: "Could not save profile")))
        }

        logger.info("Imported AutoEQ profile: \(name)")
        let warning = result.issueSummary().map { String(localized: "Imported, but skipped: \($0)") }
        return .success(ImportSuccess(profile: profile, warning: warning))
    }

    /// Delete an imported profile's files from disk.
    func deleteProfileFiles(id: String) {
        let dir = importDirectory
        let file = dir.appendingPathComponent("\(id).txt")
        let nameFile = dir.appendingPathComponent("\(id).name")
        try? FileManager.default.removeItem(at: file)
        try? FileManager.default.removeItem(at: nameFile)
    }
}

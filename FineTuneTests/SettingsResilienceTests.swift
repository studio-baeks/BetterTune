// FineTuneTests/SettingsResilienceTests.swift
// One bad field must not discard the settings file; defaults are clamped.
import Testing
import Foundation
@testable import FineTune

@MainActor
@Suite("Settings resilience")
struct SettingsResilienceTests {
    private func makeDir(json: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("SettingsResilience-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(json.utf8).write(to: dir.appendingPathComponent("settings.json"))
        return dir
    }

    @Test("Unknown enum raw value in appSettings keeps the rest of the file")
    func unknownEnumKeepsFile() throws {
        let dir = try makeDir(json: #"{"appVolumes":{"com.x":0.5},"appSettings":{"hudStyle":"futureStyle","launchAtLogin":false}}"#)
        let m = SettingsManager(directory: dir)
        #expect(m.getVolume(for: "com.x") == 0.5)
        #expect(m.appSettings.hudStyle == AppSettings().hudStyle)
    }

    @Test("A group member without deviceUID does not discard volumes")
    func badMemberKeepsVolumes() throws {
        let group = #"{"id":"11111111-1111-1111-1111-111111111111","name":"G","members":[{"deviceUID":"a"},{"isMuted":true}]}"#
        let dir = try makeDir(json: #"{"appVolumes":{"com.x":0.5},"outputGroups":["# + group + #"]}"#)
        let m = SettingsManager(directory: dir)
        #expect(m.getVolume(for: "com.x") == 0.5)
    }

    @Test("A wholly broken group entry is skipped")
    func brokenGroupSkipped() throws {
        let dir = try makeDir(json: #"{"appVolumes":{"com.x":0.5},"outputGroups":[42,"x"]}"#)
        let m = SettingsManager(directory: dir)
        #expect(m.getVolume(for: "com.x") == 0.5)
    }

    @Test("Undecodable file keeps an earlier backup")
    func backupNotOverwritten() throws {
        let dir = try makeDir(json: "not json")
        let backup = dir.appendingPathComponent("settings.backup.json")
        try Data("old".utf8).write(to: backup)
        _ = SettingsManager(directory: dir)
        #expect(try String(contentsOf: backup, encoding: .utf8) == "old")
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(names.contains { $0.hasPrefix("settings.backup-") })
    }

    @Test("defaultNewAppVolume decodes clamped to 0.1...1.0")
    func defaultVolumeClamped() throws {
        let hi = SettingsManager(directory: try makeDir(json: #"{"appSettings":{"defaultNewAppVolume":3.0}}"#))
        #expect(hi.appSettings.defaultNewAppVolume == 1.0)
        let lo = SettingsManager(directory: try makeDir(json: #"{"appSettings":{"defaultNewAppVolume":0.0}}"#))
        #expect(lo.appSettings.defaultNewAppVolume == 0.1)
    }
}

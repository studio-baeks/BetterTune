// FineTuneTests/EngineModeSettingsTests.swift
import Testing
import Foundation
@testable import FineTune

@Suite("EngineMode settings")
struct EngineModeSettingsTests {
    private func decode(_ json: String) throws -> AppSettings {
        try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
    }

    @Test("Default is legacy")
    func defaultIsLegacy() {
        #expect(AppSettings().engineMode == .legacy)
    }

    @Test("Settings written before the key existed decode to legacy")
    func oldSettingsDecodeLegacy() throws {
        let s = try decode(#"{"launchAtLogin": true, "ioBufferFrames": 256}"#)
        #expect(s.engineMode == .legacy)
        #expect(s.launchAtLogin)
        #expect(s.ioBufferFrames == 256)
    }

    @Test("Empty object decodes to legacy")
    func emptyObject() throws {
        #expect(try decode("{}").engineMode == .legacy)
    }

    @Test("bus and legacy decode")
    func knownValues() throws {
        #expect(try decode(#"{"engineMode":"bus"}"#).engineMode == .bus)
        #expect(try decode(#"{"engineMode":"legacy"}"#).engineMode == .legacy)
    }

    @Test("Unknown string falls back to legacy without failing the file", arguments: [
        #"{"engineMode":"ring","launchAtLogin":true}"#,
        #"{"engineMode":"BUS","launchAtLogin":true}"#,
        #"{"engineMode":"","launchAtLogin":true}"#,
        #"{"engineMode":" bus","launchAtLogin":true}"#,
    ])
    func unknownString(json: String) throws {
        let s = try decode(json)
        #expect(s.engineMode == .legacy)
        #expect(s.launchAtLogin, "the rest of the file must survive a bad engineMode")
    }

    @Test("Wrong JSON types fall back to legacy", arguments: [
        #"{"engineMode":null,"launchAtLogin":true}"#,
        #"{"engineMode":1,"launchAtLogin":true}"#,
        #"{"engineMode":true,"launchAtLogin":true}"#,
        #"{"engineMode":["bus"],"launchAtLogin":true}"#,
        #"{"engineMode":{"mode":"bus"},"launchAtLogin":true}"#,
    ])
    func wrongType(json: String) throws {
        let s = try decode(json)
        #expect(s.engineMode == .legacy)
        #expect(s.launchAtLogin)
    }

    @Test("Round-trips and encodes as a plain string")
    func roundTrip() throws {
        var s = AppSettings()
        s.engineMode = .bus
        let data = try JSONEncoder().encode(s)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["engineMode"] as? String == "bus")
        #expect(try JSONDecoder().decode(AppSettings.self, from: data).engineMode == .bus)
    }

    @Test("Unknown keys from a newer build are ignored")
    func unknownKeysIgnored() throws {
        let s = try decode(#"{"engineMode":"bus","bus":{"auHosting":true},"somethingNew":[1,2,3]}"#)
        #expect(s.engineMode == .bus)
    }

    @Test("Full Settings file with a corrupt engineMode still loads")
    @MainActor
    func nestedInSettings() throws {
        var s = SettingsManager.Settings()
        s.appSettings.engineMode = .bus
        var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(s)) as? [String: Any])
        var app = try #require(object["appSettings"] as? [String: Any])
        app["engineMode"] = 42
        object["appSettings"] = app
        let data = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(SettingsManager.Settings.self, from: data)
        #expect(decoded.appSettings.engineMode == .legacy)
    }
}

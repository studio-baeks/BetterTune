// FineTuneTests/FineTuneImporterClampTests.swift
import Testing
import Foundation
@testable import FineTune

@Suite("FineTune importer default volume clamp")
struct FineTuneImporterClampTests {
    @Test("defaultNewAppVolume is clamped to 0.1...1.0")
    func clamps() throws {
        let hi = try FineTuneImporter.parse(Data(#"{"version":12,"appSettings":{"defaultNewAppVolume":3.0}}"#.utf8)).appSettings
        #expect(hi.defaultNewAppVolume == 1.0)
        let lo = try FineTuneImporter.parse(Data(#"{"version":12,"appSettings":{"defaultNewAppVolume":0.0}}"#.utf8)).appSettings
        #expect(lo.defaultNewAppVolume == 0.1)
    }
}

// FineTuneTests/AutoEQPreampInheritTests.swift
// A crossfade secondary must inherit the preamp-bypass flag of the primary.

import Foundation
import Testing
@testable import FineTune

@Suite("AutoEQProcessor — secondary inherits settings")
struct AutoEQPreampInheritTests {
    private func profile() throws -> AutoEQProfile {
        try #require(AutoEQParser.parseDetailed(text: """
        Preamp: -8 dB
        Filter 1: ON PK Fc 100 Hz Gain -2 dB Q 1
        """, name: "T", source: .imported).profile)
    }

    @MainActor @Test("bypassed preamp stays bypassed on the secondary")
    func bypassInherited() throws {
        let primary = AutoEQProcessor(sampleRate: 48_000)
        primary.setPreampEnabled(false)
        primary.updateProfile(try profile())
        #expect(primary.preampGain == 1)

        let secondary = AutoEQProcessor(sampleRate: 48_000)
        secondary.adoptSettings(from: primary)
        #expect(!secondary.preampEnabled)
        #expect(secondary.preampGain == 1)
    }

    @MainActor @Test("enabled preamp is applied on the secondary")
    func enabledInherited() throws {
        let primary = AutoEQProcessor(sampleRate: 48_000)
        primary.updateProfile(try profile())
        let secondary = AutoEQProcessor(sampleRate: 48_000)
        secondary.adoptSettings(from: primary)
        #expect(abs(secondary.preampGain - powf(10, -8 / 20)) < 1e-4)
    }
}

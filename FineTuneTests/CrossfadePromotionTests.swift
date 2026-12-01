// Crossfade promotion rules and the secondary AutoEQ preamp choice.

import Testing
import Foundation
@testable import FineTune

@Suite("Crossfade promotion")
struct CrossfadePromotionTests {
    @Test("a secondary that never rendered is not promoted after the timeout")
    func neverRendered() {
        var state = CrossfadeState()
        state.beginWarmup()
        state.beginCrossfading()
        #expect(!state.shouldPromoteAfterWait)
    }

    @Test("a secondary that rendered its warmup is promoted even if the fade did not finish")
    func renderedWarmup() {
        var state = CrossfadeState()
        state.beginWarmup()
        state.beginCrossfading()
        _ = state.updateProgress(samples: CrossfadeState.minimumWarmupSamples)
        #expect(state.shouldPromoteAfterWait)
    }

    @Test("a finished fade is promoted")
    func finishedFade() {
        var state = CrossfadeState()
        state.beginWarmup()
        state.beginCrossfading()
        state.progress = 1.0
        #expect(state.shouldPromoteAfterWait)
    }
}

@Suite("AutoEQ preamp choice")
@MainActor
struct AutoEQPreampTests {
    private let profile = AutoEQProfile(
        id: "p", name: "Test", source: .imported, preampDB: -6,
        filters: [AutoEQFilter(type: .peaking, frequency: 1000, gainDB: 3, q: 1)]
    )

    @Test("a processor that follows one with the preamp off keeps it off")
    func preampOffCarriesOver() {
        let primary = AutoEQProcessor(sampleRate: 48000)
        primary.setPreampEnabled(false)
        primary.updateProfile(profile)
        #expect(primary.appliedPreampGain == 1.0)

        let secondary = AutoEQProcessor(sampleRate: 48000)
        secondary.setPreampEnabled(primary.preampEnabled)
        secondary.updateProfile(primary.currentProfile)
        #expect(secondary.appliedPreampGain == 1.0)
    }
}

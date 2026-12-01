// FineTuneTests/HUDFadeStateTests.swift
// BetterTune: a key press during the HUD fade-out must not let the stale fade hide the panel.

import Testing
@testable import FineTune

@Suite("HUDFadeState")
struct HUDFadeStateTests {
    @Test("hide, present, completion does not order out")
    func presentCancelsFade() {
        var state = HUDFadeState()
        let token = state.beginHide()
        state.present()
        #expect(!state.shouldOrderOut(token: token))
    }

    @Test("an undisturbed fade orders out")
    func plainFade() {
        var state = HUDFadeState()
        let token = state.beginHide()
        #expect(state.shouldOrderOut(token: token))
    }

    @Test("a second fade supersedes the first")
    func latestFadeWins() {
        var state = HUDFadeState()
        let first = state.beginHide()
        state.present()
        let second = state.beginHide()
        #expect(!state.shouldOrderOut(token: first))
        #expect(state.shouldOrderOut(token: second))
    }
}

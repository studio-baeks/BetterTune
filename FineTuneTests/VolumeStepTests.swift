// FineTuneTests/VolumeStepTests.swift
// BetterTune: keyboard volume steps are taken in slider space on every tier.

import Testing
import Foundation
@testable import FineTune

@Suite("VolumeMapping keyboard steps")
struct VolumeStepTests {
    @Test("software tier steps in slider space")
    func softwareStepIsSliderLinear() {
        let up = VolumeMapping.stepSystemGain(0, delta: 0.0625, tier: .software)
        #expect(abs(VolumeMapping.sliderFraction(forSystemGain: up, tier: .software) - 0.0625) < 1e-4)
        let down = VolumeMapping.stepSystemGain(1, delta: -0.0625, tier: .software)
        #expect(abs(VolumeMapping.sliderFraction(forSystemGain: down, tier: .software) - 0.9375) < 1e-4)
    }

    @Test("hardware tier stays linear and clamps")
    func hardwareStepIsLinear() {
        #expect(abs(VolumeMapping.stepSystemGain(0, delta: 0.0625, tier: .hardware) - 0.0625) < 1e-6)
        #expect(VolumeMapping.stepSystemGain(1, delta: 0.5, tier: .hardware) == 1)
    }

    @Test("a typed percentage unmutes a muted row")
    func typedPercentageUnmutes() {
        let typed = VolumeMapping.typedPercentage(50, isMuted: true)
        #expect(typed.unmute)
        #expect(abs(typed.gain - 0.25) < 1e-6)
        #expect(!VolumeMapping.typedPercentage(50, isMuted: false).unmute)
    }

    @Test("app step keeps the mute-edge rules")
    func appStepMuteEdges() {
        let up = VolumeMapping.stepAppGain(currentGain: 0.25, currentMute: true, direction: 1, delta: 0.1)
        #expect(up.mute == false)
        let toSilence = VolumeMapping.stepAppGain(currentGain: 0.0025, currentMute: false, direction: -1, delta: -0.5)
        #expect(toSilence.mute == true)
        #expect(toSilence.gain == 0)
    }
}

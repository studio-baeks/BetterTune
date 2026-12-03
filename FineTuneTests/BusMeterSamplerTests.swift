// FineTuneTests/BusMeterSamplerTests.swift
// VU meters in bus mode: one sampler consumes the resetting peaks, rows only read its levels.
// SimulatedHAL and the simulated clock; nothing is played.
import Foundation
import Testing
@testable import FineTune

@Suite("Bus meter sampler")
@MainActor
struct BusMeterSamplerTests {
    /// Runs the clock while a meter reader polls, like an open popup.
    private func poll(_ fix: BusEngineFixture, seconds: Double) {
        var left = seconds
        while left > 1e-9 {
            _ = fix.engine.getAudioLevel(for: fix.music)
            fix.run(0.05)
            left -= 0.05
        }
    }

    @Test("an app strip's peak reaches the app row and its device row")
    func appAndDeviceLevels() {
        let fix = BusEngineFixture()
        fix.settle()
        poll(fix, seconds: 1)
        let app = fix.engine.getAudioLevel(for: fix.music)
        let device = fix.engine.outputLevel(forDeviceUID: "spk")
        #expect(app > 0.05, "app \(app)")
        #expect(device > 0.05, "device \(device)")
        #expect(fix.engine.outputLevel(forDeviceUID: "hp") == 0, "a device with no bus stays at zero")
    }

    @Test("several readers in a row see the same level")
    func noStealing() {
        let fix = BusEngineFixture()
        fix.settle()
        poll(fix, seconds: 1)
        let first = fix.engine.getAudioLevel(for: fix.music)
        let second = fix.engine.getAudioLevel(for: fix.music)
        let deviceA = fix.engine.outputLevel(forDeviceUID: "spk")
        let deviceB = fix.engine.outputLevel(forDeviceUID: "spk")
        #expect(first > 0.05)
        #expect(first == second)
        #expect(deviceA == deviceB)
    }

    @Test("a group row takes the loudest member")
    func groupLevel() {
        let fix = BusEngineFixture()
        fix.settle()
        let group = fix.makeGroup([GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "hp")])
        #expect(fix.engine.activateOutputGroup(group.id))
        fix.settle()
        poll(fix, seconds: 1)
        #expect(fix.engine.outputLevel(forGroup: group) > 0.05)
    }

    @Test("sampling stops when nobody reads and when the bus is gone")
    func samplerLifecycle() throws {
        let fix = BusEngineFixture()
        fix.settle()
        let meters = try #require(fix.host?.meters)
        #expect(!meters.isSampling, "no reader, no timer")
        poll(fix, seconds: 0.5)
        #expect(meters.isSampling)
        fix.run(3)
        #expect(!meters.isSampling, "nobody read for a while")
        poll(fix, seconds: 0.5)
        #expect(meters.isSampling)
        fix.host?.shutdown()
        #expect(!meters.isSampling)
        #expect(meters.deviceLevel("spk") == 0)
    }

    @Test("legacy mode reads the taps and never creates a sampler")
    func legacyUnchanged() {
        let fix = BusEngineFixture(mode: .legacy)
        #expect(fix.engine.busHost == nil)
        #expect(fix.engine.getAudioLevel(for: fix.music) == fix.engine.taps[fix.music.id]?.audioLevel ?? 0)
        #expect(fix.engine.outputLevel(forDeviceUID: "spk") == 0)
    }

    @Test("the level model smooths like the legacy taps")
    func levelModel() {
        // One audio callback of dt moves 30 % toward the target, like a tap does per buffer.
        let one = VULevel.step(0, raw: 1, dt: VULevel.nominalCallback)
        #expect(abs(one - 0.3) < 1e-5)
        // Longer ticks catch up proportionally and never overshoot.
        let long = VULevel.step(0, raw: 1, dt: 1.0 / 30)
        #expect(long > one && long < 1)
        #expect(VULevel.step(0.5, raw: 0.5, dt: 0.03) == 0.5)
    }
}

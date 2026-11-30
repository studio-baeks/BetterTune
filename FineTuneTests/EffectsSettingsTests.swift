// FineTuneTests/EffectsSettingsTests.swift
// BetterTune: balance, per-app leveler and effect chain persistence.

import Testing
import Foundation
@testable import FineTune

@Suite("Effects settings")
@MainActor
struct EffectsSettingsTests {
    private func makeManager() -> (SettingsManager, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BetterTuneFX-\(UUID().uuidString)")
        return (SettingsManager(directory: dir), dir)
    }

    @Test("location keys round-trip and reject junk")
    func locationKeys() {
        for location in [EffectsLocation.app("com.apple.Music"), .device("BuiltInSpeakerDevice"), .master] {
            #expect(EffectsLocation(key: location.key) == location)
        }
        #expect(EffectsLocation(key: "app:") == nil)
        #expect(EffectsLocation(key: "speaker") == nil)
        #expect(EffectsLocation(key: "device:a:b") == .device("a:b"))
    }

    @Test("balance clamps, defaults to centre and drops centred entries")
    func balance() {
        let (m, _) = makeManager()
        #expect(m.appBalance(for: "a") == 0)
        m.setAppBalance(3, for: "a")
        #expect(m.appBalance(for: "a") == 1)
        m.setDeviceBalance(-0.25, for: "spk")
        #expect(m.deviceBalance(for: "spk") == -0.25)
        m.setAppBalance(.nan, for: "a")
        #expect(m.appBalance(for: "a") == 0)
    }

    @Test("chains, leveler flags and bypass survive a save/load round trip")
    func roundTrip() {
        let (m, dir) = makeManager()
        let slot = AUSlotState(component: AUComponentID(type: 0x61756678, subType: 0x64656C79, manufacturer: 0x6170706C), name: "AUDelay")
        m.setEffectChain([slot], for: .master)
        m.setEffectChain([slot, slot], for: .device("spk"))
        m.setAppLevelerEnabled(true, for: "com.example.lecture")
        m.setAppBalance(0.5, for: "com.example.lecture")
        m.setEffectsBypassed(true)
        m.flushSync()

        let reloaded = SettingsManager(directory: dir)
        #expect(reloaded.effectChain(for: .master) == [slot])
        #expect(reloaded.effectChain(for: .device("spk")).count == 2)
        #expect(reloaded.isAppLevelerEnabled(for: "com.example.lecture"))
        #expect(reloaded.appBalance(for: "com.example.lecture") == 0.5)
        #expect(reloaded.effectsBypassed)
        #expect(reloaded.allEffectChains.count == 2)
    }

    @Test("clearing a chain removes its key")
    func clearChain() {
        let (m, _) = makeManager()
        let slot = AUSlotState(component: AUComponentID(type: 1, subType: 2, manufacturer: 3))
        m.setEffectChain([slot], for: .app("x"))
        m.setEffectChain([], for: .app("x"))
        #expect(m.allEffectChains.isEmpty)
    }
}

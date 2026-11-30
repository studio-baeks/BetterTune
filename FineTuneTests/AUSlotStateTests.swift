// FineTuneTests/AUSlotStateTests.swift
// BetterTune: persisted AU slot and chain model (design 9.1, 9.4).
import Foundation
import Testing
@testable import FineTune

@Suite("AUSlotState")
struct AUSlotStateTests {
    private let component = AUComponentID(type: "aufx", subType: "dely", manufacturer: "appl")

    @Test("a full slot round trips through JSON")
    func roundTrip() throws {
        let state = AUSlotState(component: component, name: "AUDelay", manufacturerName: "Apple",
                                version: "1.6.0", fullState: Data([1, 2, 3, 255, 0]),
                                isBypassed: true, isEnabled: false, mode: .outOfProcess, latencyFrames: 96)
        let decoded = try JSONDecoder().decode(AUSlotState.self, from: JSONEncoder().encode(state))
        #expect(decoded == state)
    }

    @Test("only the component is required when decoding")
    func minimalDecode() throws {
        let json = """
        {"component": {"type": 1635083896, "subType": 1684368505, "manufacturer": 1634758764}}
        """
        let state = try JSONDecoder().decode(AUSlotState.self, from: Data(json.utf8))
        #expect(state.component == component)
        #expect(state.isEnabled)
        #expect(!state.isBypassed)
        #expect(state.mode == .automatic)
        #expect(state.fullState == nil)
        #expect(state.latencyFrames == 0)
    }

    @Test("unknown keys, unknown modes and negative latency are tolerated")
    func tolerantDecode() throws {
        let json = """
        {"component": {"type": 1635083896, "subType": 1684370297, "manufacturer": 1634758764},
         "mode": "teleport", "latencyFrames": -5, "futureField": {"x": 1}, "schemaVersion": 99}
        """
        let state = try JSONDecoder().decode(AUSlotState.self, from: Data(json.utf8))
        #expect(state.mode == .automatic)
        #expect(state.latencyFrames == 0)
    }

    @Test("a slot without a component fails to decode")
    func missingComponent() {
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(AUSlotState.self, from: Data("{\"name\": \"x\"}".utf8))
        }
    }

    @Test("init from catalog info copies the identity")
    func fromInfo() {
        let info = AUPluginInfo(id: component, name: "AUDelay", manufacturerName: "Apple", versionString: "1.6.0",
                                version: 1, isV3: false, isMusicEffect: false, isSandboxSafe: true,
                                canLoadInProcess: true, canLoadOutOfProcess: true)
        let state = AUSlotState(info: info, mode: .inProcess)
        #expect(state.component == component)
        #expect(state.name == "AUDelay")
        #expect(state.manufacturerName == "Apple")
        #expect(state.version == "1.6.0")
        #expect(state.mode == .inProcess)
    }

    @Test("negative latency is clamped on init")
    func clampedLatency() {
        #expect(AUSlotState(component: component, latencyFrames: -3).latencyFrames == 0)
    }

    // MARK: Chain

    @Test("a chain round trips and keeps order")
    func chainRoundTrip() throws {
        let chain = AUChainState(slots: (0..<4).map { AUSlotState(component: component, name: "slot \($0)") })
        let decoded = try JSONDecoder().decode(AUChainState.self, from: JSONEncoder().encode(chain))
        #expect(decoded == chain)
        #expect(decoded.slots.map(\.name) == ["slot 0", "slot 1", "slot 2", "slot 3"])
    }

    @Test("one corrupt slot does not drop the chain")
    func lossyChain() throws {
        let json = """
        {"slots": [
          {"component": {"type": 1, "subType": 2, "manufacturer": 3}, "name": "a"},
          {"component": "broken"},
          {"name": "no component"},
          {"component": {"type": 1, "subType": 2, "manufacturer": 4}, "name": "b"}
        ]}
        """
        let chain = try JSONDecoder().decode(AUChainState.self, from: Data(json.utf8))
        #expect(chain.slots.map(\.name) == ["a", "b"])
    }

    @Test("more than eight slots are truncated")
    func overfullChain() throws {
        let chain = AUChainState(slots: (0..<12).map { AUSlotState(component: component, name: "\($0)") })
        let decoded = try JSONDecoder().decode(AUChainState.self, from: JSONEncoder().encode(chain))
        #expect(decoded.slots.count == AUChain.maxSlots)
        #expect(decoded.slots.last?.name == "7")
    }

    @Test("duplicate slot ids from a hand-edited file are re-minted")
    func duplicateIDs() throws {
        let id = UUID()
        let slots = [AUSlotState(id: id, component: component, name: "a"),
                     AUSlotState(id: id, component: component, name: "b")]
        let encoded = try JSONEncoder().encode(AUChainState(slots: slots))
        // The initialiser keeps what it is given; decoding repairs it.
        let decoded = try JSONDecoder().decode(AUChainState.self, from: encoded)
        #expect(Set(decoded.slots.map(\.id)).count == 2)
        #expect(decoded.slots.map(\.name) == ["a", "b"])
    }

    @Test("an empty or missing slots key decodes to an empty chain")
    func emptyChain() throws {
        #expect(try JSONDecoder().decode(AUChainState.self, from: Data("{}".utf8)).slots.isEmpty)
        #expect(try JSONDecoder().decode(AUChainState.self, from: Data("{\"slots\": []}".utf8)).slots.isEmpty)
    }
}

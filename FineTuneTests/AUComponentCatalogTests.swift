// FineTuneTests/AUComponentCatalogTests.swift
// BetterTune: effect Audio Unit discovery (design 9.1). Reads metadata only, never instantiates.
import AudioToolbox
import Foundation
import Testing
@testable import FineTune

private struct FakeSource: AUComponentSource {
    var records: [AUComponentRecord]

    func components(matching description: AudioComponentDescription) -> [AUComponentRecord] {
        records.filter { $0.description.componentType == description.componentType }
    }
}

private func record(_ type: String, _ sub: String, _ manufacturer: String, name: String,
                    flags: UInt32 = 2, maker: String = "Maker", sandbox: Bool = true) -> AUComponentRecord {
    var description = AUComponentID(type: type, subType: sub, manufacturer: manufacturer).componentDescription
    description.componentFlags = flags
    return AUComponentRecord(description: description, name: name, manufacturerName: maker,
                             versionString: "1.2.3", version: 0x10203, isSandboxSafe: sandbox)
}

@Suite("AUComponentCatalog")
struct AUComponentCatalogTests {

    // MARK: Identity

    @Test("four-character codes round trip")
    func fourCC() {
        let id = AUComponentID(type: "aufx", subType: "dely", manufacturer: "appl")
        #expect(id.type == kAudioUnitType_Effect)
        #expect(id.manufacturer == AUComponentID.appleManufacturer)
        #expect(id.fourCCString == "aufx/dely/appl")
        #expect(id.isAppleBuiltIn)
        #expect(id.isEffect)
    }

    @Test("short, long and non-printable codes do not crash")
    func oddCodes() {
        #expect(AUComponentID.code("ab") == 0x6162_0000)
        #expect(AUComponentID.code("abcdef") == AUComponentID.code("abcd"))
        #expect(AUComponentID.code("") == 0)
        #expect(AUComponentID.string(0x0001_0203) == "????")
        #expect(AUComponentID.string(0).count == 4)
    }

    @Test("component id is Codable")
    func idCodable() throws {
        let id = AUComponentID(type: "aumf", subType: "Atb5", manufacturer: "Ikmm")
        let decoded = try JSONDecoder().decode(AUComponentID.self, from: JSONEncoder().encode(id))
        #expect(decoded == id)
        #expect(!decoded.isAppleBuiltIn)
    }

    // MARK: Scanning with a fake source

    @Test("effects and music effects are listed, sorted, and deduplicated")
    func fakeScan() {
        let source = FakeSource(records: [
            record("aufx", "zzzz", "Acme", name: "zeta"),
            record("aumf", "alph", "Acme", name: "Alpha"),
            record("aufx", "alph", "Acme", name: "Beta"),
            record("aufx", "alph", "Acme", name: "Beta duplicate"),
            record("aumu", "inst", "Acme", name: "Instrument"),
            record("aufx", "hide", "Acme", name: "Hidden", flags: 2 | AudioComponentFlags.unsearchable.rawValue),
        ])
        let list = AUComponentCatalog(source: source).scan()
        #expect(list.map(\.name) == ["Alpha", "Beta", "zeta"])
        #expect(list[0].isMusicEffect)
        #expect(!list[1].isMusicEffect)
    }

    @Test("an empty source gives an empty list")
    func emptySource() {
        #expect(AUComponentCatalog(source: FakeSource(records: [])).scan().isEmpty)
    }

    @Test("flags map to v3, in-process and sandbox capabilities")
    func flagMapping() {
        let v2 = AUComponentCatalog.makeInfo(
            id: AUComponentID(type: "aufx", subType: "v2v2", manufacturer: "Acme"),
            record: record("aufx", "v2v2", "Acme", name: "v2", flags: 0, sandbox: false))
        #expect(!v2.isV3)
        #expect(v2.canLoadInProcess)
        #expect(!v2.canLoadOutOfProcess)

        let v3Only = AUComponentCatalog.makeInfo(
            id: AUComponentID(type: "aufx", subType: "v3v3", manufacturer: "Acme"),
            record: record("aufx", "v3v3", "Acme", name: "v3", flags: AudioComponentFlags.isV3AudioUnit.rawValue | 2))
        #expect(v3Only.isV3)
        #expect(!v3Only.canLoadInProcess)
        #expect(v3Only.canLoadOutOfProcess)
        #expect(v3Only.isSandboxSafe)

        let v3Both = AUComponentCatalog.makeInfo(
            id: AUComponentID(type: "aufx", subType: "v3v3", manufacturer: "Acme"),
            record: record("aufx", "v3v3", "Acme", name: "v3",
                           flags: AudioComponentFlags.isV3AudioUnit.rawValue | AudioComponentFlags.canLoadInProcess.rawValue))
        #expect(v3Both.canLoadInProcess)
    }

    @Test("trust policy: Apple in process, everything else out of process")
    func trustPolicy() {
        let apple = AUComponentCatalog.makeInfo(
            id: AUComponentID(type: "aufx", subType: "dely", manufacturer: "appl"),
            record: record("aufx", "dely", "appl", name: "AUDelay"))
        #expect(apple.defaultMode == .inProcess)
        #expect(apple.resolvedMode(.automatic) == .inProcess)
        #expect(apple.resolvedMode(.outOfProcess) == .outOfProcess)

        let third = AUComponentCatalog.makeInfo(
            id: AUComponentID(type: "aufx", subType: "abcd", manufacturer: "Acme"),
            record: record("aufx", "abcd", "Acme", name: "Plugin", flags: 0, sandbox: false))
        // Even a v2 plugin that the system may not run out of process is never loaded into
        // BetterTune by default.
        #expect(third.defaultMode == .outOfProcess)
        #expect(third.resolvedMode(.inProcess) == .inProcess)
    }

    // MARK: The real system list

    @Test("the system list contains Apple's built-in effects")
    func systemScan() {
        let list = AUComponentCatalog().scan()
        for id in [AUTest.delayID, AUTest.limiterID, AUTest.lowpassID] {
            let info = list.first { $0.id == id }
            #expect(info != nil, "missing \(id.fourCCString)")
            #expect(info?.isAppleBuiltIn == true)
            #expect(info?.isSandboxSafe == true)
            #expect(info?.canLoadInProcess == true)
        }
        #expect(list.allSatisfy { $0.id.isEffect })
        #expect(Set(list.map(\.id)).count == list.count)
        #expect(!list.contains { $0.id.type == kAudioUnitType_MusicDevice })
    }

    @Test("info(for:) finds a plugin and returns nil for an unknown one")
    func infoLookup() {
        let catalog = AUComponentCatalog()
        #expect(catalog.info(for: AUTest.delayID)?.name.contains("Delay") == true)
        #expect(catalog.info(for: AUComponentID(type: "aufx", subType: "nope", manufacturer: "nope")) == nil)
    }
}

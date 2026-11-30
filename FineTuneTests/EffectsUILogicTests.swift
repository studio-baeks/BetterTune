// FineTuneTests/EffectsUILogicTests.swift
// BetterTune: engine gating, balance mapping, latency text and plugin browser filtering.
import AudioToolbox
import Foundation
import Testing
@testable import FineTune

@Suite("Effects gating")
struct EffectsGatingTests {
    @Test("classic engine never enables the controls")
    func classic() {
        #expect(!EffectsGating.controlsEnabled(requested: .legacy, busReady: true))
        #expect(!EffectsGating.controlsEnabled(requested: .legacy, busReady: false))
    }

    @Test("a persisted bus mode is ignored until the engine is ready")
    func busNotReady() {
        #expect(EffectsGating.effectiveMode(requested: .bus, busReady: false) == .legacy)
        #expect(!EffectsGating.controlsEnabled(requested: .bus, busReady: false))
        #expect(EffectsGating.controlsEnabled(requested: .bus, busReady: true))
    }

    @Test("the shipped flag keeps Mix bus unselectable")
    func shippedFlag() {
        #expect(BusEngineAvailability.isReady == false)
        #expect(!EffectsGating.isSelectable(.bus, busReady: BusEngineAvailability.isReady))
        #expect(EffectsGating.isSelectable(.legacy, busReady: false))
        #expect(EffectsGating.selection(.bus, busReady: false) == nil)
        #expect(EffectsGating.selection(.legacy, busReady: false) == .legacy)
        #expect(EffectsGating.selection(.bus, busReady: true) == .bus)
    }

    @Test("names and notes use the agreed wording")
    func wording() {
        #expect(EffectsGating.displayName(.legacy) == "Classic (per-app)")
        #expect(EffectsGating.displayName(.bus) == "Mix bus")
        #expect(EffectsGating.requiresBusNote == "Requires the Mix bus engine")
        #expect(EffectsGating.busUnavailableNote == "Available after hardware validation")
        for mode in EngineMode.allCases { #expect(!EffectsGating.summary(mode).isEmpty) }
    }
}

@Suite("Balance mapping")
struct BalanceMappingTests {
    @Test("endpoints and centre")
    func endpoints() {
        #expect(BalanceMapping.value(forFraction: 0) == -1)
        #expect(BalanceMapping.value(forFraction: 1) == 1)
        #expect(BalanceMapping.value(forFraction: 0.5) == 0)
        #expect(BalanceMapping.fraction(for: -1) == 0)
        #expect(BalanceMapping.fraction(for: 1) == 1)
        #expect(BalanceMapping.fraction(for: 0) == 0.5)
    }

    @Test("detent snaps small deflections to the centre and leaves the rest alone")
    func detent() {
        for p in stride(from: -4.0, through: 4.0, by: 0.5) {
            #expect(BalanceMapping.value(forPercent: p) == 0, "percent \(p)")
        }
        #expect(BalanceMapping.value(forPercent: 5) == 0.05)
        #expect(BalanceMapping.value(forPercent: -5) == -0.05)
        #expect(BalanceMapping.value(forPercent: 50) == 0.5)
        #expect(BalanceMapping.value(forPercent: 100) == 1)
    }

    @Test("out-of-range and non-finite input is clamped")
    func adversarial() {
        #expect(BalanceMapping.value(forPercent: 1000) == 1)
        #expect(BalanceMapping.value(forPercent: -1000) == -1)
        #expect(BalanceMapping.value(forPercent: .nan) == 0)
        #expect(BalanceMapping.value(forPercent: .infinity) == 0)
        #expect(BalanceMapping.value(forFraction: -3) == -1)
        #expect(BalanceMapping.value(forFraction: 7) == 1)
        #expect(BalanceMapping.value(forFraction: .nan) == 0)
        #expect(BalanceMapping.percent(for: .nan) == 0)
        #expect(BalanceMapping.percent(for: 9) == 100)
        #expect(BalanceMapping.fraction(for: .infinity) == 0.5)
    }

    @Test("every slider position yields a value inside -1...1 that persists unchanged")
    func sweep() {
        for i in 0...1000 {
            let v = BalanceMapping.value(forFraction: Double(i) / 1000)
            #expect(v >= -1 && v <= 1)
            #expect(BalanceMapping.clamped(v) == v)
        }
    }

    @Test("labels")
    func labels() {
        #expect(BalanceMapping.label(for: 0) == "Center")
        #expect(BalanceMapping.label(for: 0.004) == "Center")
        #expect(BalanceMapping.label(for: -0.3) == "L 30")
        #expect(BalanceMapping.label(for: 0.45) == "R 45")
        #expect(BalanceMapping.label(for: -1) == "L 100")
        #expect(BalanceMapping.label(for: .nan) == "Center")
    }

    @Test("keyboard steps leave and re-enter the detent")
    func stepping() {
        #expect(BalanceMapping.stepped(0, by: 1) == 0.05)
        #expect(BalanceMapping.stepped(0, by: -1) == -0.05)
        #expect(BalanceMapping.stepped(0.05, by: -1) == 0)
        #expect(BalanceMapping.stepped(1, by: 1) == 1)
        #expect(BalanceMapping.stepped(-1, by: -3) == -1)
        #expect(BalanceMapping.stepped(0.5, by: 2) == 0.6)
    }
}

@Suite("Effects formatting")
struct EffectsFormattingTests {
    @Test("latency text")
    func latency() {
        #expect(EffectsFormatting.latency(frames: 0) == "")
        #expect(EffectsFormatting.latency(frames: -5) == "")
        #expect(EffectsFormatting.latency(frames: 48, sampleRate: 0) == "")
        #expect(EffectsFormatting.latency(frames: 48) == "1.0 ms")
        #expect(EffectsFormatting.latency(frames: 278) == "5.8 ms")
        #expect(EffectsFormatting.latency(frames: 960) == "20 ms")
    }
}

@Suite("Plugin browser")
struct PluginBrowserModelTests {
    private func info(_ type: String = "aufx", _ sub: String, _ maker: String, name: String, makerName: String) -> AUPluginInfo {
        var description = AUComponentID(type: type, subType: sub, manufacturer: maker).componentDescription
        description.componentFlags = 2
        let record = AUComponentRecord(description: description, name: name, manufacturerName: makerName,
                                       versionString: "1", version: 1, isSandboxSafe: true)
        return AUComponentCatalog.makeInfo(id: AUComponentID(description), record: record)
    }

    private var sample: [AUPluginInfo] {
        [
            info("aufx", "dely", "appl", name: "AUDelay", makerName: "Apple"),
            info("aufx", "nsnd", "appl", name: "AUNetSend", makerName: "Apple"),
            info("aufx", "raac", "appl", name: "AURoundTripAAC", makerName: "Apple"),
            info("aufx", "rvb2", "appl", name: "AUReverb2", makerName: "Apple"),
            info("aufx", "Pro1", "FbFl", name: "Pro-Q 3", makerName: "FabFilter"),
            info("aumf", "Pro2", "FbFl", name: "Pro-C 2", makerName: "FabFilter"),
            info("aufx", "Unkn", "Zzzz", name: "Mystery", makerName: ""),
        ]
    }

    @Test("hides Apple network and codec units but keeps useful Apple units")
    func hidden() {
        let groups = PluginBrowserModel.groups(plugins: sample, query: "") { _ in nil }
        let names = groups.flatMap(\.entries).map(\.info.name)
        #expect(!names.contains("AUNetSend"))
        #expect(!names.contains("AURoundTripAAC"))
        #expect(names.contains("AUDelay"))
        #expect(names.contains("AUReverb2"))
    }

    @Test("a third-party plugin that borrows a hidden subtype is not hidden")
    func thirdPartyKept() {
        let clash = info("aufx", "nsnd", "Zzzz", name: "AUNetSend", makerName: "Someone")
        #expect(!PluginBrowserModel.isHidden(clash))
    }

    @Test("grouped by manufacturer, sorted, empty manufacturer becomes Unknown")
    func grouping() {
        let groups = PluginBrowserModel.groups(plugins: sample, query: "") { _ in nil }
        #expect(groups.map(\.manufacturer) == ["Apple", "FabFilter", "Unknown"])
        #expect(groups[1].entries.map(\.info.name) == ["Pro-C 2", "Pro-Q 3"])
    }

    @Test("search is case, diacritic and word-order insensitive and covers the manufacturer")
    func search() {
        func names(_ q: String) -> [String] {
            PluginBrowserModel.groups(plugins: sample, query: q) { _ in nil }.flatMap(\.entries).map(\.info.name)
        }
        #expect(names("pro-q") == ["Pro-Q 3"])
        #expect(names("PRO") == ["Pro-C 2", "Pro-Q 3"])
        #expect(names("fabfilter c") == ["Pro-C 2"])
        #expect(names("  reverb  ") == ["AUReverb2"])
        #expect(names("zzz-nothing").isEmpty)
        #expect(names("   ").count == 5)
        #expect(names("").count == 5)
    }

    @Test("quarantined plugins stay listed, disabled, with the reason")
    func quarantined() {
        let bad = sample[4].id
        let groups = PluginBrowserModel.groups(plugins: sample, query: "") { $0 == bad ? "crashed twice" : nil }
        let entries = groups.flatMap(\.entries)
        let proQ = entries.first { $0.info.name == "Pro-Q 3" }
        #expect(proQ?.isDisabled == true)
        #expect(proQ?.disabledReason == "crashed twice")
        #expect(entries.filter(\.isDisabled).count == 1)
    }

    @Test("empty catalog gives no groups")
    func empty() {
        #expect(PluginBrowserModel.groups(plugins: [], query: "x") { _ in nil }.isEmpty)
    }
}

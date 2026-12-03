// FineTuneTests/BusAggregateNameTests.swift
import Testing
import Foundation
@testable import FineTune

@Suite("BusAggregateName and OrphanSweepPolicy")
struct BusAggregateNameTests {
    @Test("make produces the documented shape")
    func makeShape() {
        #expect(BusAggregateName.make(pid: 4242, bus: BusID("system"), generation: 3) == "BetterTune-bus-4242-system-g3")
    }

    @Test("make then classify round-trips")
    func roundTrip() {
        let name = BusAggregateName.make(pid: 77, bus: BusID("b1"), generation: 12)
        #expect(BusAggregateName.classify(name) == .bus(pid: 77, bus: "b1", generation: 12))
    }

    @Test("Bus ids are sanitised so parsing stays unambiguous", arguments: [
        ("my-bus-g9", "my_bus_g9"),
        ("a b", "a_b"),
        ("", "bus"),
        ("é", "_"),
        ("ok_1", "ok_1"),
    ])
    func sanitising(raw: String, expected: String) {
        let name = BusAggregateName.make(pid: 5, bus: BusID(raw), generation: 1)
        #expect(name == "BetterTune-bus-5-\(expected)-g1")
        #expect(BusAggregateName.classify(name) == .bus(pid: 5, bus: expected, generation: 1))
    }

    @Test("Negative generation clamps to zero")
    func negativeGeneration() {
        #expect(BusAggregateName.make(pid: 5, bus: BusID("x"), generation: -4).hasSuffix("-g0"))
    }

    @Test("Names outside the prefix are foreign", arguments: [
        "", "BetterTun-x", "betterTune-x", "FineTune-x", "Built-in Output", "Multi-Output Device", " BetterTune-x",
    ])
    func foreign(name: String) {
        #expect(BusAggregateName.classify(name) == .foreign)
    }

    @Test("Legacy and test aggregates classify as legacy", arguments: [
        "BetterTune-com.apple.Music", "BetterTune-12345-secondary", "BetterTune-test-ab12cd34", "BetterTune-", "BetterTune-bus",
    ])
    func legacy(name: String) {
        #expect(BusAggregateName.classify(name) == .legacy)
    }

    @Test("Malformed bus names are legacy, never a guessed owner", arguments: [
        "BetterTune-bus-",
        "BetterTune-bus-x-system-g1",      // pid not numeric
        "BetterTune-bus-0-system-g1",      // pid 0 would address a process group
        "BetterTune-bus--1-system-g1",     // negative pid
        "BetterTune-bus-99999999999-system-g1",  // overflows Int32
        "BetterTune-bus-12-system",        // no generation
        "BetterTune-bus-12--g1",           // empty bus
        "BetterTune-bus-12-system-gx",     // generation not numeric
        "BetterTune-bus-12-system-g",      // empty generation
        "BetterTune-bus-12",               // nothing after pid
    ])
    func malformed(name: String) {
        #expect(BusAggregateName.classify(name) == .legacy)
    }

    @Test("A legacy app id that merely contains -g stays legacy")
    func legacyWithGSuffix() {
        #expect(BusAggregateName.classify("BetterTune-com.foo-g2") == .legacy)
    }

    // MARK: Sweep policy

    private func sweep(_ name: String, own: Int32 = 100, other: Bool = false, alive: Set<Int32> = []) -> Bool {
        OrphanSweepPolicy.shouldDestroy(name: name, ownPID: own, otherInstanceRunning: other, isPIDAlive: { alive.contains($0) })
    }

    @Test("Bus aggregate of a dead pid is destroyed")
    func deadPID() {
        #expect(sweep("BetterTune-bus-555-system-g1", alive: []))
    }

    @Test("Bus aggregate of a live pid is kept, even for a second instance")
    func livePID() {
        #expect(!sweep("BetterTune-bus-555-system-g1", alive: [555]))
        #expect(!sweep("BetterTune-bus-555-system-g1", other: true, alive: [555]))
    }

    @Test("Own pid is never swept, even if liveness says dead")
    func ownPID() {
        #expect(!sweep("BetterTune-bus-100-system-g1", own: 100, alive: []))
    }

    @Test("Dead-owner bus aggregate is destroyed even while another instance runs")
    func deadOwnerWithSibling() {
        #expect(sweep("BetterTune-bus-555-system-g1", other: true, alive: [999]))
    }

    @Test("Legacy aggregates keep today's behaviour when alone")
    func legacyAlone() {
        #expect(sweep("BetterTune-com.apple.Music"))
        #expect(sweep("BetterTune-com.apple.Music-secondary"))
    }

    @Test("Legacy aggregates are kept while another instance is alive")
    func legacyWithSibling() {
        #expect(!sweep("BetterTune-com.apple.Music", other: true))
    }

    @Test("Foreign aggregates are never swept")
    func foreign() {
        #expect(!sweep("Multi-Output Device"))
        #expect(!sweep("FineTune-x"))
    }

    @Test("Malformed bus names are handled as legacy")
    func malformedFollowsLegacyRule() {
        #expect(sweep("BetterTune-bus-0-system-g1"))
        #expect(!sweep("BetterTune-bus-0-system-g1", other: true))
    }

    // MARK: Liveness

    @Test("ProcessLiveness: self is alive; non-positive pids are dead")
    func liveness() {
        #expect(ProcessLiveness.isAlive(getpid()))
        #expect(!ProcessLiveness.isAlive(0))
        #expect(!ProcessLiveness.isAlive(-1))
    }

    @Test("ProcessLiveness: a reaped child is dead")
    func reapedChild() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try p.run()
        p.waitUntilExit()
        #expect(!ProcessLiveness.isAlive(p.processIdentifier))
    }
}

@Suite("BusAggregateName: 0.1.3 meter aggregates")
struct MeterAggregateNameTests {
    @Test("a 0.1.3 meter aggregate name names its owner")
    func classify() {
        #expect(BusAggregateName.classify("BetterTune-meter-4242-77") == .meter(ownerPID: 4242, target: 77))
    }

    @Test("malformed meter names are legacy leftovers, never a guessed owner")
    func malformed() {
        for name in ["BetterTune-meter-", "BetterTune-meter-x-1", "BetterTune-meter-5", "BetterTune-meter-0-1", "BetterTune-meter-5-1-2"] {
            #expect(BusAggregateName.classify(name) == .legacy)
        }
    }

    @Test("the sweep destroys a dead owner's meter aggregate, keeps a live or own one")
    func sweep() {
        let name = "BetterTune-meter-900-5"
        #expect(OrphanSweepPolicy.shouldDestroy(name: name, ownPID: 1, otherInstanceRunning: false, isPIDAlive: { _ in false }))
        #expect(!OrphanSweepPolicy.shouldDestroy(name: name, ownPID: 1, otherInstanceRunning: false, isPIDAlive: { _ in true }))
        #expect(!OrphanSweepPolicy.shouldDestroy(name: name, ownPID: 900, otherInstanceRunning: false, isPIDAlive: { _ in false }))
    }
}

// FineTuneTests/OrphanInstanceDetectionTests.swift
import Testing
import Foundation
@testable import FineTune

@Suite("Orphan sweep sibling detection")
struct OrphanInstanceDetectionTests {
    @Test("A release instance is seen from a debug build")
    func debugSeesRelease() {
        let apps: [(bundleID: String?, pid: pid_t, isTerminated: Bool)] = [
            ("com.studiobaeks.BetterTune", 100, false),
            ("com.studiobaeks.BetterTune.debug", 200, false)
        ]
        #expect(OrphanedTapCleanup.otherInstanceRunning(among: apps, ownPID: 200))
        #expect(OrphanedTapCleanup.otherInstanceRunning(among: apps, ownPID: 100))
    }

    @Test("Own process, terminated and unrelated apps do not count")
    func ignoresSelfAndUnrelated() {
        let apps: [(bundleID: String?, pid: pid_t, isTerminated: Bool)] = [
            ("com.studiobaeks.BetterTune.debug", 200, false),
            ("com.studiobaeks.BetterTune", 100, true),
            ("com.apple.Safari", 300, false),
            (nil, 400, false)
        ]
        #expect(!OrphanedTapCleanup.otherInstanceRunning(among: apps, ownPID: 200))
    }

    @Test("A sibling keeps legacy aggregates alive")
    func siblingKeepsLegacy() {
        let apps: [(bundleID: String?, pid: pid_t, isTerminated: Bool)] = [("com.studiobaeks.BetterTune", 100, false)]
        let other = OrphanedTapCleanup.otherInstanceRunning(among: apps, ownPID: 200)
        #expect(!OrphanSweepPolicy.shouldDestroy(name: "BetterTune-com.foo", ownPID: 200, otherInstanceRunning: other, isPIDAlive: { _ in true }))
    }
}

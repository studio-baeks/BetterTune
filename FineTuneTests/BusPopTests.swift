// FineTuneTests/BusPopTests.swift
// Start-of-audio pops: the bus must start from silence with a short fade after an idle pause,
// a generation start and a device switch. Offline render and SimulatedHAL, no real taps.
import AudioToolbox
import Foundation
import Testing
@testable import FineTune

@Suite("Bus start pops")
@MainActor
struct BusPopTests {
    /// SimulatedHAL runs at 8 kHz: the loudest natural step of the 220 Hz, 0.2 sine is about 0.035.
    private let smooth: Float = 0.06

    /// Plays silence, then a 440 Hz sine that is already mid-wave (what an app that kept playing
    /// raw while the tap was stopped hands the bus on its first block). Output of the first 20 ms.
    private func firstBlocks(armed: Bool) -> [Float] {
        let core = BusTest.makeCore(store: BusParamStore(), apps: ["a"])
        _ = BusTest.run(core, tapChannels: [2], total: 2048, block: 256) { _, _ in }
        if armed { core.requestResumeFade() }
        let out = BusTest.run(core, tapChannels: [2], total: 2048, block: 256) { start, abl in
            BusTest.setTap(abl, tap: 0, left: BusTest.sine(abl.frames, frequency: 440, amplitude: 0.4, from: 1234 + start))
        }
        return Array(out.left[0].prefix(960))
    }

    private func maxStep(_ x: [Float]) -> Float {
        var worst = abs(x.first ?? 0), i = 1
        while i < x.count { worst = max(worst, abs(x[i] - x[i - 1])); i += 1 }
        return worst
    }

    @Test("a stopped IO that restarts mid-wave steps to the signal unless the master fades in")
    func coreResumeFade() {
        let plain = maxStep(firstBlocks(armed: false))
        let faded = maxStep(firstBlocks(armed: true))
        #expect(plain > 0.2, "without the fade the first sample jumps by \(plain)")
        #expect(faded < 0.03, "with the fade the largest step is \(faded)")
        let tail = firstBlocks(armed: true)
        #expect(abs(tail[900] - BusTest.sine(1, frequency: 440, amplitude: 0.4, from: 1234 + 900)[0]) < 1e-5, "the fade ends at unity")
    }

    @Test("a cold start ramps from silence")
    func coldStart() {
        let rig = BusRig()
        rig.hal.recordOutput = true
        rig.setApp("music", pids: [10])
        rig.run(3)
        #expect(rig.hal.maxStep(device: "spk") < smooth, "cold start step \(rig.hal.maxStep(device: "spk"))")
    }

    @Test("a default-device switch starts the new device's stream without a step")
    func deviceSwitch() {
        let rig = BusRig(devices: ["spk", "bt"])
        rig.hal.recordOutput = true
        rig.setApp("music", pids: [10]) { $0.configured = true }
        rig.run(3)
        rig.setDefault("bt")
        rig.settle()
        rig.run(1)
        rig.setDefault("spk")
        rig.settle()
        rig.run(1)
        for uid in ["spk", "bt"] { #expect(rig.hal.maxStartStep(device: uid, window: 0.3).step < smooth, "\(uid) start \(rig.hal.maxStartStep(device: uid, window: 0.3))") }
        #expect(rig.violations.isEmpty, "\(rig.violations)")
    }

    @Test("group on and off and a promotion rebuild leave no step")
    func rebuilds() {
        let rig = BusRig(devices: ["spk", "bt"])
        rig.hal.recordOutput = true
        rig.setApp("music", pids: [10])
        rig.run(3)
        rig.setApp("music") { $0.configured = true }
        rig.settle()
        rig.activeGroup = ["spk", "bt"]
        rig.sync()
        rig.settle()
        rig.run(1)
        rig.activeGroup = nil
        rig.sync()
        rig.settle()
        rig.run(1)
        for uid in ["spk", "bt"] { #expect(rig.hal.maxStep(device: uid) < smooth, "\(uid) step \(rig.hal.worstStep(device: uid)) switches \(rig.switchEvents().map { ($0.time, $0.event) })") }
    }

    @Test("resuming from an idle pause fades in instead of stepping to the signal")
    func idleResumeIsSmooth() throws {
        let rig = BusRig()
        rig.hal.recordOutput = true
        rig.setApp("music", pids: [10])
        rig.run(3)
        rig.controller.idleSuspensionEnabled = true
        var worst: Float = 0
        for k in 0..<6 {
            rig.hal.setRunningOutput(pid: 10, false)
            rig.run(13)
            #expect(rig.hal.liveAggregates.first?.running == false)
            rig.run(0.0137 * Double(k + 1))
            let resumeAt = rig.clock.now
            rig.hal.setRunningOutput(pid: 10, true)
            rig.run(0.4)
            worst = max(worst, rig.hal.maxStep(device: "spk", from: resumeAt, to: resumeAt + 0.4))
        }
        #expect(worst < smooth, "step at resume \(worst)")
        #expect(rig.violations.isEmpty, "\(rig.violations)")
    }
}

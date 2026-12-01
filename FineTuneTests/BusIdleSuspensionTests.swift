// FineTuneTests/BusIdleSuspensionTests.swift
// Idle suspension (let the Mac sleep): a live bus generation stops its IO after 10 s of silence
// from everything it captures, resumes on IsRunningOutput, and never pauses while something
// else needs it. SimulatedHAL, logical clock, no real taps.
import AudioToolbox
import Foundation
import os
import Testing
@testable import FineTune

@Suite("Bus idle suspension")
@MainActor
struct BusIdleSuspensionTests {
    private func running(_ rig: BusRig) -> Bool { rig.hal.liveAggregates.first?.running == true }

    private func idleRig() -> BusRig {
        let rig = BusRig()
        rig.setApp("music", pids: [10])
        rig.run(3)
        rig.controller.idleSuspensionEnabled = true
        return rig
    }

    private func frozenCount(_ rig: BusRig) -> Int {
        rig.count { if case .frozen = $0 { return true } else { return false } }
    }

    @Test("pauses after 10 s of silence and keeps its HAL objects")
    func pausesAfterSilence() {
        let rig = idleRig()
        #expect(running(rig))
        rig.hal.setRunningOutput(pid: 10, false)
        rig.run(8)
        #expect(running(rig), "still inside the 10 s window")
        rig.run(4)
        #expect(!running(rig))
        #expect(rig.hal.liveAggregates.count == 1)
        #expect(rig.hal.liveTaps.count == 1)
        #expect(rig.controller.livePlans.count == 1)
        #expect(rig.controller.io(for: rig.controller.livePlans[0].key)?.isSuspended == true)
        #expect(rig.builds == 1)
        #expect(rig.violations.isEmpty, "\(rig.violations)")
    }

    @Test("a process that keeps running output keeps the bus awake")
    func activeKeepsAwake() {
        let rig = idleRig()
        rig.run(30)
        #expect(running(rig))
    }

    @Test("resumes at once when a captured process starts running output")
    func resumesOnActivity() {
        let rig = idleRig()
        rig.hal.setRunningOutput(pid: 10, false)
        rig.run(13)
        #expect(!running(rig))
        rig.hal.setRunningOutput(pid: 10, true)
        #expect(running(rig), "the listener starts IO without waiting for the controller")
        #expect(rig.controller.io(for: rig.controller.livePlans[0].key)?.isSuspended == false)
        rig.run(1)
        #expect(running(rig))
    }

    @Test("a process that appears after the pause wakes the rest tap")
    func newProcessWakes() {
        let rig = idleRig()
        rig.hal.setRunningOutput(pid: 10, false)
        rig.run(13)
        #expect(!running(rig))
        rig.hal.addProcess(pid: 77, bundle: "late", device: "spk", amplitude: 0.2)
        rig.hal.fire(.system, kAudioHardwarePropertyProcessObjectList)
        #expect(running(rig))
    }

    @Test("an always-on daemon (CoreSpeech) neither keeps the bus awake nor wakes it")
    func alwaysOnDaemonIgnored() {
        let rig = idleRig()
        rig.hal.addProcess(pid: 90, bundle: "com.apple.CoreSpeech", device: "spk", amplitude: 0)
        rig.hal.fire(.system, kAudioHardwarePropertyProcessObjectList)
        rig.hal.setRunningOutput(pid: 10, false)
        rig.run(13)
        #expect(!running(rig))
        rig.hal.setRunningOutput(pid: 90, true)
        #expect(!running(rig))
    }

    @Test("an internal source that streams blocks the pause and wakes a paused bus")
    func internalSource() throws {
        let rig = idleRig()
        let key = try #require(rig.controller.livePlans.first?.key)
        rig.controller.setInternalTarget(key)
        let source = try #require(rig.controller.internalSource)
        source.setStreaming(true)
        rig.hal.setRunningOutput(pid: 10, false)
        rig.run(30)
        #expect(running(rig), "metronome and test signal stream: never pause")
        source.setStreaming(false)
        rig.run(8)
        #expect(running(rig))
        rig.run(5)
        #expect(!running(rig))
        source.setStreaming(true)
        #expect(running(rig), "starting the producer resumes IO before the first frames are due")
    }

    @Test("the sentinel never reads a paused generation as frozen")
    func sentinelStaysQuiet() {
        let rig = idleRig()
        rig.hal.setRunningOutput(pid: 10, false)
        rig.run(60)
        #expect(!running(rig))
        #expect(frozenCount(rig) == 0)
        #expect(rig.builds == 1)
        rig.hal.setRunningOutput(pid: 10, true)
        rig.run(2)
        #expect(frozenCount(rig) == 0)
        #expect(rig.builds == 1)
    }

    @Test("a rebuild while paused wakes the old generation, switches, and the new one pauses again")
    func rebuildWhilePaused() {
        let rig = idleRig()
        rig.hal.setRunningOutput(pid: 10, false)
        rig.run(13)
        #expect(!running(rig))
        let before = rig.builds
        rig.setApp("music") { $0.configured = true }
        rig.settle()
        #expect(rig.builds == before + 1)
        #expect(rig.controller.livePlans.first?.slotCount == 1)
        #expect(rig.hal.liveAggregates.count == 1)
        #expect(frozenCount(rig) == 0)
        #expect(rig.violations.isEmpty, "\(rig.violations)")
        rig.run(14)
        #expect(!running(rig), "the new generation pauses after its own 10 s of silence")
        #expect(rig.hal.liveAggregates.count == 1)
    }

    @Test("a failed resume is recovered at once when the setting is turned off")
    func resumeFailsThenSettingOff() {
        let rig = idleRig()
        rig.hal.setRunningOutput(pid: 10, false)
        rig.run(13)
        #expect(!running(rig))
        rig.hal.failAlways("start")
        rig.controller.idleSuspensionEnabled = false  // releaseIdle cannot restart the aggregate
        #expect(frozenCount(rig) == 1, "the generation is rebuilt instead of left silent and muting")
        #expect(rig.hal.liveTaps.isEmpty, "its taps are destroyed, which un-mutes the apps")
    }

    @Test("turning the setting off resumes a paused bus and stops pausing")
    func settingOff() {
        let rig = idleRig()
        rig.hal.setRunningOutput(pid: 10, false)
        rig.run(13)
        #expect(!running(rig))
        rig.controller.idleSuspensionEnabled = false
        #expect(running(rig))
        rig.run(30)
        #expect(running(rig))
    }

    @Test("a paused generation tears down without stopping a stopped aggregate")
    func teardownWhilePaused() {
        let rig = idleRig()
        rig.hal.setRunningOutput(pid: 10, false)
        rig.run(13)
        let stops = rig.hal.callLog.filter { $0 == "stop" }.count
        rig.controller.shutdown()
        rig.run(1)
        #expect(rig.hal.liveAggregates.isEmpty)
        #expect(rig.hal.liveTaps.isEmpty)
        #expect(rig.hal.callLog.filter { $0 == "stop" }.count == stops)
        #expect(rig.hal.listenerCount == 0, "idle listeners are removed")
    }
}

@Suite("CaptureIdleSuspender")
@MainActor
struct CaptureIdleSuspenderTests {
    private nonisolated final class IO: @unchecked Sendable {
        private let lock = NSLock()
        private var s = 0, p = 0
        var starts: Int { lock.withLock { s } }
        var stops: Int { lock.withLock { p } }
        func start() { lock.withLock { s += 1 } }
        func stop() { lock.withLock { p += 1 } }
    }

    private func make(idleAfter: Double = 10) -> (SimulatedHAL, CaptureIdleSuspender, IO) {
        let clock = SimClock()
        let hal = SimulatedHAL(clock: clock)
        hal.addDevice("spk")
        hal.addProcess(pid: 10, bundle: "a", device: "spk")
        hal.addProcess(pid: 11, bundle: "b", device: "spk")
        let io = IO()
        let s = CaptureIdleSuspender(
            hal: hal, idleAfter: idleAfter, captures: { $0 == 10 },
            startIO: { io.start() }, stopIO: { io.stop() })
        return (hal, s, io)
    }

    @Test("only captured processes count")
    func capturedOnly() {
        let (hal, s, _) = make()
        #expect(s.watchedProcessCount == 1)
        hal.setRunningOutput(pid: 10, false)
        #expect(s.evaluate(now: 0, blocked: false) == nil)
        hal.setRunningOutput(pid: 11, true)
        #expect(s.evaluate(now: 10, blocked: false) != nil, "an uncaptured process playing does not matter")
    }

    @Test("a wake between the decision and the pause cancels the pause")
    func wakeBeatsPause() throws {
        let (hal, s, io) = make()
        hal.setRunningOutput(pid: 10, false)
        _ = s.evaluate(now: 0, blocked: false)
        let epoch = try #require(s.evaluate(now: 10, blocked: false))
        hal.setRunningOutput(pid: 10, true)
        #expect(s.pause(epoch: epoch) == false)
        #expect(io.stops == 0)
        #expect(!s.isPaused)
    }

    @Test("a wake that lands while the pause is inside stopIO still resumes the path")
    func wakeDuringStop() throws {
        let hal = SimulatedHAL(clock: SimClock())
        hal.addDevice("spk")
        hal.addProcess(pid: 10, bundle: "a", device: "spk")
        let inStop = DispatchSemaphore(value: 0)
        let releaseStop = DispatchSemaphore(value: 0)
        let io = IO()
        let s = CaptureIdleSuspender(
            hal: hal, captures: { $0 == 10 }, startIO: { io.start() },
            stopIO: { io.stop(); inStop.signal(); releaseStop.wait() })
        hal.setRunningOutput(pid: 10, false)
        _ = s.evaluate(now: 0, blocked: false)
        let epoch = try #require(s.evaluate(now: 10, blocked: false))
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { _ = s.pause(epoch: epoch); done.signal() }
        inStop.wait()
        s.wake()  // paused is still false: the wake must not be lost
        releaseStop.signal()
        done.wait()
        #expect(!s.isPaused)
        #expect(io.stops == 1 && io.starts == 1)
    }

    @Test("withPausedStable holds off a wake until the body is done, and skips a running path")
    func pausedStable() throws {
        let (hal, s, io) = make()
        #expect(s.withPausedStable { Issue.record("must not run while the path is running") } == false)
        hal.setRunningOutput(pid: 10, false)
        _ = s.evaluate(now: 0, blocked: false)
        #expect(s.pause(epoch: try #require(s.evaluate(now: 10, blocked: false))))
        let inBody = DispatchSemaphore(value: 0)
        let releaseBody = DispatchSemaphore(value: 0)
        let woke = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            _ = s.withPausedStable { inBody.signal(); releaseBody.wait() }
        }
        inBody.wait()
        DispatchQueue.global().async { s.wake(); woke.signal() }
        #expect(io.starts == 0, "the wake cannot start IO during the body")
        releaseBody.signal()
        woke.wait()
        #expect(io.starts == 1 && !s.isPaused)
    }

    @Test("blocked resets the idle clock and wakes a paused path")
    func blockedWakes() throws {
        let (hal, s, io) = make()
        hal.setRunningOutput(pid: 10, false)
        _ = s.evaluate(now: 0, blocked: false)
        #expect(s.pause(epoch: try #require(s.evaluate(now: 10, blocked: false))))
        #expect(io.stops == 1 && s.isPaused)
        #expect(s.evaluate(now: 11, blocked: true) == nil)
        #expect(!s.isPaused && io.starts == 1)
        #expect(s.evaluate(now: 12, blocked: false) == nil, "the clock restarted at 12")
        #expect(s.evaluate(now: 22, blocked: false) != nil)
    }

    @Test("dispose removes listeners and later wakes never start IO")
    func disposeIsFinal() throws {
        let (hal, s, io) = make()
        hal.setRunningOutput(pid: 10, false)
        _ = s.evaluate(now: 0, blocked: false)
        _ = s.pause(epoch: try #require(s.evaluate(now: 10, blocked: false)))
        s.dispose()
        #expect(hal.listenerCount == 0)
        s.wake()
        #expect(io.starts == 0)
    }

    @Test("a failing resume is reported")
    func resumeFailure() throws {
        let clock = SimClock()
        let hal = SimulatedHAL(clock: clock)
        hal.addDevice("spk")
        hal.addProcess(pid: 10, bundle: "a", device: "spk")
        let s = CaptureIdleSuspender(
            hal: hal, captures: { $0 == 10 }, startIO: { throw HALError(operation: "start", status: -1) }, stopIO: {})
        hal.setRunningOutput(pid: 10, false)
        _ = s.evaluate(now: 0, blocked: false)
        _ = s.pause(epoch: try #require(s.evaluate(now: 10, blocked: false)))
        hal.setRunningOutput(pid: 10, true)
        #expect(s.resumeFailed)
    }

    @Test("a listener wake restarts the idle clock")
    func wakeRestartsClock() {
        let (hal, s, _) = make()
        hal.setRunningOutput(pid: 10, false)
        #expect(s.evaluate(now: 0, blocked: false) == nil)
        #expect(s.evaluate(now: 9, blocked: false) == nil)
        s.wake()  // a sub-second blip
        #expect(s.evaluate(now: 10, blocked: false) == nil, "the blip must not leave the old clock running")
        #expect(s.evaluate(now: 19.5, blocked: false) == nil)
        #expect(s.evaluate(now: 20, blocked: false) != nil)
    }

    @Test("a wake while paused does not re-pause on the next tick")
    func wakeWhilePausedDoesNotRepause() throws {
        let (hal, s, io) = make()
        hal.setRunningOutput(pid: 10, false)
        _ = s.evaluate(now: 0, blocked: false)
        #expect(s.pause(epoch: try #require(s.evaluate(now: 10, blocked: false))))
        s.wake()
        #expect(io.starts == 1)
        #expect(s.evaluate(now: 11, blocked: false) == nil)
        #expect(!s.isPaused)
    }

    @Test("a resync that finishes after dispose leaves no listener behind")
    func resyncAfterDispose() {
        let hal = SimulatedHAL(clock: SimClock())
        hal.addDevice("spk")
        hal.addProcess(pid: 10, bundle: "a", device: "spk")
        let inCaptures = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let gate = OSAllocatedUnfairLock(initialState: false)
        let s = CaptureIdleSuspender(
            hal: hal, captures: { pid in
                if pid == 11, gate.withLock({ $0 }) { inCaptures.signal(); release.wait() }
                return pid == 10 || pid == 11
            }, startIO: {}, stopIO: {})
        #expect(s.watchedProcessCount == 1)
        gate.withLock { $0 = true }
        hal.addProcess(pid: 11, bundle: "b", device: "spk")
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { s.resync(); done.signal() }
        inCaptures.wait()
        s.dispose()
        release.signal()
        done.wait()
        #expect(hal.listenerCount == 0)
        #expect(s.watchedProcessCount == 0)
    }
}

// FineTuneTests/AudioHALContractTests.swift
// Contract tests for the AudioHAL seam, run against FakeAudioHAL. No Core Audio calls.
import Testing
import AudioToolbox
import Foundation
@testable import FineTune

private func member(_ uid: String) -> BusMemberUID { BusMintingAuthority.member(deviceUID: uid)! }

@Suite("HALWriteLog")
struct HALWriteLogTests {
    @Test("Records target, operation and status in order")
    func records() {
        let log = HALWriteLog()
        log.record(.nominalSampleRate, target: .device(member("a")), status: noErr)
        log.record(.tapList, target: .aggregate(7), status: -50)
        let r = log.records
        #expect(r.map(\.sequence) == [0, 1])
        #expect(r[0].operation == .nominalSampleRate)
        #expect(r[0].target == .device(member("a")))
        #expect(r[1].target == .aggregate(7))
        #expect(r[1].status == -50)
    }

    @Test("writtenDeviceUIDs ignores aggregates and includes failed writes")
    func writtenDevices() {
        let log = HALWriteLog()
        log.record(.hardwareBufferFrameSize, target: .device(member("a")), status: -1)
        log.record(.aggregateBufferFrameSize, target: .aggregate(1), status: noErr)
        #expect(log.writtenDeviceUIDs == ["a"])
    }

    @Test("writes(outside:) reports non-members")
    func outside() {
        let log = HALWriteLog()
        log.record(.nominalSampleRate, target: .device(member("a")), status: noErr)
        log.record(.nominalSampleRate, target: .device(member("b")), status: noErr)
        #expect(log.writes(outside: ["a", "b"]).isEmpty)
        #expect(log.writes(outside: ["a"]) == ["b"])
        #expect(log.writes(outside: []) == ["a", "b"])
    }

    @Test("onWrite hook fires once per record")
    func hook() {
        let log = HALWriteLog()
        let seen = LockedBox<[HALWriteOperation]>([])
        log.onWrite = { rec in seen.mutate { $0.append(rec.operation) } }
        log.record(.tapList, target: .aggregate(1), status: noErr)
        log.record(.ioProcStreamUsage, target: .aggregate(1), status: noErr)
        #expect(seen.value == [.tapList, .ioProcStreamUsage])
    }

    @Test("Bounded: oldest records drop and are counted")
    func bounded() {
        let log = HALWriteLog(capacity: 3)
        for i in 0..<10 { log.record(.tapList, target: .aggregate(AudioObjectID(i)), status: noErr) }
        #expect(log.records.count == 3)
        #expect(log.droppedCount == 7)
        #expect(log.records.first?.sequence == 7)
        #expect(log.records.last?.sequence == 9)
    }

    @Test("Capacity below 1 is clamped")
    func clamp() {
        let log = HALWriteLog(capacity: 0)
        log.record(.tapList, target: .aggregate(1), status: noErr)
        #expect(log.records.count == 1)
    }

    @Test("reset clears records and sequence")
    func reset() {
        let log = HALWriteLog()
        log.record(.tapList, target: .aggregate(1), status: noErr)
        log.reset()
        #expect(log.records.isEmpty)
        log.record(.tapList, target: .aggregate(1), status: noErr)
        #expect(log.records.first?.sequence == 0)
    }

    @Test("Concurrent recording loses nothing")
    func concurrent() async {
        let log = HALWriteLog(capacity: 100_000)
        await withTaskGroup(of: Void.self) { group in
            for t in 0..<8 {
                group.addTask {
                    for i in 0..<500 { log.record(.tapList, target: .aggregate(AudioObjectID(t * 1000 + i)), status: noErr) }
                }
            }
        }
        #expect(log.records.count == 4000)
        #expect(Set(log.records.map(\.sequence)).count == 4000)
    }
}

/// Minimal mutable box for the hook test.
nonisolated final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T
    init(_ v: T) { _value = v }
    var value: T { lock.lock(); defer { lock.unlock() }; return _value }
    func mutate(_ f: (inout T) -> Void) { lock.lock(); f(&_value); lock.unlock() }
}

@Suite("AudioHAL contract (fake)")
struct AudioHALContractTests {
    private func spec(_ name: String = "agg", subs: [String] = ["clock"], taps: [UUID] = []) -> AggregateSpec {
        AggregateSpec(
            name: name,
            subDevices: subs.map { AggregateSubDevice(member: member($0), driftCompensation: true) },
            taps: taps.map { AggregateTapEntry(uuid: $0, driftCompensation: false) }
        )
    }

    private func buildGeneration(_ hal: FakeAudioHAL, taps: Int = 2) throws -> BusGenerationResources {
        var res = BusGenerationResources()
        let source = BusMintingAuthority.captureSource(clockOf: member("clock"))
        for i in 0..<taps {
            let t = try hal.createTap(TapSpec(scope: .processes([AudioObjectID(10 + i)]), source: source, streamIndex: 0))
            res.taps.append(t)
        }
        let agg = try hal.createAggregate(spec(taps: res.taps.map(\.uuid)))
        res.aggregate = agg
        res.ioProc = try hal.createIOProc(on: agg) { _, _, _, _, _ in }
        try hal.start(agg, ioProc: res.ioProc!)
        res.isStarted = true
        return res
    }

    @Test("Teardown order: stop, destroy IO proc, destroy aggregate, destroy every tap")
    func teardownOrder() throws {
        let hal = FakeAudioHAL(deviceUIDs: ["clock"])
        var res = try buildGeneration(hal, taps: 3)
        let before = hal.calls.count
        let errors = res.teardown(using: hal)
        #expect(errors.isEmpty)
        #expect(Array(hal.calls[before...]) == ["stop", "destroyIOProc", "destroyAggregate", "destroyTap", "destroyTap", "destroyTap"])
        #expect(hal.liveTaps.isEmpty && hal.liveAggregates.isEmpty && hal.liveIOProcs.isEmpty)
        #expect(res.isEmpty)
    }

    @Test("Teardown without start skips stop")
    func teardownNotStarted() throws {
        let hal = FakeAudioHAL(deviceUIDs: ["clock"])
        var res = try buildGeneration(hal, taps: 1)
        res.isStarted = false
        let before = hal.calls.count
        res.teardown(using: hal)
        #expect(!hal.calls[before...].contains("stop"))
    }

    @Test("A failing step does not stop later steps (taps must still be destroyed)")
    func teardownContinuesAfterFailure() throws {
        let hal = FakeAudioHAL(deviceUIDs: ["clock"])
        var res = try buildGeneration(hal, taps: 2)
        hal.failNext("destroyAggregate")
        hal.failNext("stop")
        let errors = res.teardown(using: hal)
        #expect(errors.count == 2)
        #expect(hal.liveTaps.isEmpty)
        #expect(res.isEmpty)
    }

    @Test("Teardown is idempotent")
    func teardownTwice() throws {
        let hal = FakeAudioHAL(deviceUIDs: ["clock"])
        var res = try buildGeneration(hal)
        res.teardown(using: hal)
        let count = hal.calls.count
        #expect(res.teardown(using: hal).isEmpty)
        #expect(hal.calls.count == count, "second teardown must make no HAL calls")
    }

    @Test("Partial build (taps only) tears down cleanly")
    func teardownTapsOnly() throws {
        let hal = FakeAudioHAL(deviceUIDs: ["clock"])
        var res = BusGenerationResources()
        let source = BusMintingAuthority.captureSource(clockOf: member("clock"))
        res.taps = [try hal.createTap(TapSpec(scope: .excluding([]), source: source, streamIndex: 0))]
        res.teardown(using: hal)
        #expect(hal.liveTaps.isEmpty)
        #expect(hal.calls.last == "destroyTap")
    }

    @Test("Device writes land in the log with the member as target; writes stay inside the bus")
    func writesStayInsideBus() throws {
        let hal = FakeAudioHAL(deviceUIDs: ["clock", "other"])
        let members: Set<String> = ["clock", "other"]
        try hal.setNominalSampleRate(48_000, on: member("clock"))
        try hal.setHardwareBufferFrameSize(256, on: member("other"))
        let agg = try hal.createAggregate(spec())
        try hal.setAggregateBufferFrameSize(256, on: agg)
        #expect(hal.writeLog.writtenDeviceUIDs == members)
        #expect(hal.writeLog.writes(outside: members).isEmpty)
        // A write to a device that is not a member is visible to the assertion.
        try hal.setNominalSampleRate(44_100, on: member("UMC202HD"))
        #expect(hal.writeLog.writes(outside: members) == ["UMC202HD"])
    }

    @Test("Creating taps and aggregates performs no property write")
    func creationIsReadOnly() throws {
        let hal = FakeAudioHAL(deviceUIDs: ["clock"])
        _ = try buildGeneration(hal)
        #expect(hal.writeLog.records.isEmpty)
    }

    @Test("Aggregate without sub-devices is rejected")
    func emptyAggregateRejected() {
        let hal = FakeAudioHAL()
        #expect(throws: HALError.self) { try hal.createAggregate(AggregateSpec(name: "x", subDevices: [], taps: [])) }
    }

    @Test("HALError carries operation and status")
    func errorShape() {
        let e = HALError(operation: "create tap", status: 560492391)
        #expect(e.description.contains("create tap") && e.description.contains("560492391"))
    }
}

@Suite("HAL value types")
struct HALTypesTests {
    @Test("Aggregate description: clock first, never drift-compensated, non-stacked, no tap autostart, private")
    func description() throws {
        let tapA = UUID(), tapB = UUID()
        let spec = AggregateSpec(
            name: "BetterTune-bus-1-system-g1",
            uid: "uid-1",
            subDevices: [
                AggregateSubDevice(member: member("clock"), driftCompensation: true),   // must be forced off
                AggregateSubDevice(member: member("follower"), driftCompensation: true),
                AggregateSubDevice(member: member("same-domain"), driftCompensation: false),
            ],
            taps: [AggregateTapEntry(uuid: tapA, driftCompensation: true), AggregateTapEntry(uuid: tapB, driftCompensation: false)]
        )
        let d = try #require(spec.makeDescription())
        #expect(d[kAudioAggregateDeviceNameKey] as? String == "BetterTune-bus-1-system-g1")
        #expect(d[kAudioAggregateDeviceUIDKey] as? String == "uid-1")
        #expect(d[kAudioAggregateDeviceMainSubDeviceKey] as? String == "clock")
        #expect(d[kAudioAggregateDeviceClockDeviceKey] as? String == "clock")
        #expect(d[kAudioAggregateDeviceIsPrivateKey] as? Bool == true)
        #expect(d[kAudioAggregateDeviceIsStackedKey] as? Bool == false)
        #expect(d[kAudioAggregateDeviceTapAutoStartKey] as? Bool == false)

        let subs = try #require(d[kAudioAggregateDeviceSubDeviceListKey] as? [[String: Any]])
        #expect(subs.map { $0[kAudioSubDeviceUIDKey] as? String } == ["clock", "follower", "same-domain"])
        #expect(subs.map { $0[kAudioSubDeviceDriftCompensationKey] as? Bool } == [false, true, false])
        #expect(subs[0][kAudioSubDeviceDriftCompensationQualityKey] == nil)
        #expect(subs[1][kAudioSubDeviceDriftCompensationQualityKey] != nil)

        let taps = try #require(d[kAudioAggregateDeviceTapListKey] as? [[String: Any]])
        #expect(taps.map { $0[kAudioSubTapUIDKey] as? String } == [tapA.uuidString, tapB.uuidString])
        #expect(taps.map { $0[kAudioSubTapDriftCompensationKey] as? Bool } == [true, false])
    }

    @Test("No sub-devices means no description")
    func noSubDevices() {
        #expect(AggregateSpec(name: "x", subDevices: [], taps: []).makeDescription() == nil)
    }

    @Test("Zero taps still produces an empty tap list")
    func zeroTaps() throws {
        let d = try #require(AggregateSpec(name: "x", subDevices: [AggregateSubDevice(member: member("a"), driftCompensation: false)], taps: []).makeDescription())
        #expect((d[kAudioAggregateDeviceTapListKey] as? [[String: Any]])?.isEmpty == true)
    }

    @Test("Stream usage keeps only the trailing tap streams")
    func streamUsage() {
        #expect(BusStreamUsage.inputFlags(inputCount: 4, tapStreamCount: 2) == [0, 0, 1, 1])
        #expect(BusStreamUsage.inputFlags(inputCount: 9, tapStreamCount: 1) == [0, 0, 0, 0, 0, 0, 0, 0, 1])
    }

    @Test("Stream usage never disables the tap streams or no-ops incorrectly", arguments: [
        (0, 0), (0, 1), (3, 0), (3, -1), (2, 3), (2, 2), (1, 1), (-1, 1),
    ])
    func streamUsageUnsafe(inputs: Int, taps: Int) {
        #expect(BusStreamUsage.inputFlags(inputCount: inputs, tapStreamCount: taps) == nil)
    }

    @Test("IOProcStreamUsage struct size")
    func usageSize() {
        let header = MemoryLayout<UnsafeMutableRawPointer>.size + 4
        #expect(BusStreamUsage.structByteCount(streams: 0) == header)
        #expect(BusStreamUsage.structByteCount(streams: 5) == header + 20)
        #expect(BusStreamUsage.structByteCount(streams: -3) == header)
    }

    @Test("IOProcHandle equality ignores the opaque proc")
    func ioProcHandleEquality() {
        #expect(IOProcHandle(token: 1, proc: nil) == IOProcHandle(token: 1, proc: nil))
        #expect(IOProcHandle(token: 1, proc: nil) != IOProcHandle(token: 2, proc: nil))
    }

    @Test("TapSpec is always scoped to a capture source")
    func tapSpecScoped() {
        let src = BusMintingAuthority.captureSource(clockOf: member("clock"))
        let s = TapSpec(scope: .excluding([1, 2]), source: src, streamIndex: 1)
        #expect(s.source.rawValue == "clock")
        #expect(s.bundleIDs.isEmpty && !s.processRestoreEnabled)
        #expect(TapSpec(scope: .processes([]), source: src, streamIndex: 0).uuid != TapSpec(scope: .processes([]), source: src, streamIndex: 0).uuid)
    }
}

// FineTuneTests/FakeAudioHAL.swift
// In-memory AudioHAL for contract tests. Never touches Core Audio.
import AudioToolbox
import Foundation
import os
@testable import FineTune

/// A stand-in IO workgroup that counts joins and leaves (no real os_workgroup).
nonisolated final class FakeWorkgroup: @unchecked Sendable {
    private final class Counters: @unchecked Sendable {
        let lock = OSAllocatedUnfairLock<(joins: Int, leaves: Int)>(initialState: (0, 0))
        let joined = DispatchSemaphore(value: 0)
        let left = DispatchSemaphore(value: 0)
    }

    let label: String
    private let counters = Counters()
    /// The workgroup the code under test receives (same instance every time).
    let group: IOWorkgroup

    init(_ label: String) {
        self.label = label
        let c = counters
        group = IOWorkgroup(joiner: {
            c.lock.withLock { $0.joins += 1 }
            c.joined.signal()
            return {
                c.lock.withLock { $0.leaves += 1 }
                c.left.signal()
            }
        })
    }

    var joins: Int { counters.lock.withLock { $0.joins } }
    var leaves: Int { counters.lock.withLock { $0.leaves } }

    /// Blocks (bounded) until a thread has joined; false on timeout.
    func waitForJoin(timeout: TimeInterval = 5) -> Bool { counters.joined.wait(timeout: .now() + timeout) == .success }
    func waitForLeave(timeout: TimeInterval = 5) -> Bool { counters.left.wait(timeout: .now() + timeout) == .success }
}

nonisolated final class FakeAudioHAL: AudioHAL, @unchecked Sendable {
    struct State {
        var calls: [String] = []
        var workgroups: [AudioObjectID: FakeWorkgroup] = [:]
        var nextID: AudioObjectID = 100
        var nextToken: UInt64 = 0
        var devices: [String: AudioObjectID] = [:]   // uid -> id
        var liveTaps: Set<AudioObjectID> = []
        var liveAggregates: Set<AudioObjectID> = []
        var liveIOProcs: Set<UInt64> = []
        var failures: Set<String> = []                // call names that throw
        var createdTapSpecs: [TapSpec] = []
        var createdMeterTapSpecs: [MeterTapSpec] = []
        var createdMeterAggregateSpecs: [MeterAggregateSpec] = []
        var createdAggregateSpecs: [AggregateSpec] = []
    }

    let writeLog = HALWriteLog()
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(deviceUIDs: [String] = []) {
        state.withLock { s in
            for uid in deviceUIDs { s.devices[uid] = s.nextID; s.nextID += 1 }
        }
    }

    var calls: [String] { state.withLock { $0.calls } }
    var liveTaps: Set<AudioObjectID> { state.withLock { $0.liveTaps } }
    var liveAggregates: Set<AudioObjectID> { state.withLock { $0.liveAggregates } }
    var liveIOProcs: Set<UInt64> { state.withLock { $0.liveIOProcs } }
    var createdTapSpecs: [TapSpec] { state.withLock { $0.createdTapSpecs } }
    var createdMeterTapSpecs: [MeterTapSpec] { state.withLock { $0.createdMeterTapSpecs } }
    var createdMeterAggregateSpecs: [MeterAggregateSpec] { state.withLock { $0.createdMeterAggregateSpecs } }
    var createdAggregateSpecs: [AggregateSpec] { state.withLock { $0.createdAggregateSpecs } }
    func failNext(_ call: String) { state.withLock { _ = $0.failures.insert(call) } }

    private func note(_ call: String) throws {
        let fail: Bool = state.withLock { s in
            s.calls.append(call)
            return s.failures.remove(call) != nil
        }
        if fail { throw HALError(operation: call, status: -1) }
    }

    private func fresh() -> AudioObjectID {
        state.withLock { s in let id = s.nextID; s.nextID += 1; return id }
    }

    // Reads
    func deviceIDs() throws -> [AudioObjectID] { state.withLock { Array($0.devices.values).sorted() } }
    func deviceID(forUID uid: String) -> AudioObjectID? { state.withLock { $0.devices[uid] } }
    func deviceUID(of device: AudioObjectID) throws -> String {
        guard let uid = state.withLock({ s in s.devices.first { $0.value == device }?.key }) else { throw HALError(operation: "uid", status: -1) }
        return uid
    }
    func deviceName(of device: AudioObjectID) throws -> String { try deviceUID(of: device) }
    func transportType(of device: AudioObjectID) -> TransportType { .builtIn }
    func defaultOutputDeviceID() throws -> AudioObjectID { try deviceIDs().first ?? { throw HALError(operation: "default", status: -1) }() }
    func isDeviceAlive(_ device: AudioObjectID) -> Bool { true }
    func aggregateSubDeviceUIDs(of device: AudioObjectID) -> [String]? { nil }
    func clockDomain(of device: AudioObjectID) -> UInt32 { 0 }
    func streamCount(of device: AudioObjectID, scope: AudioScope) -> Int { 1 }
    func firstOutputStreamIndex(of device: AudioObjectID) throws -> UInt { 0 }
    func outputStreamChannelCounts(of device: AudioObjectID) -> [Int] { [2] }
    func preferredStereoChannels(of device: AudioObjectID) -> (left: Int, right: Int) { (0, 1) }
    func nominalSampleRate(of device: AudioObjectID) throws -> Double { 48_000 }
    func bufferFrameSize(of device: AudioObjectID) throws -> UInt32 { 512 }
    func latencyFrames(of device: AudioObjectID, scope: AudioScope) -> UInt32 { 0 }
    func ioWorkgroup(of aggregate: AggregateHandle) -> IOWorkgroup? {
        state.withLock { s in
            if let existing = s.workgroups[aggregate.id] { return existing.group }
            let fake = FakeWorkgroup("agg\(aggregate.id)")
            s.workgroups[aggregate.id] = fake
            return fake.group
        }
    }
    /// The fake workgroup handed out for `aggregate`, nil when none was requested.
    func workgroup(of aggregate: AggregateHandle) -> FakeWorkgroup? { state.withLock { $0.workgroups[aggregate.id] } }
    func processIDs() throws -> [AudioObjectID] { [] }
    func processPID(of process: AudioObjectID) throws -> pid_t { 1 }
    func processBundleID(of process: AudioObjectID) -> String? { nil }
    func processIsRunningOutput(_ process: AudioObjectID) -> Bool { false }
    func tapFormat(of tap: TapHandle) throws -> AudioStreamBasicDescription { AudioStreamBasicDescription() }
    func waitUntilReady(_ aggregate: AggregateHandle, timeout: TimeInterval) -> Bool { true }

    // Writes
    func setNominalSampleRate(_ rate: Double, on member: BusMemberUID) throws {
        let failing = state.withLock { $0.failures.contains("setNominalSampleRate") }
        writeLog.record(.nominalSampleRate, target: .device(member), status: failing ? -1 : noErr)
        try note("setNominalSampleRate")
    }
    func setHardwareBufferFrameSize(_ frames: UInt32, on member: BusMemberUID) throws {
        writeLog.record(.hardwareBufferFrameSize, target: .device(member), status: noErr)
        try note("setHardwareBufferFrameSize")
    }
    func setAggregateBufferFrameSize(_ frames: UInt32, on aggregate: AggregateHandle) throws {
        writeLog.record(.aggregateBufferFrameSize, target: .aggregate(aggregate.id), status: noErr)
        try note("setAggregateBufferFrameSize")
    }
    func setInputStreamUsage(_ flags: [UInt32], ioProc: IOProcHandle, on aggregate: AggregateHandle) throws {
        writeLog.record(.ioProcStreamUsage, target: .aggregate(aggregate.id), status: noErr)
        try note("setInputStreamUsage")
    }
    func setTapList(_ taps: [AggregateTapEntry], on aggregate: AggregateHandle) throws {
        writeLog.record(.tapList, target: .aggregate(aggregate.id), status: noErr)
        try note("setTapList")
    }

    // Lifecycle
    func createTap(_ spec: TapSpec) throws -> TapHandle {
        try note("createTap")
        let id = fresh()
        state.withLock { $0.liveTaps.insert(id); $0.createdTapSpecs.append(spec) }
        return TapHandle(id: id, uuid: spec.uuid)
    }
    func destroyTap(_ tap: TapHandle) throws {
        try note("destroyTap")
        _ = state.withLock { $0.liveTaps.remove(tap.id) }
    }
    func createMeterTap(_ spec: MeterTapSpec) throws -> TapHandle {
        try note("createMeterTap")
        let id = fresh()
        state.withLock { $0.liveTaps.insert(id); $0.createdMeterTapSpecs.append(spec) }
        return TapHandle(id: id, uuid: spec.uuid)
    }
    func createMeterAggregate(_ spec: MeterAggregateSpec) throws -> AggregateHandle {
        try note("createMeterAggregate")
        let id = fresh()
        state.withLock { $0.liveAggregates.insert(id); $0.createdMeterAggregateSpecs.append(spec) }
        return AggregateHandle(id: id)
    }
    func createAggregate(_ spec: AggregateSpec) throws -> AggregateHandle {
        try note("createAggregate")
        guard spec.makeDescription() != nil else { throw HALError(operation: "createAggregate", status: -2) }
        let id = fresh()
        state.withLock { $0.liveAggregates.insert(id); $0.createdAggregateSpecs.append(spec) }
        return AggregateHandle(id: id)
    }
    func destroyAggregate(_ aggregate: AggregateHandle) throws {
        try note("destroyAggregate")
        _ = state.withLock { $0.liveAggregates.remove(aggregate.id) }
    }
    func createIOProc(on aggregate: AggregateHandle, block: @escaping AudioDeviceIOBlock) throws -> IOProcHandle {
        try note("createIOProc")
        let token: UInt64 = state.withLock { s in
            s.nextToken += 1
            s.liveIOProcs.insert(s.nextToken)
            return s.nextToken
        }
        return IOProcHandle(token: token, proc: nil)
    }
    func destroyIOProc(_ ioProc: IOProcHandle, on aggregate: AggregateHandle) throws {
        try note("destroyIOProc")
        _ = state.withLock { $0.liveIOProcs.remove(ioProc.token) }
    }
    func start(_ aggregate: AggregateHandle, ioProc: IOProcHandle) throws { try note("start") }
    func stop(_ aggregate: AggregateHandle, ioProc: IOProcHandle) throws { try note("stop") }

    func addPropertyListener(object: AudioObjectID, address: AudioObjectPropertyAddress, queue: DispatchQueue, handler: @escaping AudioObjectPropertyListenerBlock) throws -> HALListenerToken {
        try note("addPropertyListener")
        return HALListenerToken(object: object, address: address, queue: queue, block: handler)
    }
    func removePropertyListener(_ token: HALListenerToken) throws { try note("removePropertyListener") }
}

// FineTune/Audio/HAL/CoreAudioHAL.swift
// The real AudioHAL: raw Core Audio calls (design §12 S1).
import AudioToolbox
import Foundation
import os

/// Talks to coreaudiod. Creates taps and aggregates only when told to; construction itself
/// touches nothing. Tracks every created object with `CrashGuard` (aggregates and taps) and
/// untracks it just before destroying it.
nonisolated final class CoreAudioHAL: AudioHAL, @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.studiobaeks.BetterTune", category: "CoreAudioHAL")

    let writeLog: HALWriteLog
    private let nextToken = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    init(writeLog: HALWriteLog = HALWriteLog()) {
        self.writeLog = writeLog
    }

    private func check(_ status: OSStatus, _ operation: String) throws {
        guard status == noErr else { throw HALError(operation: operation, status: status) }
    }

    // MARK: Reads

    func deviceIDs() throws -> [AudioObjectID] {
        try AudioObjectID.readDeviceList()
    }

    func deviceID(forUID uid: String) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfUID = uid as CFString
        var device = AudioObjectID.unknown
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &cfUID) { qualifier in
            AudioObjectGetPropertyData(
                .system, &address,
                UInt32(MemoryLayout<CFString>.size), qualifier,
                &size, &device
            )
        }
        guard status == noErr, device.isValid else { return nil }
        return device
    }

    func deviceUID(of device: AudioObjectID) throws -> String { try device.readDeviceUID() }
    func deviceName(of device: AudioObjectID) throws -> String { try device.readDeviceName() }
    func transportType(of device: AudioObjectID) -> TransportType { device.readTransportType() }
    func defaultOutputDeviceID() throws -> AudioObjectID { try AudioDeviceID.readDefaultOutputDevice() }
    func isDeviceAlive(_ device: AudioObjectID) -> Bool { device.isDeviceAlive() }
    func aggregateSubDeviceUIDs(of device: AudioObjectID) -> [String]? { device.aggregateSubDeviceUIDs() }

    func clockDomain(of device: AudioObjectID) -> UInt32 {
        (try? device.read(kAudioDevicePropertyClockDomain, scope: .global, defaultValue: UInt32(0))) ?? 0
    }

    func streamCount(of device: AudioObjectID, scope: AudioScope) -> Int {
        device.streamCount(scope: scope.propertyScope)
    }

    func firstOutputStreamIndex(of device: AudioObjectID) throws -> UInt { try device.firstOutputStreamIndex() }
    func outputStreamChannelCounts(of device: AudioObjectID) -> [Int] { device.outputStreamChannelCounts() }
    func preferredStereoChannels(of device: AudioObjectID) -> (left: Int, right: Int) { device.preferredStereoChannelIndices() }
    func nominalSampleRate(of device: AudioObjectID) throws -> Double { try device.readNominalSampleRate() }

    func bufferFrameSize(of device: AudioObjectID) throws -> UInt32 {
        try device.read(kAudioDevicePropertyBufferFrameSize, scope: .global, defaultValue: UInt32(0))
    }

    func latencyFrames(of device: AudioObjectID, scope: AudioScope) -> UInt32 {
        let deviceLatency = (try? device.read(kAudioDevicePropertyLatency, scope: scope, defaultValue: UInt32(0))) ?? 0
        let safety = (try? device.read(kAudioDevicePropertySafetyOffset, scope: scope, defaultValue: UInt32(0))) ?? 0
        return deviceLatency &+ safety
    }

    func ioWorkgroup(of aggregate: AggregateHandle) -> IOWorkgroup? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyIOThreadOSWorkgroup,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        // The property transfers +1 ownership ("the caller is responsible for releasing").
        var size = UInt32(MemoryLayout<Unmanaged<WorkGroup>?>.size)
        var raw: Unmanaged<WorkGroup>?
        let status = AudioObjectGetPropertyData(aggregate.id, &address, 0, nil, &size, &raw)
        guard status == noErr, let raw else { return nil }
        return IOWorkgroup(raw.takeRetainedValue())
    }

    func processIDs() throws -> [AudioObjectID] { try AudioObjectID.readProcessList() }
    func processPID(of process: AudioObjectID) throws -> pid_t { try process.readProcessPID() }
    func processBundleID(of process: AudioObjectID) -> String? { process.readProcessBundleID() }
    func processIsRunningOutput(_ process: AudioObjectID) -> Bool { process.readProcessIsRunningOutput() }

    func tapFormat(of tap: TapHandle) throws -> AudioStreamBasicDescription {
        try tap.id.readAudioTapStreamBasicDescription()
    }

    func waitUntilReady(_ aggregate: AggregateHandle, timeout: TimeInterval) -> Bool {
        aggregate.id.waitUntilReady(timeout: timeout)
    }

    // MARK: Property writes

    func setNominalSampleRate(_ rate: Double, on member: BusMemberUID) throws {
        guard let device = deviceID(forUID: member.rawValue) else {
            writeLog.record(.nominalSampleRate, target: .device(member), status: kAudioHardwareBadObjectError)
            throw HALError(operation: "resolve \(member)", status: kAudioHardwareBadObjectError)
        }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value = Float64(rate)
        let status = AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<Float64>.size), &value)
        writeLog.record(.nominalSampleRate, target: .device(member), status: status)
        try check(status, "set nominal sample rate")
    }

    func setHardwareBufferFrameSize(_ frames: UInt32, on member: BusMemberUID) throws {
        guard let device = deviceID(forUID: member.rawValue) else {
            writeLog.record(.hardwareBufferFrameSize, target: .device(member), status: kAudioHardwareBadObjectError)
            throw HALError(operation: "resolve \(member)", status: kAudioHardwareBadObjectError)
        }
        let status = writeBufferFrameSize(frames, on: device)
        writeLog.record(.hardwareBufferFrameSize, target: .device(member), status: status)
        try check(status, "set hardware buffer size")
    }

    func setAggregateBufferFrameSize(_ frames: UInt32, on aggregate: AggregateHandle) throws {
        let status = writeBufferFrameSize(frames, on: aggregate.id)
        writeLog.record(.aggregateBufferFrameSize, target: .aggregate(aggregate.id), status: status)
        try check(status, "set aggregate buffer size")
    }

    private func writeBufferFrameSize(_ frames: UInt32, on object: AudioObjectID) -> OSStatus {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value = frames
        return AudioObjectSetPropertyData(object, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value)
    }

    func setInputStreamUsage(_ flags: [UInt32], ioProc: IOProcHandle, on aggregate: AggregateHandle) throws {
        guard let proc = ioProc.proc else {
            writeLog.record(.ioProcStreamUsage, target: .aggregate(aggregate.id), status: kAudioHardwareIllegalOperationError)
            throw HALError(operation: "stream usage without IO proc", status: kAudioHardwareIllegalOperationError)
        }
        // AudioHardwareIOProcStreamUsage is a variable-length C struct:
        //   { void* mIOProc; UInt32 mNumberStreams; UInt32 mStreamIsOn[mNumberStreams]; }
        let headerSize = MemoryLayout<UnsafeMutableRawPointer>.size + MemoryLayout<UInt32>.size
        let totalSize = BusStreamUsage.structByteCount(streams: flags.count)
        let raw = UnsafeMutableRawPointer.allocate(byteCount: totalSize, alignment: MemoryLayout<UnsafeMutableRawPointer>.alignment)
        defer { raw.deallocate() }
        raw.storeBytes(of: unsafeBitCast(proc, to: UnsafeMutableRawPointer.self), as: UnsafeMutableRawPointer.self)
        raw.storeBytes(of: UInt32(flags.count), toByteOffset: MemoryLayout<UnsafeMutableRawPointer>.size, as: UInt32.self)
        for (i, flag) in flags.enumerated() {
            raw.advanced(by: headerSize + i * MemoryLayout<UInt32>.size).storeBytes(of: flag, as: UInt32.self)
        }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyIOProcStreamUsage,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectSetPropertyData(aggregate.id, &address, 0, nil, UInt32(totalSize), raw)
        writeLog.record(.ioProcStreamUsage, target: .aggregate(aggregate.id), status: status)
        try check(status, "set IO proc stream usage")
    }

    func setTapList(_ taps: [AggregateTapEntry], on aggregate: AggregateHandle) throws {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioAggregateDevicePropertyTapList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        // The property is a CFArray of tap UID strings (not the description's sub-tap dictionaries).
        var list = taps.map { $0.uuid.uuidString as CFString } as CFArray
        let status = withUnsafeMutablePointer(to: &list) {
            AudioObjectSetPropertyData(aggregate.id, &address, 0, nil, UInt32(MemoryLayout<CFArray>.size), $0)
        }
        writeLog.record(.tapList, target: .aggregate(aggregate.id), status: status)
        try check(status, "set tap list")
    }

    // MARK: Lifecycle

    func createTap(_ spec: TapSpec) throws -> TapHandle {
        let description: CATapDescription
        switch spec.scope {
        case .processes(let ids):
            description = CATapDescription(processes: ids, deviceUID: spec.source.rawValue, stream: spec.streamIndex)
        case .excluding(let ids):
            description = CATapDescription(excludingProcesses: ids, deviceUID: spec.source.rawValue, stream: spec.streamIndex)
        }
        description.uuid = spec.uuid
        description.muteBehavior = .mutedWhenTapped
        description.isPrivate = true
        if !spec.bundleIDs.isEmpty {
            description.bundleIDs = spec.bundleIDs
            description.isProcessRestoreEnabled = spec.processRestoreEnabled
        }
        var tapID = AudioObjectID.unknown
        try check(AudioHardwareCreateProcessTap(description, &tapID), "create process tap")
        CrashGuard.trackTap(tapID)
        return TapHandle(id: tapID, uuid: spec.uuid)
    }

    func destroyTap(_ tap: TapHandle) throws {
        CrashGuard.untrackTap(tap.id)
        try check(AudioHardwareDestroyProcessTap(tap.id), "destroy process tap")
    }

    func createMeterTap(_ spec: MeterTapSpec) throws -> TapHandle {
        var tapID = AudioObjectID.unknown
        try check(AudioHardwareCreateProcessTap(spec.makeDescription(), &tapID), "create meter tap")
        CrashGuard.trackTap(tapID)
        return TapHandle(id: tapID, uuid: spec.uuid)
    }

    func createMeterAggregate(_ spec: MeterAggregateSpec) throws -> AggregateHandle {
        var aggregateID = AudioObjectID.unknown
        try check(AudioHardwareCreateAggregateDevice(spec.makeDescription() as CFDictionary, &aggregateID), "create meter aggregate")
        CrashGuard.trackDevice(aggregateID)
        return AggregateHandle(id: aggregateID)
    }

    func createAggregate(_ spec: AggregateSpec) throws -> AggregateHandle {
        guard let description = spec.makeDescription() else {
            throw HALError(operation: "create aggregate without sub-devices", status: kAudioHardwareIllegalOperationError)
        }
        var aggregateID = AudioObjectID.unknown
        try check(AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregateID), "create aggregate")
        CrashGuard.trackDevice(aggregateID)
        return AggregateHandle(id: aggregateID)
    }

    func destroyAggregate(_ aggregate: AggregateHandle) throws {
        CrashGuard.untrackDevice(aggregate.id)
        try check(AudioHardwareDestroyAggregateDevice(aggregate.id), "destroy aggregate")
    }

    func createIOProc(on aggregate: AggregateHandle, block: @escaping AudioDeviceIOBlock) throws -> IOProcHandle {
        var procID: AudioDeviceIOProcID?
        // NULL queue: the HAL invokes the block on its own real-time IO thread.
        try check(AudioDeviceCreateIOProcIDWithBlock(&procID, aggregate.id, nil, block), "create IO proc")
        let token = nextToken.withLock { value -> UInt64 in value += 1; return value }
        return IOProcHandle(token: token, proc: procID)
    }

    func destroyIOProc(_ ioProc: IOProcHandle, on aggregate: AggregateHandle) throws {
        guard let proc = ioProc.proc else { return }
        try check(AudioDeviceDestroyIOProcID(aggregate.id, proc), "destroy IO proc")
    }

    func start(_ aggregate: AggregateHandle, ioProc: IOProcHandle) throws {
        try check(AudioDeviceStart(aggregate.id, ioProc.proc), "start device")
    }

    func stop(_ aggregate: AggregateHandle, ioProc: IOProcHandle) throws {
        try check(AudioDeviceStop(aggregate.id, ioProc.proc), "stop device")
    }

    // MARK: Listeners

    func addPropertyListener(object: AudioObjectID, address: AudioObjectPropertyAddress, queue: DispatchQueue, handler: @escaping AudioObjectPropertyListenerBlock) throws -> HALListenerToken {
        var addr = address
        try check(AudioObjectAddPropertyListenerBlock(object, &addr, queue, handler), "add property listener")
        return HALListenerToken(object: object, address: address, queue: queue, block: handler)
    }

    func removePropertyListener(_ token: HALListenerToken) throws {
        var addr = token.address
        try check(AudioObjectRemovePropertyListenerBlock(token.object, &addr, token.queue, token.block), "remove property listener")
    }
}

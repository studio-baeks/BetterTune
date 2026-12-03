// FineTune/Audio/HAL/AudioHAL.swift
// The seam between the bus engine and Core Audio (design §2.3, §12 S1).
import AudioToolbox
import Foundation

/// Every HAL call the bus engine needs. `CoreAudioHAL` talks to coreaudiod; tests use fakes.
///
/// Rules the types enforce:
/// - Writes that change a hardware device take a `BusMemberUID` (never a `String`).
/// - Taps can only be device-stream taps scoped to a `CaptureSourceUID` (`TapSpec`).
/// - IO procs are always created with a NULL dispatch queue (the HAL calls them on its own
///   real-time thread).
/// - Every property write is recorded in `writeLog` with its target.
///
/// Calls block (5 to 100 ms for aggregate work, design M4): the bus engine issues them from
/// its `bus-hal` queue, never from the main actor or an IO thread.
nonisolated protocol AudioHAL: Sendable {
    var writeLog: HALWriteLog { get }

    // MARK: Reads

    func deviceIDs() throws -> [AudioObjectID]
    func deviceID(forUID uid: String) -> AudioObjectID?
    func deviceUID(of device: AudioObjectID) throws -> String
    func deviceName(of device: AudioObjectID) throws -> String
    func transportType(of device: AudioObjectID) -> TransportType
    func defaultOutputDeviceID() throws -> AudioObjectID
    func isDeviceAlive(_ device: AudioObjectID) -> Bool
    /// Hardware sub-device UIDs of a user aggregate, nil for a non-aggregate.
    func aggregateSubDeviceUIDs(of device: AudioObjectID) -> [String]?
    func clockDomain(of device: AudioObjectID) -> UInt32

    func streamCount(of device: AudioObjectID, scope: AudioScope) -> Int
    func firstOutputStreamIndex(of device: AudioObjectID) throws -> UInt
    /// Channel count of each output stream, in stream order (a non-stacked aggregate presents
    /// one IO buffer per entry, so this drives `LaneLayout`). Empty when the device has none.
    func outputStreamChannelCounts(of device: AudioObjectID) -> [Int]
    /// Preferred stereo pair, device-global and 0-based across all output streams.
    func preferredStereoChannels(of device: AudioObjectID) -> (left: Int, right: Int)
    func nominalSampleRate(of device: AudioObjectID) throws -> Double
    func bufferFrameSize(of device: AudioObjectID) throws -> UInt32
    /// Device plus stream latency and safety offset in frames, for the given scope.
    func latencyFrames(of device: AudioObjectID, scope: AudioScope) -> UInt32
    /// The IO thread workgroup of an aggregate (helper threads join it), nil when unavailable.
    func ioWorkgroup(of aggregate: AggregateHandle) -> IOWorkgroup?

    func processIDs() throws -> [AudioObjectID]
    func processPID(of process: AudioObjectID) throws -> pid_t
    func processBundleID(of process: AudioObjectID) -> String?
    /// `kAudioProcessPropertyIsRunningOutput`: the process has an IO context running with output.
    func processIsRunningOutput(_ process: AudioObjectID) -> Bool

    func tapFormat(of tap: TapHandle) throws -> AudioStreamBasicDescription
    /// Polls (pumping HAL events) until the aggregate reports alive or `timeout` seconds pass.
    func waitUntilReady(_ aggregate: AggregateHandle, timeout: TimeInterval) -> Bool

    // MARK: Property writes (all recorded in `writeLog`)

    /// Writes the nominal sample rate of a bus member.
    func setNominalSampleRate(_ rate: Double, on member: BusMemberUID) throws
    /// Writes a hardware buffer size. Design I4: never used for interface-class members.
    func setHardwareBufferFrameSize(_ frames: UInt32, on member: BusMemberUID) throws
    /// Writes the aggregate's own buffer size (not a hardware write, design M7).
    func setAggregateBufferFrameSize(_ frames: UInt32, on aggregate: AggregateHandle) throws
    /// Marks which input streams of the aggregate the IO proc reads (`BusStreamUsage`).
    func setInputStreamUsage(_ flags: [UInt32], ioProc: IOProcHandle, on aggregate: AggregateHandle) throws
    /// Replaces the tap list of a (running) aggregate in place. Stalls callbacks 87 to 110 ms
    /// (design M2); idle-only.
    func setTapList(_ taps: [AggregateTapEntry], on aggregate: AggregateHandle) throws

    // MARK: Lifecycle

    func createTap(_ spec: TapSpec) throws -> TapHandle
    func destroyTap(_ tap: TapHandle) throws

    /// A listen-only (unmuted, private, stereo mixdown) tap for a Direct app's level meter.
    func createMeterTap(_ spec: MeterTapSpec) throws -> TapHandle
    /// A private tap-only aggregate (no sub-devices) that carries a meter tap.
    func createMeterAggregate(_ spec: MeterAggregateSpec) throws -> AggregateHandle

    func createAggregate(_ spec: AggregateSpec) throws -> AggregateHandle
    func destroyAggregate(_ aggregate: AggregateHandle) throws

    /// Creates an IO proc with a NULL dispatch queue.
    func createIOProc(on aggregate: AggregateHandle, block: @escaping AudioDeviceIOBlock) throws -> IOProcHandle
    func destroyIOProc(_ ioProc: IOProcHandle, on aggregate: AggregateHandle) throws
    func start(_ aggregate: AggregateHandle, ioProc: IOProcHandle) throws
    func stop(_ aggregate: AggregateHandle, ioProc: IOProcHandle) throws

    // MARK: Listeners

    func addPropertyListener(object: AudioObjectID, address: AudioObjectPropertyAddress, queue: DispatchQueue, handler: @escaping AudioObjectPropertyListenerBlock) throws -> HALListenerToken
    func removePropertyListener(_ token: HALListenerToken) throws
}

// MARK: - Teardown

/// The HAL objects of one bus generation. `teardown` releases them in the order that is
/// safe (same as `TapResources`, generalised to N taps):
/// 1. stop the aggregate, 2. destroy the IO proc (blocks until the callback returns),
/// 3. destroy the aggregate, 4. destroy every tap.
/// It never stops early: a failing step is recorded and the next one still runs, so one
/// bad HAL call cannot leave taps muting processes. Safe to call twice.
nonisolated struct BusGenerationResources: Sendable {
    var taps: [TapHandle] = []
    var aggregate: AggregateHandle?
    var ioProc: IOProcHandle?
    var isStarted = false

    var isEmpty: Bool { taps.isEmpty && aggregate == nil && ioProc == nil }

    /// Returns the errors encountered, in order. The resource set is empty afterwards
    /// regardless of errors (the HAL objects are considered lost, not retried).
    @discardableResult
    mutating func teardown(using hal: some AudioHAL) -> [HALError] {
        var errors: [HALError] = []
        func attempt(_ body: () throws -> Void) {
            do { try body() } catch let e as HALError { errors.append(e) } catch { errors.append(HALError(operation: "\(error)", status: -1)) }
        }
        if let agg = aggregate, let proc = ioProc {
            if isStarted { attempt { try hal.stop(agg, ioProc: proc) } }
            attempt { try hal.destroyIOProc(proc, on: agg) }
        }
        if let agg = aggregate { attempt { try hal.destroyAggregate(agg) } }
        for tap in taps { attempt { try hal.destroyTap(tap) } }
        self = BusGenerationResources()
        return errors
    }
}

extension AudioHAL {
    /// Test HALs that do not model meters refuse them.
    func createMeterTap(_ spec: MeterTapSpec) throws -> TapHandle {
        throw HALError(operation: "create meter tap", status: kAudioHardwareUnsupportedOperationError)
    }

    func createMeterAggregate(_ spec: MeterAggregateSpec) throws -> AggregateHandle {
        throw HALError(operation: "create meter aggregate", status: kAudioHardwareUnsupportedOperationError)
    }
}

// FineTuneTests/SimulatedHAL.swift
// Deterministic Core Audio simulator for the bus controller (design 12 S5). It never touches
// Core Audio: devices, processes, taps, aggregates and IO callbacks are all in memory, and
// time is the injected `SimClock`.
//
// Modelled behaviour (design measurements):
// - M4 build costs: HAL calls block, i.e. consume logical time while callbacks keep running.
// - M2 tap-list stall: `setTapList` stalls the callbacks of that aggregate for 87 to 110 ms.
// - M3 immutable tap descriptions: `mutateTap` always fails.
// - M5 unrelated phase: every aggregate's callbacks start at a random phase of the cycle.
// - A tap mutes its processes only while the aggregate that owns it is started.
// - Device removal silences that device's output; a rate change silences running aggregates.
// - Seeded error injection per call name, by call index, or by rate.
import AudioToolbox
import Foundation
@testable import FineTune

nonisolated struct SimRNG: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

nonisolated final class SimulatedHAL: AudioHAL, @unchecked Sendable {
    struct Config {
        var sampleRate = 8000.0
        var cycleFrames = 80
        var seed: UInt64 = 1
        var errorRate = 0.0
        var costScale = 1.0
    }

    struct Device {
        let id: AudioObjectID
        let uid: String
        var transport: TransportType
        var alive = true
        var rate: Double
        var streams: [Int] = [2]
        var preferred: (left: Int, right: Int) = (0, 1)
    }

    struct SimProcess {
        let object: AudioObjectID
        let pid: pid_t
        var bundle: String
        var deviceUID: String
        var amplitude: Float
    }

    final class Tap {
        let id: AudioObjectID
        let spec: TapSpec
        var aggregate: AudioObjectID?
        init(id: AudioObjectID, spec: TapSpec) { self.id = id; self.spec = spec }
    }

    final class Aggregate {
        let id: AudioObjectID
        let spec: AggregateSpec
        var block: AudioDeviceIOBlock?
        var proc: UInt64?
        var running = false
        var silenced = false
        var stalledUntil: TimeInterval = 0
        var ticker: SimClock.Ticker?
        var hardwareInputsOff = false
        var callbacks = 0
        /// Device UID owning each output buffer (non-stacked: one buffer per sub-device stream).
        var outputOwners: [String] = []
        /// Output peak of the last callback per device UID, and when it happened.
        var lastPeak: [String: (peak: Float, time: TimeInterval)] = [:]
        var input: UnsafeMutablePointer<AudioBufferList>
        var output: UnsafeMutablePointer<AudioBufferList>
        let hardwareBuffers: Int
        init(id: AudioObjectID, spec: AggregateSpec, frames: Int, streams: [[Int]]) {
            self.id = id
            self.spec = spec
            hardwareBuffers = spec.subDevices.count
            var flat: [(owner: String, channels: Int)] = []
            for (i, sub) in spec.subDevices.enumerated() { for ch in streams[i] { flat.append((sub.member.rawValue, ch)) } }
            outputOwners = flat.map(\.owner)
            let inWrapper = AudioBufferList.allocate(maximumBuffers: hardwareBuffers + spec.taps.count)
            input = inWrapper.unsafeMutablePointer
            input.pointee.mNumberBuffers = UInt32(hardwareBuffers + spec.taps.count)
            for i in 0..<(hardwareBuffers + spec.taps.count) {
                let p = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
                p.initialize(repeating: 0, count: frames * 2)
                inWrapper[i] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: p)
            }
            let outWrapper = AudioBufferList.allocate(maximumBuffers: max(1, flat.count))
            output = outWrapper.unsafeMutablePointer
            output.pointee.mNumberBuffers = UInt32(flat.count)
            for (i, entry) in flat.enumerated() {
                let p = UnsafeMutablePointer<Float>.allocate(capacity: frames * entry.channels)
                p.initialize(repeating: 0, count: frames * entry.channels)
                outWrapper[i] = AudioBuffer(mNumberChannels: UInt32(entry.channels), mDataByteSize: UInt32(frames * entry.channels * 4), mData: p)
            }
        }
        deinit {
            for list in [input, output] {
                for b in UnsafeMutableAudioBufferListPointer(list) { b.mData?.deallocate() }
                free(list)
            }
        }
    }

    let clock: SimClock
    let config: Config
    let writeLog = HALWriteLog()
    private var rng: SimRNG
    private var nextID: AudioObjectID = 100
    private var nextToken: UInt64 = 0
    private var devices: [String: Device] = [:]
    private var processes: [AudioObjectID: SimProcess] = [:]
    private var runningOverride: [AudioObjectID: Bool] = [:]
    private var taps: [AudioObjectID: Tap] = [:]
    private var aggregates: [AudioObjectID: Aggregate] = [:]
    private var ioProcs: Set<UInt64> = []
    private var workgroups: [AudioObjectID: FakeWorkgroup] = [:]
    private var defaultUID: String?
    private var timestamp = UnsafeMutablePointer<AudioTimeStamp>.allocate(capacity: 1)

    // Error injection.
    private var failCounts: [String: Int] = [:]
    private var failAlways: Set<String> = []
    private var failAtIndex: Int?
    private(set) var throwingCallIndex = 0
    private(set) var callLog: [String] = []
    /// Device-targeted writes that hit a device that is not a sub-device of a live aggregate.
    private(set) var writeViolations: [String] = []

    // Output recording (render-continuity tests): channel 0 of every callback, per device.
    struct OutputBlock { let time: TimeInterval; let samples: [Float] }
    var recordOutput = false
    private(set) var outputBlocks: [String: [OutputBlock]] = [:]

    /// Largest sample-to-sample step any generation (aggregate) of `device` played in `[from, to]`.
    /// A callback gap (IO stopped or not yet started) counts as silence on both sides, so a
    /// stream that starts or stops on a nonzero sample shows up as a step. Streams are judged
    /// one aggregate at a time; overlapping generations are mixed by the device, not here.
    func maxStep(device: String, from: TimeInterval = 0, to: TimeInterval = .infinity) -> Float {
        worstStep(device: device, from: from, to: to).step
    }

    /// Largest step in the first `window` seconds of each aggregate stream of `device`. A source
    /// that leaves a device mid-wave cuts the old stream by itself (an app that stops cannot be
    /// smoothed), so a device switch is judged by how its new streams start.
    func maxStartStep(device: String, window: TimeInterval) -> (step: Float, stream: String, time: TimeInterval) {
        var worst: (step: Float, stream: String, time: TimeInterval) = (0, "", 0)
        for (key, blocks) in outputBlocks where key.hasPrefix(device + "#") {
            guard let first = blocks.first?.time else { continue }
            var previous: Float = 0
            for block in blocks where block.time <= first + window {
                for s in block.samples {
                    if abs(s - previous) > worst.step { worst = (abs(s - previous), key, block.time) }
                    previous = s
                }
            }
        }
        return worst
    }

    /// `maxStep` with where it happened: the aggregate stream and the callback time.
    func worstStep(device: String, from: TimeInterval = 0, to: TimeInterval = .infinity) -> (step: Float, stream: String, time: TimeInterval) {
        let period = Double(config.cycleFrames) / config.sampleRate
        var worst: (step: Float, stream: String, time: TimeInterval) = (0, "", 0)
        for (key, blocks) in outputBlocks where key.hasPrefix(device + "#") {
            var previous: Float = 0
            var lastEnd: TimeInterval = -1
            for block in blocks where block.time >= from && block.time <= to {
                if lastEnd >= 0 && block.time - lastEnd > period * 1.5, abs(previous) > worst.step { worst = (abs(previous), key + " stop", lastEnd) }
                if lastEnd >= 0 && block.time - lastEnd > period * 1.5 { previous = 0 }
                for s in block.samples {
                    if abs(s - previous) > worst.step { worst = (abs(s - previous), key, block.time) }
                    previous = s
                }
                lastEnd = block.time + period
            }
        }
        return worst
    }

    // Audibility monitor.
    struct Gap: Equatable { let device: String; let start: TimeInterval; let length: TimeInterval }
    private(set) var gaps: [Gap] = []
    private var gapStart: [String: TimeInterval] = [:]
    private var monitor: SimClock.Ticker?

    init(clock: SimClock, config: Config = Config()) {
        self.clock = clock
        self.config = config
        rng = SimRNG(seed: config.seed)
        timestamp.initialize(to: AudioTimeStamp())
    }

    deinit { timestamp.deallocate() }

    // MARK: Scenario control

    @discardableResult
    func addDevice(_ uid: String, transport: TransportType = .builtIn, rate: Double? = nil) -> AudioObjectID {
        let id = fresh()
        devices[uid] = Device(id: id, uid: uid, transport: transport, rate: rate ?? config.sampleRate)
        if defaultUID == nil { defaultUID = uid }
        fire(.system, kAudioHardwarePropertyDevices)
        return id
    }

    func removeDevice(_ uid: String) {
        devices[uid]?.alive = false
        if defaultUID == uid { defaultUID = devices.values.first { $0.alive }?.uid; fire(.system, kAudioHardwarePropertyDefaultOutputDevice) }
        fire(.system, kAudioHardwarePropertyDevices)
    }

    func reviveDevice(_ uid: String) { devices[uid]?.alive = true; fire(.system, kAudioHardwarePropertyDevices) }

    /// Output stream layout of a device (channel count per stream) and its preferred stereo pair.
    func setStreams(_ uid: String, _ streams: [Int], preferred: (left: Int, right: Int) = (0, 1)) {
        devices[uid]?.streams = streams
        devices[uid]?.preferred = preferred
    }

    /// The device's callbacks stop for good (a hung aggregate): every aggregate that is
    /// started, or only the one of bus `bus` generation `generation`.
    func freeze(bus: String? = nil, generation: Int? = nil) {
        for a in aggregates.values {
            if let bus, let g = busGeneration(of: a), g.bus != bus || (generation != nil && g.generation != generation) { continue }
            a.stalledUntil = .infinity
        }
    }

    // MARK: Listeners (fired synchronously, like an inline queue)

    private var listeners: [(token: HALListenerToken, selector: AudioObjectPropertySelector)] = []
    var listenerCount: Int { listeners.count }

    func fire(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) {
        for entry in listeners where entry.token.object == object && entry.selector == selector {
            var address = entry.token.address
            entry.token.block(1, &address)
        }
    }

    /// A rate change silences every running aggregate that has the device (design C).
    func setRate(_ uid: String, _ rate: Double) {
        devices[uid]?.rate = rate
        for a in aggregates.values where a.spec.subDevices.contains(where: { $0.member.rawValue == uid }) { a.silenced = true }
        if let id = devices[uid]?.id { fire(id, kAudioDevicePropertyNominalSampleRate) }
    }

    func setDefault(_ uid: String) { defaultUID = uid; fire(.system, kAudioHardwarePropertyDefaultOutputDevice) }

    @discardableResult
    func addProcess(pid: pid_t, bundle: String, device: String, amplitude: Float = 0.2) -> AudioObjectID {
        let object = AudioObjectID(1000) + AudioObjectID(pid)
        processes[object] = SimProcess(object: object, pid: pid, bundle: bundle, deviceUID: device, amplitude: amplitude)
        return object
    }

    func setAmplitude(pid: pid_t, _ amplitude: Float) { processes[AudioObjectID(1000) + AudioObjectID(pid)]?.amplitude = amplitude }
    /// Sets what `kAudioProcessPropertyIsRunningOutput` reads for a process (default: it has
    /// signal) and fires the listeners, like coreaudiod does.
    func setRunningOutput(pid: pid_t, _ on: Bool) {
        let object = AudioObjectID(1000) + AudioObjectID(pid)
        runningOverride[object] = on
        fire(object, kAudioProcessPropertyIsRunningOutput)
    }
    func removeProcess(pid: pid_t) { processes.removeValue(forKey: AudioObjectID(1000) + AudioObjectID(pid)) }
    func moveProcess(pid: pid_t, to device: String) { processes[AudioObjectID(1000) + AudioObjectID(pid)]?.deviceUID = device }

    func failNext(_ call: String, times: Int = 1) { failCounts[call, default: 0] += times }
    func failAlways(_ call: String) { failAlways.insert(call) }
    func clearFailures() { failCounts = [:]; failAlways = []; failAtIndex = nil }
    /// Fails the n-th (0-based) non-destroy HAL call from now on.
    func failCall(atIndex n: Int) { failAtIndex = throwingCallIndex + n }

    // MARK: Introspection

    var liveTaps: [Tap] { taps.values.sorted { $0.id < $1.id } }
    var liveAggregates: [Aggregate] { aggregates.values.sorted { $0.id < $1.id } }
    var liveIOProcCount: Int { ioProcs.count }
    var liveObjectCount: Int { taps.count + aggregates.count + ioProcs.count }
    var runningAggregates: [Aggregate] { liveAggregates.filter(\.running) }
    var processList: [SimProcess] { processes.values.sorted { $0.pid < $1.pid } }

    /// Bus id and generation encoded in an aggregate's name.
    func busGeneration(of aggregate: Aggregate) -> (bus: String, generation: Int)? {
        if case .bus(_, let bus, let generation) = BusAggregateName.classify(aggregate.spec.name) { return (bus, generation) }
        return nil
    }

    /// Process objects a live tap reads: processes playing to its source device, restricted to the include list or minus the excluded ones.
    func capturedProcesses(by tap: Tap) -> Set<AudioObjectID> {
        let onSource = processes.values.filter { $0.deviceUID == tap.spec.source.rawValue }.map(\.object)
        switch tap.spec.scope {
        case .processes(let ids): return Set(ids.filter { processes[$0]?.deviceUID == tap.spec.source.rawValue })
        case .excluding(let ids): return Set(onSource).subtracting(ids)
        }
    }

    /// Processes that play raw (no started aggregate reads them) per device.
    func rawLevel(_ uid: String) -> Float {
        var covered = Set<AudioObjectID>()
        for a in aggregates.values where a.running {
            for entry in a.spec.taps {
                if let tap = taps.values.first(where: { $0.spec.uuid == entry.uuid }) { covered.formUnion(capturedProcesses(by: tap)) }
            }
        }
        return processes.values.filter { $0.deviceUID == uid && !covered.contains($0.object) }.reduce(0) { $0 + $1.amplitude }
    }

    func demand(_ uid: String) -> Float { processes.values.filter { $0.deviceUID == uid }.reduce(0) { $0 + $1.amplitude } }

    /// Starts recording audibility gaps per device (every `period` seconds of logical time).
    func startMonitor(period: TimeInterval = 0.01) {
        monitor = clock.addTicker(firstDue: clock.now + period, period: period) { [unowned self] t in sampleAudibility(t) }
    }

    private func sampleAudibility(_ t: TimeInterval) {
        for uid in devices.keys {
            let needed = demand(uid) > 0.01 && devices[uid]?.alive == true
            var level = rawLevel(uid)
            for a in aggregates.values { if let p = a.lastPeak[uid], t - p.time <= 0.025 { level += p.peak } }
            if needed && level < 0.01 {
                if gapStart[uid] == nil { gapStart[uid] = t }
            } else if let s = gapStart.removeValue(forKey: uid) {
                gaps.append(Gap(device: uid, start: s, length: t - s))
            }
        }
    }

    func longestGap(device: String, after: TimeInterval = 0) -> TimeInterval {
        var m = gaps.filter { $0.device == device && $0.start >= after }.map(\.length).max() ?? 0
        if let s = gapStart[device], s >= after { m = max(m, clock.now - s) }
        return m
    }

    // MARK: Cost, failure and bookkeeping

    private func fresh() -> AudioObjectID { defer { nextID += 1 }; return nextID }

    private func cost(_ base: Double, spread: Double = 0.3) {
        let u = Double(rng.next() % 1000) / 1000
        clock.consume(base * (1 - spread + 2 * spread * u) * config.costScale)
    }

    /// Records the call, spends its cost, and throws when an injection matches. Destroy calls
    /// never fail by index or rate (a failed destroy leaks the object, which tests cover apart).
    private func call(_ name: String, cost base: Double, destroy: Bool = false) throws {
        callLog.append(name)
        cost(base)
        if !destroy {
            defer { throwingCallIndex += 1 }
            var fail = failAlways.contains(name) || failAtIndex == throwingCallIndex
            if let n = failCounts[name], n > 0 { failCounts[name] = n - 1; fail = true }
            if config.errorRate > 0, Double(rng.next() % 10_000) / 10_000 < config.errorRate { fail = true }
            if fail { throw HALError(operation: name, status: -10) }
        }
    }

    private func checkMember(_ member: BusMemberUID, _ what: String) {
        let ok = aggregates.values.contains { $0.spec.subDevices.contains { $0.member == member } }
        if !ok { writeViolations.append("\(what) on \(member.rawValue)") }
    }

    // MARK: Reads

    func deviceIDs() throws -> [AudioObjectID] { devices.values.filter(\.alive).map(\.id).sorted() }
    func deviceID(forUID uid: String) -> AudioObjectID? { devices[uid].flatMap { $0.alive ? $0.id : nil } }
    func deviceUID(of device: AudioObjectID) throws -> String {
        guard let d = devices.values.first(where: { $0.id == device }) else { throw HALError(operation: "uid", status: -1) }
        return d.uid
    }
    func deviceName(of device: AudioObjectID) throws -> String { try deviceUID(of: device) }
    func transportType(of device: AudioObjectID) -> TransportType { devices.values.first { $0.id == device }?.transport ?? .builtIn }
    func defaultOutputDeviceID() throws -> AudioObjectID {
        guard let uid = defaultUID, let id = deviceID(forUID: uid) else { throw HALError(operation: "default", status: -1) }
        return id
    }
    func isDeviceAlive(_ device: AudioObjectID) -> Bool { devices.values.first { $0.id == device }?.alive ?? false }
    func aggregateSubDeviceUIDs(of device: AudioObjectID) -> [String]? { nil }
    func clockDomain(of device: AudioObjectID) -> UInt32 { 0 }
    func streamCount(of device: AudioObjectID, scope: AudioScope) -> Int {
        if let a = aggregates[device] { return scope == .input ? a.hardwareBuffers + a.spec.taps.count : a.outputOwners.count }
        return devices.values.first { $0.id == device }?.streams.count ?? 1
    }
    func firstOutputStreamIndex(of device: AudioObjectID) throws -> UInt { 0 }
    func outputStreamChannelCounts(of device: AudioObjectID) -> [Int] { devices.values.first { $0.id == device }?.streams ?? [] }
    func preferredStereoChannels(of device: AudioObjectID) -> (left: Int, right: Int) { devices.values.first { $0.id == device }?.preferred ?? (0, 1) }
    func nominalSampleRate(of device: AudioObjectID) throws -> Double {
        guard let d = devices.values.first(where: { $0.id == device }) else { throw HALError(operation: "rate", status: -1) }
        return d.rate
    }
    func bufferFrameSize(of device: AudioObjectID) throws -> UInt32 { UInt32(config.cycleFrames) }
    func latencyFrames(of device: AudioObjectID, scope: AudioScope) -> UInt32 { 0 }
    func ioWorkgroup(of aggregate: AggregateHandle) -> IOWorkgroup? {
        guard aggregates[aggregate.id] != nil else { return nil }
        if let existing = workgroups[aggregate.id] { return existing.group }
        let fake = FakeWorkgroup("agg\(aggregate.id)")
        workgroups[aggregate.id] = fake
        return fake.group
    }
    /// The fake workgroup handed out for an aggregate (one per aggregate, so a rebuild gets a new one).
    func workgroup(of aggregate: AggregateHandle) -> FakeWorkgroup? { workgroups[aggregate.id] }
    /// Every workgroup handed out so far, oldest aggregate first.
    var issuedWorkgroups: [FakeWorkgroup] { workgroups.keys.sorted().compactMap { workgroups[$0] } }
    func processIDs() throws -> [AudioObjectID] { processes.keys.sorted() }
    func processPID(of process: AudioObjectID) throws -> pid_t {
        guard let p = processes[process] else { throw HALError(operation: "pid", status: -1) }
        return p.pid
    }
    func processBundleID(of process: AudioObjectID) -> String? { processes[process]?.bundle }
    func processIsRunningOutput(_ process: AudioObjectID) -> Bool {
        guard let p = processes[process] else { return false }
        return runningOverride[process] ?? (p.amplitude > 0)
    }
    func tapFormat(of tap: TapHandle) throws -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(mSampleRate: config.sampleRate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagsNativeFloatPacked,
                                    mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
    }
    func waitUntilReady(_ aggregate: AggregateHandle, timeout: TimeInterval) -> Bool {
        callLog.append("waitUntilReady")
        let wait = 0.03 + Double(rng.next() % 90) / 1000
        if failAlways.contains("waitUntilReady") || (failCounts["waitUntilReady"] ?? 0) > 0 {
            if let n = failCounts["waitUntilReady"], n > 0 { failCounts["waitUntilReady"] = n - 1 }
            clock.consume(timeout)
            return false
        }
        clock.consume(wait)
        return aggregates[aggregate.id] != nil
    }

    // MARK: Writes

    func setNominalSampleRate(_ rate: Double, on member: BusMemberUID) throws {
        writeLog.record(.nominalSampleRate, target: .device(member), status: noErr)
        checkMember(member, "rate")
        try call("setNominalSampleRate", cost: 0.01)
        devices[member.rawValue]?.rate = rate
    }
    func setHardwareBufferFrameSize(_ frames: UInt32, on member: BusMemberUID) throws {
        writeLog.record(.hardwareBufferFrameSize, target: .device(member), status: noErr)
        checkMember(member, "buffer")
        try call("setHardwareBufferFrameSize", cost: 0.01)
    }
    func setAggregateBufferFrameSize(_ frames: UInt32, on aggregate: AggregateHandle) throws {
        writeLog.record(.aggregateBufferFrameSize, target: .aggregate(aggregate.id), status: noErr)
        try call("setAggregateBufferFrameSize", cost: 0.008)
    }
    func setInputStreamUsage(_ flags: [UInt32], ioProc: IOProcHandle, on aggregate: AggregateHandle) throws {
        writeLog.record(.ioProcStreamUsage, target: .aggregate(aggregate.id), status: noErr)
        try call("setInputStreamUsage", cost: 0.005)
        guard let a = aggregates[aggregate.id] else { return }
        for (i, f) in flags.enumerated() where f == 0 && i < a.hardwareBuffers {
            UnsafeMutableAudioBufferListPointer(a.input)[i].mData = nil
            UnsafeMutableAudioBufferListPointer(a.input)[i].mDataByteSize = 0
        }
        a.hardwareInputsOff = true
    }
    func setTapList(_ taps: [AggregateTapEntry], on aggregate: AggregateHandle) throws {
        writeLog.record(.tapList, target: .aggregate(aggregate.id), status: noErr)
        try call("setTapList", cost: 0.014)
        aggregates[aggregate.id]?.stalledUntil = clock.now + 0.087 + Double(rng.next() % 24) / 1000
    }

    /// Measured M3: a tap's description cannot change after creation.
    func mutateTap(_ tap: TapHandle) throws { throw HALError(operation: "mutateTap", status: -3) }

    // MARK: Lifecycle

    func createTap(_ spec: TapSpec) throws -> TapHandle {
        try call("createTap", cost: 0.008)
        let t = Tap(id: fresh(), spec: spec)
        taps[t.id] = t
        return TapHandle(id: t.id, uuid: spec.uuid)
    }
    func destroyTap(_ tap: TapHandle) throws {
        try call("destroyTap", cost: 0.005, destroy: true)
        taps.removeValue(forKey: tap.id)
    }
    func createAggregate(_ spec: AggregateSpec) throws -> AggregateHandle {
        try call("createAggregate", cost: 0.04)
        guard spec.makeDescription() != nil else { throw HALError(operation: "createAggregate", status: -2) }
        let a = Aggregate(id: fresh(), spec: spec, frames: config.cycleFrames,
                          streams: spec.subDevices.map { devices[$0.member.rawValue]?.streams ?? [2] })
        aggregates[a.id] = a
        for entry in spec.taps { taps.values.first { $0.spec.uuid == entry.uuid }?.aggregate = a.id }
        return AggregateHandle(id: a.id)
    }
    func destroyAggregate(_ aggregate: AggregateHandle) throws {
        try call("destroyAggregate", cost: 0.02, destroy: true)
        if let a = aggregates.removeValue(forKey: aggregate.id), let t = a.ticker { clock.remove(t) }
    }
    func createIOProc(on aggregate: AggregateHandle, block: @escaping AudioDeviceIOBlock) throws -> IOProcHandle {
        try call("createIOProc", cost: 0.003)
        nextToken += 1
        ioProcs.insert(nextToken)
        aggregates[aggregate.id]?.block = block
        aggregates[aggregate.id]?.proc = nextToken
        return IOProcHandle(token: nextToken, proc: nil)
    }
    func destroyIOProc(_ ioProc: IOProcHandle, on aggregate: AggregateHandle) throws {
        try call("destroyIOProc", cost: 0.003, destroy: true)
        ioProcs.remove(ioProc.token)
        if let a = aggregates[aggregate.id] {
            a.block = nil
            if let t = a.ticker { clock.remove(t); a.ticker = nil }
            a.running = false
        }
    }
    func start(_ aggregate: AggregateHandle, ioProc: IOProcHandle) throws {
        try call("start", cost: 0.025)
        guard let a = aggregates[aggregate.id], a.block != nil else { throw HALError(operation: "start", status: -4) }
        a.running = true
        let period = Double(config.cycleFrames) / config.sampleRate
        let phase = Double(rng.next() % 1000) / 1000 * period
        a.ticker = clock.addTicker(firstDue: clock.now + phase, period: period) { [unowned self, unowned a] t in callback(a, t) }
    }
    func stop(_ aggregate: AggregateHandle, ioProc: IOProcHandle) throws {
        try call("stop", cost: 0.015)
        if let a = aggregates[aggregate.id] {
            a.running = false
            if let t = a.ticker { clock.remove(t); a.ticker = nil }
        }
    }

    func addPropertyListener(object: AudioObjectID, address: AudioObjectPropertyAddress, queue: DispatchQueue, handler: @escaping AudioObjectPropertyListenerBlock) throws -> HALListenerToken {
        try call("addPropertyListener", cost: 0.001)
        let token = HALListenerToken(object: object, address: address, queue: queue, block: handler)
        listeners.append((token, address.mSelector))
        return token
    }
    func removePropertyListener(_ token: HALListenerToken) throws {
        listeners.removeAll { $0.token === token }
    }

    // MARK: Callback

    private func callback(_ a: Aggregate, _ time: TimeInterval) {
        guard a.running, let block = a.block, time >= a.stalledUntil else { return }
        let frames = config.cycleFrames
        let rate = config.sampleRate
        let inBuffers = UnsafeMutableAudioBufferListPointer(a.input)
        // Tap buffers trail the hardware input buffers (design 3.4).
        for (k, entry) in a.spec.taps.enumerated() {
            guard let data = inBuffers[a.hardwareBuffers + k].mData?.assumingMemoryBound(to: Float.self) else { continue }
            memset(data, 0, frames * 8)
            guard let tap = taps.values.first(where: { $0.spec.uuid == entry.uuid }) else { continue }
            for object in capturedProcesses(by: tap) {
                guard let p = processes[object], p.amplitude > 0 else { continue }
                let f = 150 + Double(p.pid % 9) * 70
                var i = 0
                while i < frames {
                    let s = p.amplitude * Float(sin(2 * Double.pi * f * (time + Double(i) / rate)))
                    data[2 * i] += s
                    data[2 * i + 1] += s
                    i += 1
                }
            }
        }
        if !a.hardwareInputsOff {
            for i in 0..<a.hardwareBuffers { if let d = inBuffers[i].mData { memset(d, 0x3f, frames * 8) } }
        }
        let outBuffers = UnsafeMutableAudioBufferListPointer(a.output)
        for i in 0..<outBuffers.count { if let d = outBuffers[i].mData { memset(d, 0, Int(outBuffers[i].mDataByteSize)) } }
        block(timestamp, UnsafePointer(a.input), timestamp, a.output, timestamp)
        a.callbacks += 1
        var peaks: [String: Float] = [:]
        for i in 0..<outBuffers.count {
            guard let d = outBuffers[i].mData?.assumingMemoryBound(to: Float.self) else { continue }
            let owner = a.outputOwners[i]
            let count = Int(outBuffers[i].mDataByteSize) / 4
            if a.silenced || devices[owner]?.alive != true { memset(d, 0, count * 4) }
            if recordOutput {
                let ch = max(1, Int(outBuffers[i].mNumberChannels))
                outputBlocks["\(owner)#\(a.id)", default: []].append(OutputBlock(time: time, samples: (0..<(count / ch)).map { d[$0 * ch] }))
            }
            var peak = peaks[owner] ?? 0
            var j = 0
            while j < count { peak = max(peak, abs(d[j])); j += 1 }
            peaks[owner] = peak
        }
        for sub in a.spec.subDevices { a.lastPeak[sub.member.rawValue] = (peaks[sub.member.rawValue] ?? 0, time) }
    }
}

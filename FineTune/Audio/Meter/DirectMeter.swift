// FineTune/Audio/Meter/DirectMeter.swift
// BetterTune: level meters for Direct apps, without touching their audio.
//
// A Direct app is never tapped, so it has no level. This adds a listen-only path: one private,
// UNMUTED stereo-mixdown process tap per playing Direct app, read by an IO proc of its own
// tap-only aggregate (no sub-devices). The tap does not take over the app's audio (that is what
// `mutedWhenTapped` does), the aggregate has no output and no clock device, so nothing is written to any
// hardware device (no sample rate, no buffer size) and nothing is played or written back. The IO
// proc only reads the peak of each buffer, with the same smoothing as the Sounds rows.
import Accelerate
import AudioToolbox
import Foundation
import os

// MARK: - HAL specs

/// A listen-only tap on one app: stereo mixdown of its processes, never muting, always private.
nonisolated struct MeterTapSpec: Sendable, Equatable {
    var processes: [AudioObjectID]
    var uuid: UUID = UUID()

    func makeDescription() -> CATapDescription {
        let description = CATapDescription(stereoMixdownOfProcesses: processes)
        description.uuid = uuid
        description.muteBehavior = .unmuted
        description.isPrivate = true
        return description
    }
}

/// A private tap-only aggregate: it carries the tap and nothing else.
nonisolated struct MeterAggregateSpec: Sendable, Equatable {
    var name: String
    var uid: String = UUID().uuidString
    var tapUUID: UUID

    /// No sub-device list entries, no main or clock device: it never touches an audio device.
    func makeDescription() -> [String: Any] {
        [
            kAudioAggregateDeviceNameKey: name,
            kAudioAggregateDeviceUIDKey: uid,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceSubDeviceListKey: [[String: Any]](),
            kAudioAggregateDeviceTapListKey: AggregateSpec.tapListEntries([AggregateTapEntry(uuid: tapUUID, driftCompensation: false)])
        ]
    }
}

// MARK: - Level model

/// The level model of the app meters: peak over every channel of the buffer, smoothed with the
/// factor the legacy tap uses (0.3 per callback).
nonisolated enum MeterLevel {
    static let smoothingFactor: Float = 0.3

    static func smooth(previous: Float, rawPeak: Float) -> Float {
        previous + smoothingFactor * (min(max(rawPeak, 0), 1) - previous)
    }

    /// Peak magnitude over all float32 buffers. Safe on the audio thread (no allocation).
    static func peak(of list: UnsafePointer<AudioBufferList>) -> Float {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        var peak: Float = 0
        for buffer in buffers {
            guard let data = buffer.mData else { continue }
            let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
            guard count > 0 else { continue }
            var bufferPeak: Float = 0
            vDSP_maxmgv(data.assumingMemoryBound(to: Float.self), 1, &bufferPeak, vDSP_Length(count))
            if bufferPeak > peak { peak = bufferPeak }
        }
        return peak
    }
}

/// A float shared between the IO thread (writer) and the main actor (reader). Aligned Float32
/// reads and writes are atomic on the supported platforms (same assumption as the legacy tap).
nonisolated final class MeterLevelBox: @unchecked Sendable {
    nonisolated(unsafe) var level: Float = 0
}

// MARK: - Policy

/// Which Direct apps get a meter.
nonisolated struct DirectMeterInput: Equatable, Sendable {
    var isRunningOutput: Bool
    var performanceModeActive: Bool
    /// FaceTime, Zoom, Teams, Discord (rule category `.call`): echo cancellation, stay meterless.
    var isCallApp: Bool
    /// The app outputs to a device on the protected (performance) list.
    var onProtectedDevice: Bool
    var isOwnProcess: Bool
    /// Hidden Direct apps are not shown, so they get no meter.
    var isHidden: Bool = false
}

nonisolated enum DirectMeterPolicy {
    static func allows(_ input: DirectMeterInput) -> Bool {
        input.isRunningOutput
            && !input.performanceModeActive
            && !input.isCallApp
            && !input.onProtectedDevice
            && !input.isOwnProcess
            && !input.isHidden
    }
}

// MARK: - One meter tap

/// The HAL objects of one meter: tap, aggregate, IO proc. Created off the main actor.
nonisolated final class DirectMeterTap: @unchecked Sendable {
    let pid: pid_t
    private let box = MeterLevelBox()
    private let hal: any AudioHAL
    private let lock = NSLock()
    private var resources = BusGenerationResources()

    var level: Float { box.level }
    var isLive: Bool { lock.withLock { !resources.isEmpty } }

    /// Builds and starts the meter. Throws (after tearing down what was built) when any step fails.
    init(hal: any AudioHAL, pid: pid_t, processes: [AudioObjectID], aggregateName: String) throws {
        self.hal = hal
        self.pid = pid
        var built = BusGenerationResources()
        do {
            let tap = try hal.createMeterTap(MeterTapSpec(processes: processes))
            built.taps = [tap]
            let aggregate = try hal.createMeterAggregate(MeterAggregateSpec(name: aggregateName, tapUUID: tap.uuid))
            built.aggregate = aggregate
            _ = hal.waitUntilReady(aggregate, timeout: 1.0)
            let box = self.box
            let proc = try hal.createIOProc(on: aggregate) { _, inInputData, _, _, _ in
                box.level = MeterLevel.smooth(previous: box.level, rawPeak: MeterLevel.peak(of: inInputData))
            }
            built.ioProc = proc
            try hal.start(aggregate, ioProc: proc)
            built.isStarted = true
        } catch {
            built.teardown(using: hal)
            throw error
        }
        resources = built
    }

    /// Stops the IO proc and destroys aggregate then tap. Blocks until the IO callback returned.
    func stop() {
        lock.withLock { _ = resources.teardown(using: hal) }
        box.level = 0
    }

    deinit { stop() }
}

// MARK: - Manager

/// One meter tap per wanted Direct app; `reconcile` creates and destroys them on the HAL queue.
@MainActor
final class DirectMeterManager {
    nonisolated struct Target: Equatable, Sendable {
        let pid: pid_t
        let processObjects: [AudioObjectID]
    }

    private nonisolated final class Slot: @unchecked Sendable {
        let target: Target
        private let lock = NSLock()
        private var tap: DirectMeterTap?
        private var cancelled = false
        private var failed = false
        init(target: Target) { self.target = target }

        var level: Float? { lock.withLock { tap?.level } }
        var hasFailed: Bool { lock.withLock { failed } }
        var isLive: Bool { lock.withLock { tap != nil } }

        func install(_ built: DirectMeterTap?) {
            let discard: DirectMeterTap? = lock.withLock {
                guard let built else { failed = true; return nil }
                if cancelled { return built }
                tap = built
                return nil
            }
            discard?.stop()
        }

        func cancel() -> DirectMeterTap? {
            lock.withLock { cancelled = true; defer { tap = nil }; return tap }
        }
    }

    typealias Executor = (@escaping @Sendable () -> Void) -> Void
    private nonisolated static let logger = Logger(subsystem: "com.studiobaeks.BetterTune", category: "DirectMeter")
    /// HAL calls block for tens of milliseconds: one serial utility queue, never the main actor.
    private nonisolated static let queue = DispatchQueue(label: "direct-meter-hal", qos: .utility)

    private let hal: any AudioHAL
    private let ownerPID: Int32
    private let executor: Executor
    private var slots: [pid_t: Slot] = [:]
    /// Apps whose meter failed to build: not retried until they stop and start again.
    private var failedPIDs: Set<pid_t> = []

    init(hal: any AudioHAL, ownerPID: Int32 = getpid(), executor: @escaping Executor = { work in DirectMeterManager.queue.async(execute: work) }) {
        self.hal = hal
        self.ownerPID = ownerPID
        self.executor = executor
    }

    var activePIDs: Set<pid_t> { Set(slots.keys) }

    /// The live level of `pid`, or nil when it has no meter (yet).
    func level(for pid: pid_t) -> Float? { slots[pid]?.level }

    /// Brings the meters in line with `wanted`: missing ones are built, others destroyed.
    func reconcile(_ wanted: [Target]) {
        let wantedByPID = Dictionary(wanted.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        failedPIDs.formIntersection(wantedByPID.keys)
        for (pid, slot) in slots {
            if let target = wantedByPID[pid], target == slot.target, !slot.hasFailed { continue }
            if slot.hasFailed { failedPIDs.insert(pid) }
            slots.removeValue(forKey: pid)
            destroy(slot)
        }
        for (pid, target) in wantedByPID where slots[pid] == nil && !failedPIDs.contains(pid) {
            let slot = Slot(target: target)
            slots[pid] = slot
            let hal = hal
            let name = BusAggregateName.makeMeter(ownerPID: ownerPID, target: pid)
            executor {
                do {
                    slot.install(try DirectMeterTap(hal: hal, pid: pid, processes: target.processObjects, aggregateName: name))
                } catch {
                    Self.logger.error("Meter tap for PID \(pid) failed: \(String(describing: error), privacy: .public)")
                    slot.install(nil)
                }
            }
        }
    }

    func stopAll() { reconcile([]) }

    /// App quit: destroys the meters on the calling thread so no aggregate outlives the process.
    func stopAllBlocking() {
        let all = slots
        slots.removeAll()
        failedPIDs.removeAll()
        for slot in all.values { slot.cancel()?.stop() }
    }

    private func destroy(_ slot: Slot) {
        executor { slot.cancel()?.stop() }
    }
}

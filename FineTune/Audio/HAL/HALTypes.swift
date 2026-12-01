// FineTune/Audio/HAL/HALTypes.swift
// Value types shared by the AudioHAL seam, CoreAudioHAL and test fakes (design §2.3, §12 S1).
import AudioToolbox
import Foundation
import os

// MARK: - IO workgroup

/// The audio workgroup of an aggregate's IO thread (`kAudioDevicePropertyIOThreadOSWorkgroup`).
/// A helper thread that renders for the IOProc (the AU offload worker) joins it so the
/// scheduler treats it like the IO thread. A new aggregate has a new workgroup.
nonisolated final class IOWorkgroup: @unchecked Sendable {
    private let joiner: @Sendable () -> (@Sendable () -> Void)?

    /// `joiner` joins the calling thread and returns the action that leaves again, or nil when
    /// the join failed.
    init(joiner: @escaping @Sendable () -> (@Sendable () -> Void)?) {
        self.joiner = joiner
    }

    convenience init(_ group: WorkGroup) {
        // The token is used by the thread that joined (join and leave run on the same thread).
        nonisolated(unsafe) let group = group
        self.init(joiner: {
            nonisolated(unsafe) let token = group.join()
            return { group.leave(token: token) }
        })
    }

    /// Joins the calling thread. Call the result on the same thread to leave.
    func joinCurrentThread() -> (@Sendable () -> Void)? { joiner() }
}

// MARK: - Errors

/// A failed HAL call. `status` is the OSStatus (0 never appears here).
nonisolated struct HALError: Error, Equatable, Sendable, CustomStringConvertible {
    let operation: String
    let status: OSStatus
    var description: String { "\(operation) failed (OSStatus \(status))" }
}

// MARK: - Handles

/// An aggregate device this process created. Writes to it are not hardware writes (design M7),
/// so they take this handle rather than a `BusMemberUID`.
nonisolated struct AggregateHandle: Hashable, Sendable {
    let id: AudioObjectID
}

/// A process tap this process created.
nonisolated struct TapHandle: Hashable, Sendable {
    let id: AudioObjectID
    let uuid: UUID
}

/// An IO proc registered on an aggregate. Equality and hashing use `token` only.
/// `proc` is the opaque CoreAudio ID (nil in fakes).
nonisolated struct IOProcHandle: Hashable, @unchecked Sendable {
    let token: UInt64
    let proc: AudioDeviceIOProcID?

    static func == (lhs: IOProcHandle, rhs: IOProcHandle) -> Bool { lhs.token == rhs.token }
    func hash(into hasher: inout Hasher) { hasher.combine(token) }
}

/// Registration returned by `AudioHAL.addPropertyListener`. Pass back to remove it.
nonisolated final class HALListenerToken: @unchecked Sendable {
    let object: AudioObjectID
    let address: AudioObjectPropertyAddress
    let queue: DispatchQueue
    let block: AudioObjectPropertyListenerBlock

    init(object: AudioObjectID, address: AudioObjectPropertyAddress, queue: DispatchQueue, block: @escaping AudioObjectPropertyListenerBlock) {
        self.object = object
        self.address = address
        self.queue = queue
        self.block = block
    }
}

// MARK: - Tap description

/// A device-stream tap. There is deliberately no way to express a mixdown or an unscoped
/// tap (invariant I5): every tap names the `CaptureSourceUID` of the device whose output
/// stream it reads. Mute behaviour is fixed to `mutedWhenTapped` and taps are always private.
nonisolated struct TapSpec: Sendable, Equatable {
    enum Scope: Sendable, Equatable {
        /// Only these process objects (app tap).
        case processes([AudioObjectID])
        /// Everything except these process objects (rest tap).
        case excluding([AudioObjectID])
    }

    var scope: Scope
    var source: CaptureSourceUID
    var streamIndex: UInt
    var uuid: UUID = UUID()
    /// Experimental bundle-ID tap (design E3). Empty = process-object tap.
    var bundleIDs: [String] = []
    var processRestoreEnabled: Bool = false
}

// MARK: - Aggregate description

/// One sub-device of a bus aggregate. The first entry of `AggregateSpec.subDevices` is the
/// clock device and never uses drift compensation.
nonisolated struct AggregateSubDevice: Sendable, Equatable {
    let member: BusMemberUID
    var driftCompensation: Bool
}

nonisolated struct AggregateTapEntry: Sendable, Equatable {
    let uuid: UUID
    var driftCompensation: Bool
}

/// Everything needed to create a private bus aggregate. `makeDescription()` is pure.
nonisolated struct AggregateSpec: Sendable, Equatable {
    var name: String
    var uid: String = UUID().uuidString
    var subDevices: [AggregateSubDevice]
    var taps: [AggregateTapEntry]
    var isStacked: Bool = false
    /// Design §2.1: bus aggregates run with no tap autostart (autostart blocks
    /// `AudioDeviceStart` until a tap receives audio).
    var tapAutoStart: Bool = false

    /// The CoreAudio description dictionary, or nil when there is no sub-device.
    func makeDescription() -> [String: Any]? {
        guard let clock = subDevices.first else { return nil }
        let subs: [[String: Any]] = subDevices.enumerated().map { index, sub in
            // The clock device never uses drift compensation, whatever the caller said.
            let drift = index == 0 ? false : sub.driftCompensation
            var entry: [String: Any] = [
                kAudioSubDeviceUIDKey: sub.member.rawValue,
                kAudioSubDeviceDriftCompensationKey: drift
            ]
            if drift { entry[kAudioSubDeviceDriftCompensationQualityKey] = kAudioAggregateDriftCompensationMaxQuality }
            return entry
        }
        return [
            kAudioAggregateDeviceNameKey: name,
            kAudioAggregateDeviceUIDKey: uid,
            kAudioAggregateDeviceMainSubDeviceKey: clock.member.rawValue,
            kAudioAggregateDeviceClockDeviceKey: clock.member.rawValue,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: isStacked,
            kAudioAggregateDeviceTapAutoStartKey: tapAutoStart,
            kAudioAggregateDeviceSubDeviceListKey: subs,
            kAudioAggregateDeviceTapListKey: Self.tapListEntries(taps)
        ]
    }

    /// Sub-tap dictionaries in the shape `kAudioAggregateDevicePropertyTapList` and the
    /// description's tap list both use.
    static func tapListEntries(_ taps: [AggregateTapEntry]) -> [[String: Any]] {
        taps.map { [kAudioSubTapDriftCompensationKey: $0.driftCompensation, kAudioSubTapUIDKey: $0.uuid.uuidString] }
    }
}

// MARK: - IO proc stream usage

nonisolated enum BusStreamUsage {
    /// Per-input-stream "is used" flags for `kAudioDevicePropertyIOProcStreamUsage` on a bus
    /// aggregate: only the trailing `tapStreamCount` input streams (the taps, appended after
    /// the sub-devices' own inputs) are on, so hardware inputs are never powered (no
    /// microphone prompt, no interface preamps).
    ///
    /// Returns nil when there is nothing to change or the request is unsafe: a
    /// `tapStreamCount` of 0 or more than `inputCount` would mark the tap streams unused
    /// (the HAL delivers NULL buffers for unused streams).
    static func inputFlags(inputCount: Int, tapStreamCount: Int) -> [UInt32]? {
        guard inputCount > 0, tapStreamCount > 0, tapStreamCount <= inputCount else { return nil }
        guard inputCount > tapStreamCount else { return nil }
        return (0..<inputCount).map { $0 >= inputCount - tapStreamCount ? 1 : 0 }
    }

    /// Byte size of the variable-length `AudioHardwareIOProcStreamUsage` for `streams` streams.
    static func structByteCount(streams: Int) -> Int {
        MemoryLayout<UnsafeMutableRawPointer>.size + MemoryLayout<UInt32>.size + max(0, streams) * MemoryLayout<UInt32>.size
    }
}

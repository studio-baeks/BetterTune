// FineTune/Audio/HAL/HALWriteLog.swift
// Records every HAL property write with its target (design §2.3).
import AudioToolbox
import Foundation
import os

/// Which property a write changed.
nonisolated enum HALWriteOperation: String, Sendable, Equatable {
    case nominalSampleRate
    case hardwareBufferFrameSize
    case aggregateBufferFrameSize
    case ioProcStreamUsage
    case tapList
}

/// What a write was aimed at. `.device` targets are hardware sub-devices and must always be
/// bus members; `.aggregate` targets are objects this process created.
nonisolated enum HALWriteTarget: Sendable, Equatable {
    case device(BusMemberUID)
    case aggregate(AudioObjectID)
}

nonisolated struct HALWriteRecord: Sendable, Equatable {
    let sequence: Int
    let operation: HALWriteOperation
    let target: HALWriteTarget
    let status: OSStatus
}

/// Thread-safe, bounded log of property writes. `CoreAudioHAL` and every fake feed it, so a
/// test or a debug assertion can check `writtenDeviceUIDs ⊆ busMembers`.
nonisolated final class HALWriteLog: @unchecked Sendable {
    private struct State {
        var records: [HALWriteRecord] = []
        var nextSequence = 0
        var dropped = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    let capacity: Int
    /// Called after each record is stored, outside the lock. Set once before use.
    var onWrite: (@Sendable (HALWriteRecord) -> Void)?

    init(capacity: Int = 512) {
        self.capacity = max(1, capacity)
    }

    func record(_ operation: HALWriteOperation, target: HALWriteTarget, status: OSStatus) {
        let rec: HALWriteRecord = state.withLock { s in
            let r = HALWriteRecord(sequence: s.nextSequence, operation: operation, target: target, status: status)
            s.nextSequence += 1
            if s.records.count >= capacity {
                s.records.removeFirst()
                s.dropped += 1
            }
            s.records.append(r)
            return r
        }
        onWrite?(rec)
    }

    var records: [HALWriteRecord] { state.withLock { $0.records } }
    /// Records evicted because the log was full.
    var droppedCount: Int { state.withLock { $0.dropped } }

    func reset() {
        state.withLock { $0 = State() }
    }

    /// UIDs of every hardware device that was written, successful or not.
    var writtenDeviceUIDs: Set<String> {
        Set(records.compactMap { rec -> String? in
            if case .device(let uid) = rec.target { return uid.rawValue }
            return nil
        })
    }

    /// Device UIDs that were written although they are not in `members`. Empty = containment held.
    func writes(outside members: Set<String>) -> Set<String> {
        writtenDeviceUIDs.subtracting(members)
    }
}

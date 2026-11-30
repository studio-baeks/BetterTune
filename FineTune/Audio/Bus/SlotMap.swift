// FineTune/Audio/Bus/SlotMap.swift
// BetterTune: app identity -> tap list position -> input buffer (design section 3.4).
import Foundation

nonisolated struct SlotMap: Hashable, Sendable {
    nonisolated struct Entry: Hashable, Sendable {
        let identity: BusAppIdentity
        /// Position in the aggregate's tap list.
        let tapIndex: Int
    }

    let entries: [Entry]
    /// Position of the rest tap, or nil when the bus has none.
    let restTapIndex: Int?
    let tapCount: Int

    static let empty = SlotMap(entries: [], restTapIndex: nil, tapCount: 0)

    func tapIndex(of identity: BusAppIdentity) -> Int? {
        entries.first { $0.identity == identity }?.tapIndex
    }

    /// Tap list position `k` of `N` maps to `inputs[count - N + k]`: tap buffers trail the
    /// hardware input buffers. Nil when the buffer list is too short or `k` is out of range.
    static func inputBufferIndex(tapIndex k: Int, tapCount n: Int, inputBufferCount count: Int) -> Int? {
        guard n > 0, k >= 0, k < n, count >= n else { return nil }
        return count - n + k
    }

    func inputBufferIndex(forTapIndex k: Int, inputBufferCount count: Int) -> Int? {
        Self.inputBufferIndex(tapIndex: k, tapCount: tapCount, inputBufferCount: count)
    }
}

// FineTune/Audio/Lanes/LaneLayout.swift
// BetterTune: maps a non-stacked aggregate's output buffers to per-device lanes.
import Foundation

/// Where each device's stereo pair lives in a non-stacked aggregate's output buffer list.
///
/// A non-stacked aggregate hands the IO proc one output buffer per sub-device output
/// stream, concatenated in sub-device order. Preferred stereo channels are device-global
/// (0-based across all of the device's output streams), so each pair is resolved to a
/// buffer index plus a channel inside that buffer.
nonisolated struct LaneLayout: Equatable, Sendable {
    nonisolated struct Lane: Equatable, Sendable {
        var deviceUID: String
        /// Index into the aggregate's output buffer list.
        var bufferIndex: Int
        /// Interleaved channel count of that buffer.
        var bufferChannels: Int
        var leftChannel: Int
        var rightChannel: Int
    }

    var lanes: [Lane]
    /// Total number of output buffers the aggregate should present.
    var outputBufferCount: Int

    /// - Parameters:
    ///   - deviceUIDs: Sub-devices in aggregate order (clock first).
    ///   - streamChannelCounts: Output stream channel counts for a device, in stream order.
    ///   - preferredStereo: Device-global 0-based (left, right) channels.
    static func make(
        deviceUIDs: [String],
        streamChannelCounts: (String) -> [Int],
        preferredStereo: (String) -> (left: Int, right: Int)
    ) -> LaneLayout {
        var lanes: [Lane] = []
        var bufferBase = 0
        for uid in deviceUIDs {
            let streams = streamChannelCounts(uid).filter { $0 > 0 }
            defer { bufferBase += streams.count }
            guard !streams.isEmpty else { continue }

            let pair = preferredStereo(uid)
            if let resolved = resolve(pair: pair, streams: streams) {
                lanes.append(Lane(
                    deviceUID: uid,
                    bufferIndex: bufferBase + resolved.stream,
                    bufferChannels: streams[resolved.stream],
                    leftChannel: resolved.left,
                    rightChannel: resolved.right
                ))
            } else {
                // Fallback: first stream, channels 0/1 (or 0/0 on a mono stream).
                lanes.append(Lane(
                    deviceUID: uid,
                    bufferIndex: bufferBase,
                    bufferChannels: streams[0],
                    leftChannel: 0,
                    rightChannel: streams[0] > 1 ? 1 : 0
                ))
            }
        }
        return LaneLayout(lanes: lanes, outputBufferCount: bufferBase)
    }

    /// Resolves device-global channels to (stream index, local left, local right) when
    /// both channels are inside the same stream.
    static func resolve(pair: (left: Int, right: Int), streams: [Int]) -> (stream: Int, left: Int, right: Int)? {
        guard pair.left >= 0, pair.right >= 0 else { return nil }
        var start = 0
        for (index, count) in streams.enumerated() {
            let range = start..<(start + count)
            if range.contains(pair.left) {
                guard range.contains(pair.right) else { return nil }
                return (index, pair.left - start, pair.right - start)
            }
            start += count
        }
        return nil
    }

    /// True when the IO proc's buffer list matches this layout.
    func matches(bufferChannelCounts: [Int]) -> Bool {
        guard bufferChannelCounts.count == outputBufferCount else { return false }
        return lanes.allSatisfy { bufferChannelCounts[$0.bufferIndex] == $0.bufferChannels }
    }
}

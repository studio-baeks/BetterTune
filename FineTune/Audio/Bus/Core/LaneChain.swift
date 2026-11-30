// FineTune/Audio/Bus/Core/LaneChain.swift
// BetterTune: per-device lane of the bus core (design 4.4), built on `LaneProcessor`.
import Foundation

/// `copy of mix -> trim x volume x mute/solo -> channel mode -> polarity -> balance ->
/// device EQ -> AutoEQ -> loudness compensation -> device AU chain -> limiter -> delay
/// (user delay + PDC) -> aggregate output buffer`.
///
/// The DSP lives in `LaneProcessor`; this type adds the placement (`LaneRoute`), the main-actor
/// parameter entry point and the PDC bookkeeping.
nonisolated final class LaneChain: @unchecked Sendable {
    let deviceUID: String
    let route: LaneRoute
    /// Interleaved channel count the layout expects in the lane's output buffer.
    let bufferChannels: Int
    let processor: LaneProcessor

    init(lane: LaneLayout.Lane, sampleRate: Double, state: LaneDSPState, maxDelayMs: Double, maxFrames: Int) {
        deviceUID = lane.deviceUID
        route = LaneRoute(bufferIndex: lane.bufferIndex, leftChannel: lane.leftChannel, rightChannel: lane.rightChannel)
        bufferChannels = lane.bufferChannels
        processor = LaneProcessor(
            deviceUID: lane.deviceUID, sampleRate: sampleRate, settings: state.settings,
            maxDelayMs: maxDelayMs, maxFrames: maxFrames, balance: state.balance)
    }

    // MARK: Main thread

    func apply(_ state: LaneDSPState) {
        processor.apply(state.settings)
        processor.setBalance(state.balance)
    }

    func setAUChain(_ chain: AUChain?) { processor.setAUChain(chain) }

    /// Latency of the device AU chain in frames (bypassed units included).
    var auLatencyFrames: Int { processor.auChain?.latencyFrames ?? 0 }

    /// User delay in frames, without PDC (what the user dialled in).
    var userDelayFrames: Int { processor.userDelayFrames }

    func setPDCFrames(_ frames: Int) { processor.setPDCFrames(frames) }
}

/// Result of a PDC pass (design 6.4), in frames.
nonisolated struct BusLatencyReport: Equatable, Sendable {
    var masterFrames: Int
    /// Index-aligned with the core's lanes.
    var laneChainFrames: [Int]
    /// Extra delay added to each lane.
    var laneCompensationFrames: [Int]
    /// Master chain + slowest lane chain + the slowest lane's user delay (excludes the tap hop).
    var totalFrames: Int
}

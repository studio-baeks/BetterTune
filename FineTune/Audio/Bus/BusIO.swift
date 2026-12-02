// FineTune/Audio/Bus/BusIO.swift
// BetterTune: the IO proc side of one bus generation (design 4.1, 7.3).
import AudioToolbox
import Accelerate
import Foundation
import Synchronization

/// Binds a `BusCore` to an IO proc block and publishes the few facts the controller needs
/// from the audio thread: how many blocks were rendered and how long the output has been
/// silent (below -60 dBFS). Everything the callback touches is an atomic or preallocated.
nonisolated final class BusGenerationIO: @unchecked Sendable {
    /// -60 dBFS (design 7.3 silent-window switch).
    static let silenceThreshold: Float = 0.001

    let core: BusCore
    let sampleRate: Double

    private let blocks = Atomic<Int>(0)
    private let silentFrames = Atomic<Int>(0)
    private let lastFrames = Atomic<Int>(0)
    private let suspendedFlag = Atomic<Bool>(false)
    private let suspendedBeats = Atomic<Int>(0)
    private let resumeGrace = Atomic<Int>(0)

    init(core: BusCore, sampleRate: Double) {
        self.core = core
        self.sampleRate = sampleRate
    }

    /// Blocks rendered so far.
    var blocksRendered: Int { blocks.load(ordering: .relaxed) }
    /// Frames in the most recent block (the IO cycle length).
    var cycleFrames: Int { lastFrames.load(ordering: .relaxed) }
    /// Consecutive output frames below the silence threshold, up to now.
    var silentRunFrames: Int { silentFrames.load(ordering: .relaxed) }
    var silentRunSeconds: Double { Double(silentRunFrames) / max(sampleRate, 1) }

    /// Idle suspension (CaptureIdleSuspender) stopped or restarted this generation's IO.
    /// After a resume the first callback may take a while (a sleeping Bluetooth or USB device),
    /// so the sentinel keeps getting synthetic beats until it arrives or `Self.resumeGraceLooks` pass.
    static let resumeGraceLooks = 20

    func setSuspended(_ on: Bool) {
        if on { core.requestResumeFade() }
        let was = suspendedFlag.exchange(on, ordering: .relaxed)
        if was && !on { resumeGrace.store(Self.resumeGraceLooks, ordering: .relaxed) }
        if on { resumeGrace.store(0, ordering: .relaxed) }
    }
    var isSuspended: Bool { suspendedFlag.load(ordering: .relaxed) }

    /// What the sentinel watches: the block count, plus one extra beat per look while IO is
    /// suspended, so a generation that is stopped on purpose never reads as frozen. Sentinel
    /// thread only.
    func heartbeat() -> Int {
        if suspendedFlag.load(ordering: .relaxed) {
            suspendedBeats.wrappingAdd(1, ordering: .relaxed)
        } else if resumeGrace.load(ordering: .relaxed) > 0 {
            suspendedBeats.wrappingAdd(1, ordering: .relaxed)
            resumeGrace.wrappingSubtract(1, ordering: .relaxed)
        }
        return blocks.load(ordering: .relaxed) &+ suspendedBeats.load(ordering: .relaxed)
    }

    /// Audio thread. Frame count comes from the first output buffer.
    func process(input: UnsafePointer<AudioBufferList>?, output: UnsafeMutablePointer<AudioBufferList>?) {
        var frames = 0
        var peak: Float = 0
        if let output {
            let list = UnsafeMutableAudioBufferListPointer(output)
            if list.count > 0 {
                let first = list[0]
                let channels = max(1, Int(first.mNumberChannels))
                frames = Int(first.mDataByteSize) / (channels * MemoryLayout<Float>.size)
            }
        }
        core.render(input: input, output: output, frames: frames)
        if let output {
            let list = UnsafeMutableAudioBufferListPointer(output)
            var b = 0
            while b < list.count {
                if let data = list[b].mData {
                    var p: Float = 0
                    vDSP_maxmgv(data.assumingMemoryBound(to: Float.self), 1, &p, vDSP_Length(Int(list[b].mDataByteSize) / MemoryLayout<Float>.size))
                    if p > peak || p.isNaN { peak = p.isNaN ? .infinity : p }
                }
                b += 1
            }
        }
        lastFrames.store(frames, ordering: .relaxed)
        if peak < Self.silenceThreshold {
            silentFrames.wrappingAdd(frames, ordering: .relaxed)
        } else {
            silentFrames.store(0, ordering: .relaxed)
        }
        blocks.wrappingAdd(1, ordering: .relaxed)
        resumeGrace.store(0, ordering: .relaxed)
    }

    /// The IO proc block. It does not retain the generation: the controller keeps the
    /// generation alive until the IO proc is destroyed (`BusGenerationResources.teardown`).
    func makeBlock() -> AudioDeviceIOBlock {
        let raw = Unmanaged.passUnretained(self)
        return { _, inInput, _, outOutput, _ in
            raw._withUnsafeGuaranteedRef { $0.process(input: inInput, output: outOutput) }
        }
    }
}

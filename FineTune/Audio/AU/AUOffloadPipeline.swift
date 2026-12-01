// FineTune/Audio/AU/AUOffloadPipeline.swift
// BetterTune: renders one Audio Unit on a worker thread so the IO proc never waits for it
// (design 9.6, S11). One-block SPSC pipeline with sequence numbers.
//
//   IO proc, block n:  submit(n)  -> copy input into job slot n % 4, publish `inSeq`, signal
//                      fetch(n-1) -> result of the previous block if it is there, else a miss
//   worker:            wait (timed) -> render every published job in order -> publish `outSeq`
//
// The IO proc never blocks: `submit` and `fetch` are copies, atomics and one mach semaphore
// signal. A late result is simply not there (the caller substitutes its latency-matched dry
// block) and is discarded for good once its slot is reused; results are matched by sequence
// number, never by position. A job whose slot the worker still holds is not overwritten:
// that block is dropped instead.
import Accelerate
import AudioToolbox
import Darwin
import Foundation
import Synchronization
import os

nonisolated final class AUOffloadPipeline: @unchecked Sendable {
    static let slotCount = 4
    private static let slotMask: UInt64 = 3
    /// The worker wakes at least this often to look for a stop request.
    private static let idleWakeNanoseconds: Int32 = 50_000_000

    enum Fetch { case result, miss }

    /// Result status of a finished job.
    private enum Status: UInt32 { case ok = 1, renderError = 2, invalidOutput = 3 }

    let maxFrames: Int
    private let context: OpaquePointer
    /// 4 slots x (inL, inR, outL, outR) x maxFrames.
    private let planes: UnsafeMutablePointer<Float>
    private let jobFrames: UnsafeMutablePointer<Int>
    private let inSeq: UnsafeMutablePointer<Atomic<UInt64>>
    private let outSeq: UnsafeMutablePointer<Atomic<UInt64>>
    private let outStatus: UnsafeMutablePointer<Atomic<UInt32>>
    /// Highest published input sequence (the worker's cue).
    private let submitted = Atomic<UInt64>(0)
    /// Sequence the worker is rendering right now, 0 when idle.
    private let busySeq = Atomic<UInt64>(0)
    private let lastStatus = Atomic<UInt32>(0)
    private let lastTicksStore = Atomic<UInt64>(0)
    private let stopRequested = Atomic<Bool>(false)
    private let exited = Atomic<Bool>(false)
    private let rendered = Atomic<UInt64>(0)

    private var wakeSemaphore = semaphore_t()
    private var exitSemaphore = semaphore_t()

    // Worker-only state.
    private let abl: UnsafeMutablePointer<AudioBufferList>
    private let timestamp: UnsafeMutablePointer<AudioTimeStamp>
    private var lastDone: UInt64 = 0
    private var sampleTime: Double = 0
    private var thread: Thread?

    /// - Parameters:
    ///   - context: the plugin's render context. After `init` only the worker touches it.
    ///   - startsThread: false lets a test drive the worker with `runPending()`.
    ///   - workgroup: the bus IO workgroup the worker joins (design 9.6), if known.
    init(context: OpaquePointer, maxFrames: Int, startsThread: Bool = true, workgroup: WorkGroup? = nil) {
        self.context = context
        self.maxFrames = maxFrames
        let slots = Self.slotCount
        planes = .allocate(capacity: slots * 4 * maxFrames)
        planes.initialize(repeating: 0, count: slots * 4 * maxFrames)
        jobFrames = .allocate(capacity: slots)
        jobFrames.initialize(repeating: 0, count: slots)
        inSeq = .allocate(capacity: slots)
        outSeq = .allocate(capacity: slots)
        outStatus = .allocate(capacity: slots)
        for i in 0..<slots {
            (inSeq + i).initialize(to: Atomic(0))
            (outSeq + i).initialize(to: Atomic(0))
            (outStatus + i).initialize(to: Atomic(0))
        }
        let bytes = MemoryLayout<AudioBufferList>.size + MemoryLayout<AudioBuffer>.stride
        let raw = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 16)
        raw.initializeMemory(as: UInt8.self, repeating: 0, count: bytes)
        abl = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        abl.pointee.mNumberBuffers = 2
        timestamp = .allocate(capacity: 1)
        timestamp.initialize(to: AudioTimeStamp())
        timestamp.pointee.mRateScalar = 1
        timestamp.pointee.mFlags = [.sampleTimeValid, .hostTimeValid]
        semaphore_create(mach_task_self_, &wakeSemaphore, SYNC_POLICY_FIFO, 0)
        semaphore_create(mach_task_self_, &exitSemaphore, SYNC_POLICY_FIFO, 0)
        if startsThread {
            let worker = Thread { [self] in self.runLoop(workgroup: workgroup) }
            worker.name = "BetterTune AU offload"
            worker.qualityOfService = .userInteractive
            thread = worker
            worker.start()
        } else {
            exited.store(true, ordering: .relaxed)
        }
    }

    deinit {
        // `stop` must have returned true before the owner drops the pipeline.
        planes.deallocate()
        jobFrames.deallocate()
        inSeq.deallocate()
        outSeq.deallocate()
        outStatus.deallocate()
        UnsafeMutableRawPointer(abl).deallocate()
        timestamp.deallocate()
        semaphore_destroy(mach_task_self_, wakeSemaphore)
        semaphore_destroy(mach_task_self_, exitSemaphore)
    }

    // MARK: Control thread

    /// Stops the worker. Returns false when it is stuck inside the plugin and did not leave
    /// within `timeout`; the owner then leaks the render context and this pipeline instead of
    /// freeing memory the worker may still touch.
    @discardableResult
    func stop(timeout: TimeInterval = 0.3) -> Bool {
        stopRequested.store(true, ordering: .sequentiallyConsistent)
        semaphore_signal(wakeSemaphore)
        if exited.load(ordering: .sequentiallyConsistent) { return true }
        let wait = mach_timespec_t(tv_sec: UInt32(timeout), tv_nsec: Int32((timeout - floor(timeout)) * 1e9))
        semaphore_timedwait(exitSemaphore, wait)
        return exited.load(ordering: .sequentiallyConsistent)
    }

    var renderedJobs: UInt64 { rendered.load(ordering: .relaxed) }
    var lastRenderTicks: UInt64 { lastTicksStore.load(ordering: .relaxed) }
    /// True while the worker is inside a plugin call.
    var isBusy: Bool { busySeq.load(ordering: .relaxed) != 0 }

    // MARK: Audio thread

    /// Copies one block into slot `seq % 4` and wakes the worker. Returns false when the
    /// slot is still in the worker's hands (the block is dropped, the IO proc never waits).
    @inline(__always)
    func submit(left: UnsafePointer<Float>, right: UnsafePointer<Float>, frames: Int, seq: UInt64) -> Bool {
        guard frames > 0, frames <= maxFrames else { return false }
        let busy = busySeq.load(ordering: .acquiring)
        if busy != 0, busy & Self.slotMask == seq & Self.slotMask { return false }
        let slot = Int(seq & Self.slotMask)
        let base = planes + slot * 4 * maxFrames
        base.update(from: left, count: frames)
        (base + maxFrames).update(from: right, count: frames)
        jobFrames[slot] = frames
        inSeq[slot].store(seq, ordering: .releasing)
        submitted.store(seq, ordering: .releasing)
        semaphore_signal(wakeSemaphore)
        return true
    }

    /// Copies the finished result of block `seq` into `left`/`right`. A miss when the worker
    /// has not finished it (late, hung, dropped), when the plugin failed on it, or when its
    /// size differs from `frames`.
    @inline(__always)
    func fetch(seq: UInt64, frames: Int, left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>) -> Fetch {
        let slot = Int(seq & Self.slotMask)
        guard outSeq[slot].load(ordering: .acquiring) == seq,
              outStatus[slot].load(ordering: .acquiring) == Status.ok.rawValue,
              jobFrames[slot] == frames else { return .miss }
        let base = planes + slot * 4 * maxFrames + 2 * maxFrames
        left.update(from: base, count: frames)
        right.update(from: base + maxFrames, count: frames)
        // The slot can only be rewritten by a submit that comes after this fetch.
        return .result
    }

    // MARK: Worker

    private func runLoop(workgroup: WorkGroup?) {
        let token = workgroup?.join()
        while !stopRequested.load(ordering: .sequentiallyConsistent) {
            runPending()
            let wait = mach_timespec_t(tv_sec: 0, tv_nsec: Self.idleWakeNanoseconds)
            semaphore_timedwait(wakeSemaphore, wait)
        }
        if let workgroup, let token { workgroup.leave(token: token) }
        exited.store(true, ordering: .sequentiallyConsistent)
        semaphore_signal(exitSemaphore)
    }

    /// Renders every job that was published since the last call, in order. Jobs more than
    /// three behind are skipped: nobody waits for them any more.
    func runPending() {
        let newest = submitted.load(ordering: .acquiring)
        guard newest > lastDone else { return }
        var seq = lastDone + 1
        if newest >= UInt64(Self.slotCount), seq + UInt64(Self.slotCount) <= newest {
            // The skipped frames still advance the plugin's clock.
            seq = newest - UInt64(Self.slotCount) + 2
        }
        while seq <= newest {
            let slot = Int(seq & Self.slotMask)
            if inSeq[slot].load(ordering: .acquiring) == seq { render(seq: seq, slot: slot) }
            lastDone = seq
            seq += 1
        }
    }

    private func render(seq: UInt64, slot: Int) {
        let frames = jobFrames[slot]
        let base = planes + slot * 4 * maxFrames
        let inL = base, inR = base + maxFrames
        let outL = base + 2 * maxFrames, outR = base + 3 * maxFrames
        busySeq.store(seq, ordering: .sequentiallyConsistent)
        bt_au_set_input(context, inL, inR)
        let list = UnsafeMutableAudioBufferListPointer(abl)
        let bytes = UInt32(frames * MemoryLayout<Float>.size)
        list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: bytes, mData: outL)
        list[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: bytes, mData: outR)
        timestamp.pointee.mSampleTime = sampleTime
        timestamp.pointee.mHostTime = mach_absolute_time()
        let status = bt_au_render(context, UInt32(frames), timestamp, abl)
        sampleTime += Double(frames)
        var result = status == noErr ? Status.ok : Status.renderError
        if result == .ok {
            if let left = list[0].mData?.assumingMemoryBound(to: Float.self), left != outL { outL.update(from: left, count: frames) }
            if let right = list[1].mData?.assumingMemoryBound(to: Float.self), right != outR { outR.update(from: right, count: frames) }
            if !Self.isSane(outL, frames) || !Self.isSane(outR, frames) { result = .invalidOutput }
        }
        lastStatus.store(result.rawValue, ordering: .relaxed)
        lastTicksStore.store(bt_au_last_render_ticks(context), ordering: .relaxed)
        outStatus[slot].store(result.rawValue, ordering: .releasing)
        outSeq[slot].store(seq, ordering: .releasing)
        rendered.wrappingAdd(1, ordering: .relaxed)
        busySeq.store(0, ordering: .sequentiallyConsistent)
    }

    private static func isSane(_ plane: UnsafePointer<Float>, _ frames: Int) -> Bool {
        var sum: Float = 0
        vDSP_sve(plane, 1, &sum, vDSP_Length(frames))
        guard sum.isFinite else { return false }
        var peak: Float = 0
        vDSP_maxmgv(plane, 1, &peak, vDSP_Length(frames))
        return peak <= AUChainSlot.peakLimit
    }
}

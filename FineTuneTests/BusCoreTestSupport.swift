// FineTuneTests/BusCoreTestSupport.swift
// BetterTune: helpers for the offline bus-core render tests (synthetic aggregate buffers).
import AudioToolbox
import Foundation
@testable import FineTune

/// An `AudioBufferList` with owned, zero-initialised interleaved Float32 buffers.
nonisolated final class BusTestABL: @unchecked Sendable {
    let list: UnsafeMutablePointer<AudioBufferList>
    let channels: [Int]
    let frames: Int

    init(channels: [Int], frames: Int, fill: Float = 0) {
        self.channels = channels
        self.frames = frames
        let wrapper = AudioBufferList.allocate(maximumBuffers: max(1, channels.count))
        list = wrapper.unsafeMutablePointer
        list.pointee.mNumberBuffers = UInt32(channels.count)
        for (i, ch) in channels.enumerated() {
            let data = UnsafeMutablePointer<Float>.allocate(capacity: max(1, frames * ch))
            data.initialize(repeating: fill, count: max(1, frames * ch))
            wrapper[i] = AudioBuffer(mNumberChannels: UInt32(ch), mDataByteSize: UInt32(frames * ch * 4), mData: data)
        }
    }

    deinit {
        let wrapper = UnsafeMutableAudioBufferListPointer(list)
        for buffer in wrapper { buffer.mData?.assumingMemoryBound(to: Float.self).deallocate() }
        free(list)
    }

    func data(_ buffer: Int) -> UnsafeMutablePointer<Float> {
        UnsafeMutableAudioBufferListPointer(list)[buffer].mData!.assumingMemoryBound(to: Float.self)
    }

    /// Writes `samples` into one channel of one buffer starting at frame `start`.
    func write(_ samples: [Float], buffer: Int, channel: Int, at start: Int = 0) {
        let ch = channels[buffer]
        let p = data(buffer)
        var i = 0
        while i < samples.count && start + i < frames { p[(start + i) * ch + channel] = samples[i]; i += 1 }
    }

    func read(buffer: Int, channel: Int, frames count: Int? = nil) -> [Float] {
        let ch = channels[buffer]
        let p = data(buffer)
        return (0..<(count ?? frames)).map { p[$0 * ch + channel] }
    }

    func setNull(buffer: Int) {
        UnsafeMutableAudioBufferListPointer(list)[buffer].mData = nil
    }

    func setByteSize(buffer: Int, _ size: Int) {
        UnsafeMutableAudioBufferListPointer(list)[buffer].mDataByteSize = UInt32(size)
    }
}

enum BusTest {
    static let rate = 48_000.0

    static func sine(_ count: Int, frequency: Double, amplitude: Float = 0.2, from start: Int = 0) -> [Float] {
        (0..<count).map { amplitude * Float(sin(2 * Double.pi * frequency * Double($0 + start) / rate)) }
    }

    static func impulse(_ count: Int, at index: Int, amplitude: Float = 0.5) -> [Float] {
        var x = [Float](repeating: 0, count: count)
        if index < count { x[index] = amplitude }
        return x
    }

    static func maxAbsDifference(_ a: [Float], _ b: [Float]) -> Float {
        precondition(a.count == b.count)
        var worst: Float = 0
        var i = 0
        while i < a.count { worst = max(worst, abs(a[i] - b[i])); i += 1 }
        return worst
    }

    static func rms(_ x: ArraySlice<Float>) -> Double {
        guard !x.isEmpty else { return 0 }
        return (x.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(x.count)).squareRoot()
    }

    static func slotMap(apps: [String], rest: Bool, hardwareFirst: Bool = true) -> SlotMap {
        let entries = apps.enumerated().map { SlotMap.Entry(identity: BusAppIdentity($0.element), tapIndex: $0.offset) }
        return SlotMap(entries: entries, restTapIndex: rest ? apps.count : nil, tapCount: apps.count + (rest ? 1 : 0))
    }

    static func layout(_ uids: [String]) -> LaneLayout {
        LaneLayout.make(deviceUIDs: uids, streamChannelCounts: { _ in [2] }, preferredStereo: { _ in (0, 1) })
    }

    /// Input list: `hardware` leading buffers (garbage the bus must ignore) then one buffer per tap.
    static func inputList(tapChannels: [Int], frames: Int, hardware: [Int] = [2, 2]) -> BusTestABL {
        let abl = BusTestABL(channels: hardware + tapChannels, frames: frames)
        for b in 0..<hardware.count {
            let p = abl.data(b)
            var i = 0
            while i < frames * hardware[b] { p[i] = 0.9; i += 1 }
        }
        return abl
    }

    /// Writes a stereo tap (`left`, `right`) into the tap buffer `tap` of an input list built with
    /// `hardware` leading buffers.
    static func setTap(_ abl: BusTestABL, tap: Int, hardware: Int = 2, left: [Float], right: [Float]? = nil, at start: Int = 0) {
        let buffer = hardware + tap
        abl.write(left, buffer: buffer, channel: 0, at: start)
        if abl.channels[buffer] > 1 { abl.write(right ?? left, buffer: buffer, channel: 1, at: start) }
    }

    @MainActor
    static func makeCore(
        store: BusParamStore, apps: [String], rest: Bool = false, lanes: [String] = ["dev"],
        maxFrames: Int = 4096, maxDelayMs: Double = 250
    ) -> BusCore {
        BusCore(
            config: BusCore.Config(
                sampleRate: rate, maxFrames: maxFrames, slotMap: slotMap(apps: apps, rest: rest),
                layout: layout(lanes), maxDelayMs: maxDelayMs),
            store: store)
    }

    /// Renders `total` frames in `block`-sized callbacks. `input` supplies tap data per block via
    /// `fill(blockStart, abl)`. Returns the left channel of output buffer 0 (and right).
    static func run(
        _ core: BusCore, tapChannels: [Int], total: Int, block: Int, outputBuffers: [Int] = [2],
        hardware: [Int] = [2, 2],
        before: ((Int) -> Void)? = nil,
        fill: (Int, BusTestABL) -> Void
    ) -> (left: [[Float]], right: [[Float]]) {
        var left = Array(repeating: [Float](), count: outputBuffers.count)
        var right = left
        var start = 0
        while start < total {
            let n = min(block, total - start)
            before?(start)
            let input = inputList(tapChannels: tapChannels, frames: n, hardware: hardware)
            fill(start, input)
            let output = BusTestABL(channels: outputBuffers, frames: n, fill: 7)
            core.render(input: UnsafePointer(input.list), output: output.list, frames: n)
            for b in 0..<outputBuffers.count {
                left[b] += output.read(buffer: b, channel: 0)
                right[b] += outputBuffers[b] > 1 ? output.read(buffer: b, channel: 1) : output.read(buffer: b, channel: 0)
            }
            start += n
        }
        return (left, right)
    }
}

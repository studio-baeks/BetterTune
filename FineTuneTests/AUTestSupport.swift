// FineTuneTests/AUTestSupport.swift
// BetterTune: helpers for the offline Audio Unit hosting tests (no audio device involved).
import AudioToolbox
import AVFoundation
import Foundation
import Synchronization
@testable import FineTune

nonisolated enum AUTest {
    static let rate = 48_000.0
    static let maxFrames = 4096

    static let delayID = AUComponentID(type: "aufx", subType: "dely", manufacturer: "appl")
    static let limiterID = AUComponentID(type: "aufx", subType: "lmtr", manufacturer: "appl")
    static let lowpassID = AUComponentID(type: "aufx", subType: "lpas", manufacturer: "appl")
    static let dynamicsID = AUComponentID(type: "aufx", subType: "dcmp", manufacturer: "appl")
    static let graphicEQID = AUComponentID(type: "aufx", subType: "greq", manufacturer: "appl")

    /// Instantiates an Apple unit in process and allocates it at `rate`.
    static func host(_ id: AUComponentID, rate: Double = AUTest.rate, maxFrames: Int = AUTest.maxFrames,
                     quarantine: AUQuarantine? = nil) async throws -> AUHost {
        let host = try await AUHost.instantiate(component: id, mode: .inProcess, quarantine: quarantine)
        try host.allocate(sampleRate: rate, maxFrames: maxFrames)
        return host
    }

    static func setParameter(_ host: AUHost, address: AUParameterAddress, _ value: Float) {
        host.audioUnit.parameterTree?.parameter(withAddress: address)?.value = value
    }

    static func parameter(_ host: AUHost, address: AUParameterAddress) -> Float? {
        host.audioUnit.parameterTree?.parameter(withAddress: address)?.value
    }

    /// A slot around an allocated Apple unit, settled (no fade-in).
    static func slot(_ host: AUHost, bypassed: Bool = false) throws -> AUChainSlot {
        var state = AUSlotState(component: host.componentID, name: "test")
        state.isBypassed = bypassed
        return try AUChainSlot(host: host, state: state, startSettled: true)
    }

    /// Renders stereo input through the chain in blocks of `block` frames (the last block
    /// may be shorter), via the interleaved path.
    static func render(_ chain: AUChain, left: [Float], right: [Float], block: Int = 512) -> (left: [Float], right: [Float]) {
        precondition(left.count == right.count)
        var interleaved = [Float](repeating: 0, count: left.count * 2)
        for i in 0..<left.count { interleaved[2 * i] = left[i]; interleaved[2 * i + 1] = right[i] }
        var position = 0
        interleaved.withUnsafeMutableBufferPointer { buffer in
            while position < left.count {
                let n = min(block, left.count - position)
                chain.render(interleaved: buffer.baseAddress! + 2 * position, frames: n)
                position += n
            }
        }
        var outL = [Float](repeating: 0, count: left.count)
        var outR = outL
        for i in 0..<left.count { outL[i] = interleaved[2 * i]; outR[i] = interleaved[2 * i + 1] }
        return (outL, outR)
    }

    static func impulse(count: Int, at index: Int, amplitude: Float = 1) -> [Float] {
        var signal = [Float](repeating: 0, count: count)
        signal[index] = amplitude
        return signal
    }

    static func sine(count: Int, frequency: Double, amplitude: Float = 0.5, rate: Double = AUTest.rate) -> [Float] {
        (0..<count).map { amplitude * Float(sin(2 * Double.pi * frequency * Double($0) / rate)) }
    }

    static func rms(_ signal: ArraySlice<Float>) -> Double {
        guard !signal.isEmpty else { return 0 }
        let sum = signal.reduce(0.0) { $0 + Double($1) * Double($1) }
        return (sum / Double(signal.count)).squareRoot()
    }

    /// Index of the largest absolute sample.
    static func peakIndex(_ signal: [Float]) -> Int {
        var best = 0
        var bestValue: Float = 0
        for (i, v) in signal.enumerated() where abs(v) > bestValue { best = i; bestValue = abs(v) }
        return best
    }

    static func maxStep(_ signal: ArraySlice<Float>) -> Float {
        var worst: Float = 0
        var previous: Float?
        for v in signal {
            if let previous { worst = max(worst, abs(v - previous)) }
            previous = v
        }
        return worst
    }

    final class Flag: Sendable {
        private let storage = Atomic<Bool>(false)
        var isSet: Bool { storage.load(ordering: .sequentiallyConsistent) }
        func set(_ value: Bool = true) { storage.store(value, ordering: .sequentiallyConsistent) }
    }

    // MARK: Fake plugins

    /// Counts calls of a fake plugin from any thread.
    final class CallCounter: Sendable {
        let count = Atomic<Int>(0)
        var value: Int { count.load(ordering: .relaxed) }
    }

    /// A render block that pulls its input and applies `transform` to the output planes.
    /// `transform(frames, left, right)` returns the OSStatus.
    static func fakeBlock(counter: CallCounter? = nil,
                          transform: @escaping @Sendable (Int, UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>) -> OSStatus)
        -> AURenderBlock {
        return { flags, timestamp, frames, _, abl, pull in
            counter?.count.wrappingAdd(1, ordering: .relaxed)
            if let pull {
                let status = pull(flags, timestamp, frames, 0, abl)
                if status != noErr { return status }
            }
            let list = UnsafeMutableAudioBufferListPointer(abl)
            guard list.count >= 2,
                  let left = list[0].mData?.assumingMemoryBound(to: Float.self),
                  let right = list[1].mData?.assumingMemoryBound(to: Float.self) else { return kAudio_ParamError }
            return transform(Int(frames), left, right)
        }
    }

    static func gainBlock(_ gain: Float, counter: CallCounter? = nil) -> AURenderBlock {
        fakeBlock(counter: counter) { frames, left, right in
            // `while` rather than a Range loop: Debug builds allocate in the Range iterator, and
            // the allocation probe watches this code too.
            var i = 0
            while i < frames { left[i] *= gain; right[i] *= gain; i += 1 }
            return noErr
        }
    }

    static func slot(block: @escaping AURenderBlock, latency: Int = 0, tail: Int = 0, id: UUID = UUID(),
                     settled: Bool = true, maxFrames: Int = AUTest.maxFrames, rate: Double = AUTest.rate) -> AUChainSlot {
        var state = AUSlotState(id: id, component: delayID, name: "fake")
        state.latencyFrames = latency
        return AUChainSlot(renderBlock: block, state: state, latencyFrames: latency, tailFrames: tail,
                           sampleRate: rate, maxFrames: maxFrames, startSettled: settled)
    }

    /// Prints a measurement line and, when `AU_REPORT_PATH` is set (pass it to xcodebuild as
    /// `TEST_RUNNER_AU_REPORT_PATH`), appends it to that file so a test run can be summarised.
    static func report(_ line: String) {
        print(line)
        guard let path = ProcessInfo.processInfo.environment["AU_REPORT_PATH"],
              let data = (line + "\n").data(using: .utf8) else { return }
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: URL(fileURLWithPath: path))
        }
    }

    static func tempDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("BetterTuneAUTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

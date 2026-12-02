// FineTune/Audio/Feedback/OneShotPlayback.swift
// BetterTune: short app-generated sounds (the volume-feedback pop) that must reach every member
// of an output group. BetterTune's own process is excluded from every tap, so NSSound would only
// ever reach the default device; these sounds are mixed into the bus (`BusEngineHost`) or into a
// private group aggregate (`GroupPopPlayer`) instead.
import AVFoundation
import Foundation
import Synchronization

/// A decoded mono sound. Decoded once and shared, never mutated.
nonisolated final class PopClip: @unchecked Sendable {
    let samples: [Float]
    let sampleRate: Double

    init(samples: [Float], sampleRate: Double) {
        self.samples = samples
        self.sampleRate = sampleRate.isFinite && sampleRate > 0 ? sampleRate : 48_000
    }

    var duration: TimeInterval { Double(samples.count) / sampleRate }

    /// The macOS volume-feedback pop, else Tink. Blocking file IO: call off the main thread.
    static func loadSystemPop() -> PopClip? {
        let paths = [
            "/System/Library/LoginPlugins/BezelServices.loginPlugin/Contents/Resources/volume.aiff",
            "/System/Library/Sounds/Tink.aiff"
        ]
        for path in paths {
            if let clip = load(path: path) { return clip }
        }
        return nil
    }

    static func load(path: String) -> PopClip? {
        guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)) else { return nil }
        let format = file.processingFormat
        let length = AVAudioFrameCount(file.length)
        guard length > 0, length < 48_000 * 10,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: length),
              (try? file.read(into: buffer)) != nil,
              let channels = buffer.floatChannelData else { return nil }
        let frames = Int(buffer.frameLength)
        let channelCount = Int(format.channelCount)
        guard frames > 0, channelCount > 0 else { return nil }
        var mono = [Float](repeating: 0, count: frames)
        for c in 0..<channelCount {
            for i in 0..<frames { mono[i] += channels[c][i] }
        }
        if channelCount > 1 {
            let scale = 1 / Float(channelCount)
            for i in 0..<frames { mono[i] *= scale }
        }
        return PopClip(samples: mono, sampleRate: format.sampleRate)
    }
}

/// Mixes triggered clips into a mono stream at the consumer's sample rate (linear resampling).
///
/// `trigger` runs on any thread; `mix` runs on the feeder thread or an IO proc. A short lock
/// guards the voice list, and the render side never waits for it: a block that meets the
/// trigger mid-update is skipped rather than delayed.
nonisolated final class OneShotMixer: @unchecked Sendable {
    static let maxVoices = 4

    private struct Voice {
        let clip: PopClip
        var position: Double
        let gain: Float
    }

    private let voices = Mutex<[Voice]>([])

    func trigger(_ clip: PopClip, gain: Float) {
        voices.withLock { list in
            if list.count >= Self.maxVoices { list.removeFirst() }
            list.append(Voice(clip: clip, position: 0, gain: gain))
        }
    }

    var isIdle: Bool { voices.withLock { $0.isEmpty } }

    func clear() { voices.withLock { $0.removeAll() } }

    /// Adds the voices into `mono` (which already holds the stream's other content).
    func mix(into mono: UnsafeMutablePointer<Float>, frames: Int, sampleRate: Double) {
        guard frames > 0, sampleRate > 0 else { return }
        _ = voices.withLockIfAvailable { list in
            var i = 0
            while i < list.count {
                let clip = list[i].clip
                let step = clip.sampleRate / sampleRate
                let gain = list[i].gain
                var pos = list[i].position
                let count = clip.samples.count
                clip.samples.withUnsafeBufferPointer { samples in
                    for n in 0..<frames {
                        let index = Int(pos)
                        if index >= count - 1 { pos = Double(count); break }
                        let frac = Float(pos - Double(index))
                        let v = samples[index] + (samples[index + 1] - samples[index]) * frac
                        mono[n] += v * gain
                        pos += step
                    }
                }
                if pos >= Double(count) {
                    list.remove(at: i)
                } else {
                    list[i].position = pos
                    i += 1
                }
            }
        }
    }
}

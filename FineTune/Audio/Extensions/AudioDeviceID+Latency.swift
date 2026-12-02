// FineTune/Audio/Extensions/AudioDeviceID+Latency.swift
// BetterTune: reported output latency of a device (IN-1, IN-2).
import AudioToolbox
import Foundation

/// What Core Audio reports for the delay between handing a buffer to a device and the
/// sound leaving it, split into the three pieces it publishes. All values are frames at
/// `sampleRate`.
nonisolated struct DeviceLatencyReport: Equatable, Sendable {
    /// `kAudioDevicePropertyLatency` (output scope): fixed device/driver latency.
    var deviceFrames: UInt32
    /// `kAudioDevicePropertySafetyOffset` (output scope): the HAL's write-ahead margin.
    var safetyOffsetFrames: UInt32
    /// `kAudioStreamPropertyLatency` of the first output stream.
    var streamFrames: UInt32
    var sampleRate: Double

    var totalFrames: UInt64 {
        UInt64(deviceFrames) + UInt64(safetyOffsetFrames) + UInt64(streamFrames)
    }

    var totalMs: Double { Self.milliseconds(frames: totalFrames, sampleRate: sampleRate) }
    var deviceMs: Double { Self.milliseconds(frames: UInt64(deviceFrames), sampleRate: sampleRate) }
    var safetyOffsetMs: Double { Self.milliseconds(frames: UInt64(safetyOffsetFrames), sampleRate: sampleRate) }
    var streamMs: Double { Self.milliseconds(frames: UInt64(streamFrames), sampleRate: sampleRate) }

    static func milliseconds(frames: UInt64, sampleRate: Double) -> Double {
        guard sampleRate.isFinite, sampleRate > 0 else { return 0 }
        return Double(frames) / sampleRate * 1000
    }
}

/// When the sound of one group member arrives, relative to the moment BetterTune's mix
/// block is ready: one IO period (the aggregate hands blocks over once per cycle), plus the
/// member's own delay, plus what the device reports about itself.
nonisolated struct PathLatency: Equatable, Sendable {
    var ioMs: Double
    var delayMs: Double
    var reportedMs: Double

    var totalMs: Double { max(0, ioMs) + max(0, delayMs) + max(0, reportedMs) }

    /// Length of one IO cycle for a buffer size, 0 when either value is unusable.
    static func ioPeriodMs(bufferFrames: Int, sampleRate: Double) -> Double {
        guard bufferFrames > 0, sampleRate.isFinite, sampleRate > 0 else { return 0 }
        return Double(bufferFrames) / sampleRate * 1000
    }

    /// Multi-line tooltip: one line per member plus the spread, which is what an
    /// alignment needs to cancel (IN-2).
    static func tooltip(for entries: [(name: String, path: PathLatency)], locale: Locale) -> String {
        guard !entries.isEmpty else { return l10n("No connected devices", locale) }
        var lines = entries.map { entry in
            l10n("\(entry.name): \(format(entry.path.totalMs)) ms (buffer \(format(entry.path.ioMs)) + delay \(format(entry.path.delayMs)) + device \(format(entry.path.reportedMs)))", locale)
        }
        if entries.count > 1 {
            let totals = entries.map(\.path.totalMs)
            if let low = totals.min(), let high = totals.max() {
                lines.append(l10n("Spread: \(format(high - low)) ms", locale))
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func format(_ ms: Double) -> String {
        String(format: "%.1f", ms)
    }
}

nonisolated extension AudioDeviceID {
    /// Reported output latency, or nil when the sample rate cannot be read.
    /// Missing latency properties count as zero (many virtual devices omit them).
    func readOutputLatencyReport() -> DeviceLatencyReport? {
        guard let rate = try? readNominalSampleRate(), rate > 0 else { return nil }
        let device: UInt32 = (try? read(kAudioDevicePropertyLatency, scope: .output, defaultValue: UInt32(0))) ?? 0
        let safety: UInt32 = (try? read(kAudioDevicePropertySafetyOffset, scope: .output, defaultValue: UInt32(0))) ?? 0
        return DeviceLatencyReport(
            deviceFrames: device,
            safetyOffsetFrames: safety,
            streamFrames: firstOutputStreamLatencyFrames(),
            sampleRate: rate
        )
    }

    /// Current IO buffer size in frames, or 0 when unreadable.
    func readBufferFrameSize() -> UInt32 {
        (try? read(kAudioDevicePropertyBufferFrameSize, defaultValue: UInt32(0))) ?? 0
    }

    private func firstOutputStreamLatencyFrames() -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(self, &address, 0, nil, &size) == noErr, size >= UInt32(MemoryLayout<AudioObjectID>.size) else {
            return 0
        }
        var streams = [AudioObjectID](repeating: .unknown, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(self, &address, 0, nil, &size, &streams) == noErr, let first = streams.first else {
            return 0
        }
        return (try? first.read(kAudioStreamPropertyLatency, defaultValue: UInt32(0))) ?? 0
    }
}

// FineTuneTests/DeviceLatencyTests.swift
// BetterTune: reported-latency arithmetic and arrival-time tooltips (IN-1, IN-2).

import Testing
import Foundation
@testable import FineTune

@Suite("Device latency")
struct DeviceLatencyTests {

    @Test("reported latency adds device, safety offset and stream frames")
    func totals() {
        let report = DeviceLatencyReport(deviceFrames: 1_104, safetyOffsetFrames: 128, streamFrames: 0, sampleRate: 48_000)
        #expect(report.totalFrames == 1_232)
        #expect(abs(report.totalMs - 1_232.0 / 48_000 * 1000) < 1e-9)
        #expect(abs(report.deviceMs - 23) < 1e-9)
        #expect(abs(report.safetyOffsetMs - 128.0 / 48) < 1e-9)
        #expect(report.streamMs == 0)
    }

    @Test("frame sums cannot overflow")
    func noOverflow() {
        let report = DeviceLatencyReport(deviceFrames: .max, safetyOffsetFrames: .max, streamFrames: .max, sampleRate: 48_000)
        #expect(report.totalFrames == 3 * UInt64(UInt32.max))
    }

    @Test("an unusable sample rate gives zero, not infinity")
    func badRate() {
        #expect(DeviceLatencyReport(deviceFrames: 100, safetyOffsetFrames: 0, streamFrames: 0, sampleRate: 0).totalMs == 0)
        #expect(DeviceLatencyReport(deviceFrames: 100, safetyOffsetFrames: 0, streamFrames: 0, sampleRate: .nan).totalMs == 0)
        #expect(DeviceLatencyReport.milliseconds(frames: 100, sampleRate: -1) == 0)
    }

    @Test("IO period is buffer frames over the sample rate")
    func ioPeriod() {
        #expect(abs(PathLatency.ioPeriodMs(bufferFrames: 128, sampleRate: 48_000) - 128.0 / 48) < 1e-9)
        #expect(abs(PathLatency.ioPeriodMs(bufferFrames: 512, sampleRate: 44_100) - 11.6099) < 1e-3)
        #expect(PathLatency.ioPeriodMs(bufferFrames: 0, sampleRate: 48_000) == 0)
        #expect(PathLatency.ioPeriodMs(bufferFrames: 128, sampleRate: 0) == 0)
    }

    @Test("arrival time is buffer + delay + reported latency")
    func arrival() {
        let path = PathLatency(ioMs: 2.5, delayMs: 10, reportedMs: 23)
        #expect(path.totalMs == 35.5)
        #expect(PathLatency(ioMs: -1, delayMs: 0, reportedMs: 5).totalMs == 5)
    }

    @Test("tooltip lists every member and the spread")
    func tooltip() {
        let text = PathLatency.tooltip(for: [
            (name: "Speakers", path: PathLatency(ioMs: 2.7, delayMs: 0, reportedMs: 23.1)),
            (name: "Headphones", path: PathLatency(ioMs: 2.7, delayMs: 5, reportedMs: 12)),
        ], locale: enLocale)
        #expect(text.contains("Speakers: 25.8 ms"))
        #expect(text.contains("Headphones: 19.7 ms"))
        #expect(text.contains("Spread: 6.1 ms"))
        #expect(text.contains("delay 5.0"))
    }

    @Test("a single member has no spread line, and an empty list says so")
    func tooltipEdges() {
        let single = PathLatency.tooltip(for: [(name: "Only", path: PathLatency(ioMs: 1, delayMs: 0, reportedMs: 1))], locale: enLocale)
        #expect(!single.contains("Spread"))
        #expect(PathLatency.tooltip(for: [], locale: enLocale) == "No connected devices")
    }
}

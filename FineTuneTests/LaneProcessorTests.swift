// FineTuneTests/LaneProcessorTests.swift
// BetterTune: per-device lane DSP — delay accuracy, click-free delay changes,
// channel modes, polarity, gain ramps and output placement.

import Testing
import Foundation
@testable import FineTune

@Suite("LaneProcessor")
@MainActor
struct LaneProcessorTests {

    private static let rate: Double = 48_000

    /// Runs `input` (stereo interleaved) through the lane in blocks, returning a stereo output.
    private func render(_ lane: LaneProcessor, input: [Float], block: Int = 256, channels: Int = 2, left: Int = 0, right: Int = 1, beforeBlock: ((Int) -> Void)? = nil) -> [Float] {
        let frames = input.count / 2
        var out = [Float](repeating: 0, count: frames * channels)
        var start = 0
        var blockIndex = 0
        while start < frames {
            beforeBlock?(blockIndex)
            let n = min(block, frames - start)
            input.withUnsafeBufferPointer { src in
                out.withUnsafeMutableBufferPointer { dst in
                    lane.process(
                        source: src.baseAddress!.advanced(by: start * 2),
                        frameCount: n,
                        output: dst.baseAddress!.advanced(by: start * channels),
                        outputChannels: channels,
                        left: left,
                        right: right
                    )
                }
            }
            start += n
            blockIndex += 1
        }
        return out
    }

    private func impulse(frames: Int, at index: Int, value: Float = 0.5) -> [Float] {
        var x = [Float](repeating: 0, count: frames * 2)
        x[index * 2] = value
        x[index * 2 + 1] = value
        return x
    }

    private func firstNonZeroFrame(_ out: [Float], channels: Int = 2) -> Int? {
        stride(from: 0, to: out.count, by: channels).first { abs(out[$0]) > 1e-6 }.map { $0 / channels }
    }

    @Test("zero delay and unity gain pass the signal through unchanged")
    func passthrough() {
        let lane = LaneProcessor(deviceUID: "a", sampleRate: Self.rate, settings: .neutral)
        let input = (0..<1024).flatMap { i -> [Float] in [Float(sin(Double(i) * 0.05)) * 0.5, Float(cos(Double(i) * 0.03)) * 0.4] }
        let out = render(lane, input: input)
        for i in 0..<input.count { #expect(abs(out[i] - input[i]) < 1e-6) }
    }

    @Test("delay is sample-accurate", arguments: [0.0, 1.0, 10.0, 23.06, 250.0])
    func delayIsSampleAccurate(ms: Double) {
        var settings = LaneSettings.neutral
        settings.delayMs = ms
        let lane = LaneProcessor(deviceUID: "a", sampleRate: Self.rate, settings: settings)
        let expected = Int((ms / 1000 * Self.rate).rounded())
        let out = render(lane, input: impulse(frames: expected + 2048, at: 0))
        #expect(firstNonZeroFrame(out) == expected)
        #expect(abs(out[expected * 2] - 0.5) < 1e-6)
    }

    @Test("delay above the ring capacity is clamped, not wrapped")
    func delayClamp() {
        var settings = LaneSettings.neutral
        settings.delayMs = 5_000
        let lane = LaneProcessor(deviceUID: "a", sampleRate: Self.rate, settings: settings, maxDelayMs: 100, maxFrames: 512)
        #expect(lane.currentDelayFrames == lane.maxDelayFrames)
        #expect(lane.maxDelayFrames >= Int(0.1 * Self.rate))
    }

    @Test("changing the delay crossfades without a level dip on steady signals")
    func delayChangeIsSmooth() {
        let lane = LaneProcessor(deviceUID: "a", sampleRate: Self.rate, settings: .neutral)
        let frames = 48_000
        let input = [Float](repeating: 0.5, count: frames * 2)
        var settings = LaneSettings.neutral
        let out = render(lane, input: input, block: 256) { block in
            if block == 40 { settings.delayMs = 7.5; lane.apply(settings) }
            if block == 80 { settings.delayMs = 1.0; lane.apply(settings) }
        }
        // After the first block the ring holds 0.5 everywhere both reads land, so a correct
        // crossfade between two equal values never dips.
        let delayFrames = Int(0.0075 * Self.rate)
        for i in (256 * 40 + delayFrames)..<frames {
            #expect(abs(out[i * 2] - 0.5) < 1e-5, "dip at frame \(i)")
            if abs(out[i * 2] - 0.5) >= 1e-5 { break }
        }
    }

    @Test("new delay is fully in effect once the 20 ms crossfade finishes")
    func delayChangeTakesEffect() {
        let lane = LaneProcessor(deviceUID: "a", sampleRate: Self.rate, settings: .neutral)
        var settings = LaneSettings.neutral
        settings.delayMs = 10
        lane.apply(settings)
        // Warm-up silence long enough for the crossfade to complete.
        _ = render(lane, input: [Float](repeating: 0, count: 4_800 * 2))
        #expect(lane.currentDelayFrames == 480)
        let out = render(lane, input: impulse(frames: 2_048, at: 0))
        #expect(firstNonZeroFrame(out) == 480)
    }

    @Test("channel modes map the source pair", arguments: [
        (LaneChannelMode.stereo, Float(0.2), Float(0.6)),
        (.swapped, 0.6, 0.2),
        (.mono, 0.4, 0.4),
        (.leftOnly, 0.2, 0.2),
        (.rightOnly, 0.6, 0.6),
    ])
    func channelModes(mode: LaneChannelMode, expectedL: Float, expectedR: Float) {
        var settings = LaneSettings.neutral
        settings.channelMode = mode
        let lane = LaneProcessor(deviceUID: "a", sampleRate: Self.rate, settings: settings)
        let input = (0..<64).flatMap { _ in [Float(0.2), Float(0.6)] }
        let out = render(lane, input: input)
        #expect(abs(out[62 * 2] - expectedL) < 1e-6)
        #expect(abs(out[62 * 2 + 1] - expectedR) < 1e-6)
    }

    @Test("polarity inversion negates both channels")
    func polarity() {
        var settings = LaneSettings.neutral
        settings.invertPolarity = true
        let lane = LaneProcessor(deviceUID: "a", sampleRate: Self.rate, settings: settings)
        let out = render(lane, input: (0..<32).flatMap { _ in [Float(0.3), Float(-0.1)] })
        #expect(abs(out[20] + 0.3) < 1e-6)
        #expect(abs(out[21] - 0.1) < 1e-6)
    }

    @Test("muting ramps down smoothly instead of stepping to zero")
    func muteRamp() {
        let lane = LaneProcessor(deviceUID: "a", sampleRate: Self.rate, settings: .neutral)
        let frames = 9_600
        let input = [Float](repeating: 0.5, count: frames * 2)
        var settings = LaneSettings.neutral
        let out = render(lane, input: input, block: 128) { block in
            if block == 10 { settings.gain = 0; lane.apply(settings) }
        }
        var largestStep: Float = 0
        for i in 1..<frames { largestStep = max(largestStep, abs(out[i * 2] - out[(i - 1) * 2])) }
        #expect(largestStep < 0.01, "largest sample step \(largestStep)")
        #expect(abs(out[(frames - 1) * 2]) < 1e-3)
    }

    @Test("trim gain follows the dB value")
    func trimGain() {
        let member = GroupMember(deviceUID: "a", trimDB: -6.0206)
        #expect(abs(member.trimGain - 0.5) < 1e-4)
    }

    @Test("writes only its stereo pair inside a wider device buffer")
    func placementInMultichannelBuffer() {
        let lane = LaneProcessor(deviceUID: "a", sampleRate: Self.rate, settings: .neutral)
        let input = (0..<16).flatMap { _ in [Float(0.25), Float(0.75)] }
        let out = render(lane, input: input, channels: 4, left: 2, right: 3)
        for f in 0..<16 {
            #expect(out[f * 4] == 0 && out[f * 4 + 1] == 0)
            #expect(abs(out[f * 4 + 2] - 0.25) < 1e-6)
            #expect(abs(out[f * 4 + 3] - 0.75) < 1e-6)
        }
    }

    @Test("a mono device gets the average of both channels")
    func monoDevice() {
        let lane = LaneProcessor(deviceUID: "a", sampleRate: Self.rate, settings: .neutral)
        let out = render(lane, input: (0..<8).flatMap { _ in [Float(0.2), Float(0.6)] }, channels: 1, left: 0, right: 0)
        #expect(abs(out[5] - 0.4) < 1e-6)
    }

    @Test("blocks larger than maxFrames are not overrun")
    func maxFramesGuard() {
        let lane = LaneProcessor(deviceUID: "a", sampleRate: Self.rate, settings: .neutral, maxFrames: 64)
        var out = [Float](repeating: -1, count: 256 * 2)
        let input = [Float](repeating: 0.1, count: 256 * 2)
        input.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                lane.process(source: src.baseAddress!, frameCount: 256, output: dst.baseAddress!, outputChannels: 2, left: 0, right: 1)
            }
        }
        #expect(abs(out[63 * 2] - 0.1) < 1e-6)
        #expect(out[64 * 2] == -1, "frames beyond maxFrames must be left to the caller")
    }
}

@Suite("LaneLayout")
struct LaneLayoutTests {

    @Test("two stereo devices map to consecutive buffers")
    func twoStereoDevices() {
        let layout = LaneLayout.make(
            deviceUIDs: ["spk", "hp"],
            streamChannelCounts: { _ in [2] },
            preferredStereo: { _ in (0, 1) }
        )
        #expect(layout.outputBufferCount == 2)
        #expect(layout.lanes.map(\.bufferIndex) == [0, 1])
        #expect(layout.lanes.allSatisfy { $0.leftChannel == 0 && $0.rightChannel == 1 })
    }

    @Test("preferred pair 3/4 on a 4-channel interface lands on channels 2 and 3")
    func preferredPairInWideStream() {
        let layout = LaneLayout.make(
            deviceUIDs: ["spk", "umc"],
            streamChannelCounts: { $0 == "umc" ? [4] : [2] },
            preferredStereo: { $0 == "umc" ? (2, 3) : (0, 1) }
        )
        #expect(layout.lanes[1] == .init(deviceUID: "umc", bufferIndex: 1, bufferChannels: 4, leftChannel: 2, rightChannel: 3))
    }

    @Test("a pair inside a device's second stream resolves to that stream's buffer")
    func multiStreamDevice() {
        let layout = LaneLayout.make(
            deviceUIDs: ["multi", "spk"],
            streamChannelCounts: { $0 == "multi" ? [2, 2] : [2] },
            preferredStereo: { $0 == "multi" ? (2, 3) : (0, 1) }
        )
        #expect(layout.outputBufferCount == 3)
        #expect(layout.lanes[0].bufferIndex == 1)
        #expect(layout.lanes[0].leftChannel == 0 && layout.lanes[0].rightChannel == 1)
        #expect(layout.lanes[1].bufferIndex == 2)
    }

    @Test("a pair split across streams falls back to the first stream")
    func splitPairFallsBack() {
        let layout = LaneLayout.make(
            deviceUIDs: ["odd"],
            streamChannelCounts: { _ in [1, 1] },
            preferredStereo: { _ in (0, 1) }
        )
        #expect(layout.lanes[0].bufferIndex == 0)
        #expect(layout.lanes[0].leftChannel == 0 && layout.lanes[0].rightChannel == 0)
    }

    @Test("devices without output streams get no lane")
    func deviceWithoutStreams() {
        let layout = LaneLayout.make(
            deviceUIDs: ["none", "spk"],
            streamChannelCounts: { $0 == "none" ? [] : [2] },
            preferredStereo: { _ in (0, 1) }
        )
        #expect(layout.lanes.map(\.deviceUID) == ["spk"])
        #expect(layout.lanes[0].bufferIndex == 0)
    }

    @Test("matches rejects a buffer list of a different shape")
    func matches() {
        let layout = LaneLayout.make(deviceUIDs: ["a", "b"], streamChannelCounts: { _ in [2] }, preferredStereo: { _ in (0, 1) })
        #expect(layout.matches(bufferChannelCounts: [2, 2]))
        #expect(!layout.matches(bufferChannelCounts: [2]))
        #expect(!layout.matches(bufferChannelCounts: [2, 4]))
    }
}

@Suite("OutputGroup")
struct OutputGroupTests {

    private let builtIns: Set<String> = ["BuiltInSpeakerDevice", "BuiltInHeadphoneOutputDevice"]
    private let bluetooth: Set<String> = ["bt"]

    private func group(_ uids: [String], clock: String? = nil, optional: Set<String> = []) -> OutputGroup {
        OutputGroup(name: "Desk", members: uids.map { GroupMember(deviceUID: $0, isRequired: !optional.contains($0)) }, clockDeviceUID: clock)
    }

    @Test("explicit clock wins when connected")
    func explicitClock() {
        let g = group(["bt", "BuiltInSpeakerDevice"], clock: "bt")
        #expect(g.resolvedClockUID(isConnected: { _ in true }, isBuiltIn: builtIns.contains, isBluetooth: bluetooth.contains) == "bt")
    }

    @Test("automatic clock prefers built-in, then wired, then Bluetooth")
    func automaticClock() {
        let g = group(["bt", "usb", "BuiltInHeadphoneOutputDevice"])
        #expect(g.resolvedClockUID(isConnected: { _ in true }, isBuiltIn: builtIns.contains, isBluetooth: bluetooth.contains) == "BuiltInHeadphoneOutputDevice")
        #expect(g.resolvedClockUID(isConnected: { $0 != "BuiltInHeadphoneOutputDevice" }, isBuiltIn: builtIns.contains, isBluetooth: bluetooth.contains) == "usb")
        #expect(g.resolvedClockUID(isConnected: { $0 == "bt" }, isBuiltIn: builtIns.contains, isBluetooth: bluetooth.contains) == "bt")
    }

    @Test("resolved outputs put the clock first and skip disconnected members")
    func resolvedOutputs() {
        let g = group(["BuiltInHeadphoneOutputDevice", "bt", "BuiltInSpeakerDevice"], clock: "BuiltInSpeakerDevice")
        let uids = g.resolvedOutputUIDs(isConnected: { $0 != "bt" }, isBuiltIn: builtIns.contains, isBluetooth: bluetooth.contains)
        #expect(uids == ["BuiltInSpeakerDevice", "BuiltInHeadphoneOutputDevice"])
    }

    @Test("availability needs every required member")
    func availability() {
        let g = group(["a", "b", "c"], optional: ["c"])
        #expect(g.isAvailable(isConnected: { $0 != "c" }))
        #expect(!g.isAvailable(isConnected: { $0 != "b" }))
        #expect(!group(["x"], optional: ["x"]).isAvailable(isConnected: { _ in false }))
    }

    @Test("decoding clamps values, drops duplicate members and tolerates unknown enums")
    func tolerantDecoding() throws {
        let json = """
        {"id":"8F1C0000-0000-0000-0000-000000000001","name":"Desk",
         "members":[{"deviceUID":"a","delayMs":5000,"trimDB":-99,"channelMode":"quad"},
                    {"deviceUID":"a"},
                    {"deviceUID":"b","delayMs":-3,"trimDB":12}],
         "onMemberLoss":"explode"}
        """.data(using: .utf8)!
        let g = try JSONDecoder().decode(OutputGroup.self, from: json)
        #expect(g.members.count == 2)
        #expect(g.members[0].delayMs == GroupMember.maxDelayMs)
        #expect(g.members[0].trimDB == GroupMember.minTrimDB)
        #expect(g.members[0].channelMode == .stereo)
        #expect(g.members[1].delayMs == 0)
        #expect(g.members[1].trimDB == GroupMember.maxTrimDB)
        #expect(g.onMemberLoss == .continueWithRemaining)
        #expect(g.includeSystemSounds && g.autoActivate)
    }
}

@Suite("SettingsManager — BetterTune keys")
@MainActor
struct BetterTuneSettingsTests {

    private func makeDirectory() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BetterTuneTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("groups, master bus and device EQ survive a save/load round trip")
    func roundTrip() {
        let dir = makeDirectory()
        let manager = SettingsManager(directory: dir)
        let group = OutputGroup(name: "Desk", members: [GroupMember(deviceUID: "a", delayMs: 23.06), GroupMember(deviceUID: "b", trimDB: -2.5)])
        manager.upsertOutputGroup(group)
        manager.setActiveOutputGroupID(group.id)
        manager.setMasterVolume(0.42)
        manager.setMasterEQ(EQSettings(bandGains: [1, 0, 0, 0, 0, 0, 0, 0, 0, 2], isEnabled: true))
        manager.setDeviceEQ(EQSettings(bandGains: [3, 4, 5, 2, 0, 1, 2, 2, 1, 0], isEnabled: true), for: "a")
        manager.flushSync()

        let reloaded = SettingsManager(directory: dir)
        #expect(reloaded.outputGroups == [group])
        #expect(reloaded.activeOutputGroupID == group.id)
        #expect(abs(reloaded.masterVolume - 0.42) < 1e-6)
        #expect(reloaded.masterEQ.bandGains.last == 2)
        #expect(reloaded.deviceEQ(for: "a").isEnabled)
        #expect(!reloaded.deviceEQ(for: "unknown").isEnabled)
    }

    @Test("deleting the active group clears the active id")
    func deleteActiveGroup() {
        let manager = SettingsManager(directory: makeDirectory())
        let group = OutputGroup(name: "Desk", members: [GroupMember(deviceUID: "a")])
        manager.upsertOutputGroup(group)
        manager.setActiveOutputGroupID(group.id)
        manager.deleteOutputGroup(id: group.id)
        #expect(manager.activeOutputGroupID == nil)
    }

    @Test("an unknown active group id is rejected")
    func unknownActiveGroup() {
        let manager = SettingsManager(directory: makeDirectory())
        manager.setActiveOutputGroupID(UUID())
        #expect(manager.activeOutputGroupID == nil)
    }

    @Test("moving groups matches SwiftUI move semantics")
    func moveGroups() {
        let manager = SettingsManager(directory: makeDirectory())
        let names = ["A", "B", "C", "D"]
        for n in names { manager.upsertOutputGroup(OutputGroup(name: n, members: [])) }
        manager.moveOutputGroups(fromOffsets: IndexSet(integer: 0), toOffset: 3)
        #expect(manager.outputGroups.map(\.name) == ["B", "C", "A", "D"])
        manager.moveOutputGroups(fromOffsets: IndexSet([2, 3]), toOffset: 0)
        #expect(manager.outputGroups.map(\.name) == ["A", "D", "B", "C"])
    }

    @Test("input lock is off by default")
    func inputLockDefault() {
        #expect(AppSettings().lockInputDevice == false)
        let decoded = try? JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        #expect(decoded?.lockInputDevice == false)
    }

    @Test("ignoring an app keeps its volume, EQ and routing")
    func ignoreKeepsSettings() {
        let manager = SettingsManager(directory: makeDirectory())
        manager.setVolume(for: "com.example.daw", to: 0.3)
        manager.setDeviceRouting(for: "com.example.daw", deviceUID: "umc")
        manager.ignoreApp("com.example.daw", info: IgnoredAppInfo(persistenceIdentifier: "com.example.daw", displayName: "DAW", bundleID: "com.example.daw"))
        #expect(manager.getVolume(for: "com.example.daw") == 0.3)
        #expect(manager.getDeviceRouting(for: "com.example.daw") == "umc")
    }

    @Test("IO buffer size only accepts known values")
    func ioBufferValidation() throws {
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"ioBufferFrames":300}"#.utf8))
        #expect(decoded.ioBufferFrames == 0)
        let ok = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"ioBufferFrames":128}"#.utf8))
        #expect(ok.ioBufferFrames == 128)
    }
}

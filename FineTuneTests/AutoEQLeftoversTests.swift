// FineTuneTests/AutoEQLeftoversTests.swift
// Catalog id dedupe, per-file import resilience, preamp ramp, and loudness bypass reset.

import Foundation
import Testing
@testable import FineTune

@Suite("AutoEQ catalog — dedupe by id")
struct AutoEQCatalogDedupeTests {
    @Test("names that slug to the same id collapse to the best-priority source")
    func slugCollision() {
        let text = """
        - [Sennheiser HD 600](./a/HD600) by Rtings
        - [Sennheiser HD-600](./b/HD600) by oratory1990
        - [Other Phone](./c/Other) by crinacle
        """
        let entries = AutoEQFetcher.parseIndexMarkdown(text)
        let ids = entries.map(\.id)
        #expect(Set(ids).count == ids.count)
        let hd = entries.first { $0.name.contains("HD") }
        #expect(hd?.measuredBy == "oratory1990")
        #expect(entries.count == 2)
    }
}

@Suite("AutoEQ imported profiles — per-file errors")
struct AutoEQImportResilienceTests {
    @Test("an unreadable file does not stop later profiles")
    func unreadableSkipped() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("autoeq-import-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let good = "Preamp: -3 dB\nFilter 1: ON PK Fc 100 Hz Gain -2 dB Q 1\n"
        // Invalid UTF-8 cannot be read as a UTF-8 string.
        try Data([0xFF, 0xFE, 0xFD, 0x80]).write(to: dir.appendingPathComponent("a-bad.txt"))
        try good.write(to: dir.appendingPathComponent("z-good.txt"), atomically: true, encoding: .utf8)
        try good.write(to: dir.appendingPathComponent("m-good.txt"), atomically: true, encoding: .utf8)

        let loaded = AutoEQProfileLoader(importDirectory: dir).loadImportedProfiles()
        #expect(Set(loaded.map(\.id)) == ["z-good", "m-good"])
    }
}

@Suite("AutoEQProcessor — preamp ramp")
struct AutoEQPreampRampTests {
    private func profile(preamp: Float) throws -> AutoEQProfile {
        try #require(AutoEQParser.parseDetailed(text: """
        Preamp: \(preamp) dB
        Filter 1: ON PK Fc 100 Hz Gain 0 dB Q 1
        """, name: "T", source: .imported).profile)
    }

    private func run(_ p: AutoEQProcessor, frames n: Int) -> [Float] {
        var input = [Float](repeating: 0.5, count: n * 2)
        var out = [Float](repeating: 0, count: n * 2)
        input.withUnsafeMutableBufferPointer { i in
            out.withUnsafeMutableBufferPointer { o in
                p.process(input: i.baseAddress!, output: o.baseAddress!, frameCount: n)
            }
        }
        return out
    }

    @MainActor @Test("a gain change ramps over several buffers instead of one step")
    func ramps() throws {
        let p = AutoEQProcessor(sampleRate: 48_000)
        p.updateProfile(try profile(preamp: 0))
        _ = run(p, frames: 256)
        #expect(p.appliedGainForTesting == 1)

        p.updateProfile(try profile(preamp: -12))
        let target = p.preampGain
        let out = run(p, frames: 2048)
        #expect(p.appliedGainForTesting == target)
        // Starts at the old gain, ends at the new one, and falls monotonically in between.
        #expect(abs(out[0] - 0.5) < 0.01)
        #expect(abs(out[2 * 2047] - 0.5 * target) < 0.01)
        for f in 1..<AutoEQProcessor.preampRampFrames { #expect(out[2 * f] <= out[2 * (f - 1)]) }
        // A short buffer ramps across the whole buffer, not in one step.
        p.updateProfile(try profile(preamp: 0))
        let short = run(p, frames: 256)
        #expect(short[0] < short[2 * 255])
        #expect(short[0] < 0.5 * 0.5)
        // 256 frames cover a quarter of the ramp, so the gain is not yet at its target.
        #expect(p.appliedGainForTesting < 1)
        for _ in 0..<3 { _ = run(p, frames: 256) }
        #expect(p.appliedGainForTesting == 1)
    }

    @MainActor @Test("a fresh processor starts at its preamp gain")
    func freshStartsAtTarget() throws {
        let p = AutoEQProcessor(sampleRate: 48_000)
        p.updateProfile(try profile(preamp: -8))
        let target = p.preampGain
        let out = run(p, frames: 512)
        for f in 0..<512 { #expect(out[2 * f] <= 0.5 * target + 1e-4) }
        #expect(p.appliedGainForTesting == target)

        // After rendering, a live change still ramps.
        p.updateProfile(try profile(preamp: -4))
        let next = run(p, frames: 512)
        #expect(abs(next[0] - 0.5 * target) < 0.01)
        #expect(next[2 * 511] > next[0])
    }

    @MainActor @Test("adoptSettings on a fresh processor starts at the adopted gain")
    func adoptStartsAtTarget() throws {
        let src = AutoEQProcessor(sampleRate: 48_000)
        src.updateProfile(try profile(preamp: -8))
        let p = AutoEQProcessor(sampleRate: 48_000)
        p.adoptSettings(from: src)
        let out = run(p, frames: 128)
        #expect(out[0] <= 0.5 * src.preampGain + 1e-4)
    }
}

@Suite("LoudnessCompensator — bypass resets pre-gain")
struct LoudnessBypassResetTests {
    private func run(_ c: LoudnessCompensator, frames n: Int) {
        var input = [Float](repeating: 0.1, count: n * 2)
        var out = [Float](repeating: 0, count: n * 2)
        input.withUnsafeMutableBufferPointer { i in
            out.withUnsafeMutableBufferPointer { o in
                c.process(input: i.baseAddress!, output: o.baseAddress!, frameCount: n)
            }
        }
    }

    @Test("applied pre-gain returns to unity while bypassed")
    func resetOnBypass() {
        let c = LoudnessCompensator(sampleRate: 48_000)
        c.updateForVolume(0.1)
        #expect(c.isEnabled)
        run(c, frames: 64)
        #expect(c.appliedPreGainForTesting < 1)

        c.updateForVolume(1.0)
        #expect(!c.isEnabled)
        run(c, frames: 64)
        #expect(c.appliedPreGainForTesting == 1)
    }
}

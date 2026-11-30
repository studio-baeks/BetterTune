// FineTuneTests/GroupBalanceTests.swift
// BetterTune: balance points (trim keyframes along the group volume): interpolation,
// extrapolation, clamping, auto-key and settings decoding.

import Testing
import Foundation
@testable import FineTune

struct GroupBalanceTests {
    private func member(_ points: [(Double, Float)], base: Float = 0) -> GroupMember {
        GroupMember(deviceUID: "d", trimDB: base, trimPoints: points.map { TrimPoint(level: $0.0, trimDB: $0.1) })
    }

    @Test("no points: the flat trim; one point: its value everywhere")
    func flatAndSingle() {
        #expect(member([], base: -3).effectiveTrimDB(atLevel: 0.7) == -3)
        let one = member([(0.5, -4)], base: 0)
        #expect(one.effectiveTrimDB(atLevel: 0) == -4)
        #expect(one.effectiveTrimDB(atLevel: 1) == -4)
    }

    @Test("two points interpolate linearly and extrapolate along the same line")
    func interpolateExtrapolate() {
        let m = member([(0.2, -6), (0.6, -2)])
        #expect(abs(m.effectiveTrimDB(atLevel: 0.4) - -4) < 1e-4)
        #expect(m.effectiveTrimDB(atLevel: 0.2) == -6)
        #expect(m.effectiveTrimDB(atLevel: 0.6) == -2)
        #expect(abs(m.effectiveTrimDB(atLevel: 0.8) - 0) < 1e-4)
        #expect(abs(m.effectiveTrimDB(atLevel: 0.0) - -8) < 1e-4)
    }

    @Test("three points use the neighbouring pair; outside uses the two nearest")
    func threePoints() {
        let m = member([(0.2, 0), (0.5, -3), (0.9, -3)])
        #expect(abs(m.effectiveTrimDB(atLevel: 0.35) - -1.5) < 1e-4)
        #expect(abs(m.effectiveTrimDB(atLevel: 0.7) - -3) < 1e-4)
        #expect(abs(m.effectiveTrimDB(atLevel: 1.0) - -3) < 1e-4)
        #expect(abs(m.effectiveTrimDB(atLevel: 0.1) - 1) < 1e-4)
    }

    @Test("results are clamped to the trim range")
    func clamped() {
        let m = member([(0.2, -20), (0.4, -10)])
        #expect(m.effectiveTrimDB(atLevel: 0) == GroupMember.minTrimDB)
        #expect(m.effectiveTrimDB(atLevel: 1) == GroupMember.maxTrimDB)
    }

    @Test("auto-key inserts, merges within 0.04 and keeps points sorted")
    func autoKey() {
        var m = GroupMember(deviceUID: "d")
        m.setTrim(-2, atLevel: 0.5)
        #expect(m.trimDB == -2 && m.trimPoints.count == 1)
        m.setTrim(-5, atLevel: 0.2)
        #expect(m.trimDB == -2, "the base only follows while there are no points")
        #expect(m.trimPoints.map(\.level) == [0.2, 0.5])
        m.setTrim(-3, atLevel: 0.53)
        #expect(m.trimPoints.count == 2)
        #expect(m.trimPoints[1].trimDB == -3)
        m.setTrim(1, atLevel: 0.9)
        #expect(m.trimPoints.map(\.level) == [0.2, 0.5, 0.9])
    }

    @Test("reset keeps the current effective trim as the flat value")
    func reset() {
        var m = member([(0.2, -6), (0.6, -2)])
        m.resetTrimPoints(keepingLevel: 0.4)
        #expect(m.trimPoints.isEmpty)
        #expect(abs(m.trimDB - -4) < 1e-4)
    }

    @Test("old settings decode without points; points round-trip sorted")
    func codable() throws {
        let old = try JSONDecoder().decode(GroupMember.self, from: Data(#"{"deviceUID":"a","trimDB":-3}"#.utf8))
        #expect(old.trimPoints.isEmpty && old.trimDB == -3)
        let bad = try JSONDecoder().decode(GroupMember.self, from: Data(#"{"deviceUID":"a","trimPoints":5}"#.utf8))
        #expect(bad.trimPoints.isEmpty)
        let m = member([(0.8, -1), (0.2, -5)])
        #expect(m.trimPoints.map(\.level) == [0.2, 0.8])
        let back = try JSONDecoder().decode(GroupMember.self, from: JSONEncoder().encode(m))
        #expect(back == m)
    }
}

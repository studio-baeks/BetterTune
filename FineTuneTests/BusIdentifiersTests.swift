// FineTuneTests/BusIdentifiersTests.swift
import Testing
import Foundation
@testable import FineTune

@Suite("BusMintingAuthority")
struct BusIdentifiersTests {
    @Test("Mints a member for a non-empty UID")
    func mintsMember() throws {
        let m = try #require(BusMintingAuthority.member(deviceUID: "BuiltInSpeakerDevice"))
        #expect(m.rawValue == "BuiltInSpeakerDevice")
        #expect("\(m)" == "BuiltInSpeakerDevice")
    }

    @Test("Empty UID never becomes a write target")
    func emptyRejected() {
        #expect(BusMintingAuthority.member(deviceUID: "") == nil)
        #expect(BusMintingAuthority.captureSource(defaultOutputUID: "", protectedDeviceUIDs: []) == nil)
    }

    @Test("Whitespace-only UID is accepted verbatim (not trimmed behind the caller's back)")
    func whitespaceKept() {
        #expect(BusMintingAuthority.member(deviceUID: " ")?.rawValue == " ")
    }

    @Test("Members compare and hash by UID")
    func equality() throws {
        let a = try #require(BusMintingAuthority.member(deviceUID: "x"))
        let b = try #require(BusMintingAuthority.member(deviceUID: "x"))
        let c = try #require(BusMintingAuthority.member(deviceUID: "y"))
        #expect(a == b)
        #expect(a != c)
        #expect(Set([a, b, c]).count == 2)
    }

    @Test("Capture source from a bus clock carries the clock's UID")
    func sourceFromClock() throws {
        let clock = try #require(BusMintingAuthority.member(deviceUID: "speakers"))
        #expect(BusMintingAuthority.captureSource(clockOf: clock).rawValue == "speakers")
    }

    @Test("A protected device (audio interface) can never be a capture source")
    func protectedRefused() {
        let protected: Set<String> = ["UMC202HD"]
        #expect(BusMintingAuthority.captureSource(defaultOutputUID: "UMC202HD", protectedDeviceUIDs: protected) == nil)
        #expect(BusMintingAuthority.captureSource(defaultOutputUID: "speakers", protectedDeviceUIDs: protected)?.rawValue == "speakers")
    }

    @Test("Protection is exact-match, case-sensitive")
    func protectionExact() {
        #expect(BusMintingAuthority.captureSource(defaultOutputUID: "umc202hd", protectedDeviceUIDs: ["UMC202HD"]) != nil)
    }

    @Test("BusID is a plain value")
    func busID() {
        #expect(BusID("a") == BusID("a"))
        #expect(BusID("a").description == "a")
    }
}

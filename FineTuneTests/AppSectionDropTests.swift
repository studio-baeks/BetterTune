// FineTuneTests/AppSectionDropTests.swift
import CoreGraphics
import Testing
@testable import FineTune

@Suite("App section drop")
struct AppSectionDropTests {
    @Test("payload round-trips")
    func roundTrip() {
        #expect(AppSectionDrop.decode(AppSectionDrop.payload(for: "com.apple.Music")) == "com.apple.Music")
    }

    @Test("foreign payloads are rejected")
    func foreign() {
        #expect(AppSectionDrop.decode("some-device-uid") == nil)
        #expect(AppSectionDrop.decode("bt-app:") == nil)
        #expect(AppSectionDrop.resolve(payload: "uid", target: .direct, directIDs: []) == nil)
    }

    @Test("app dropped on Direct becomes direct")
    func toDirect() {
        let p = AppSectionDrop.payload(for: "a")
        #expect(AppSectionDrop.resolve(payload: p, target: .direct, directIDs: ["b"]) == .moveToDirect("a"))
    }

    @Test("direct app dropped on Apps is processed again")
    func toApps() {
        let p = AppSectionDrop.payload(for: "b")
        #expect(AppSectionDrop.resolve(payload: p, target: .apps, directIDs: ["b"]) == .moveToApps("b"))
    }

    @Test("dropping on the same section does nothing")
    func sameSection() {
        #expect(AppSectionDrop.resolve(payload: AppSectionDrop.payload(for: "a"), target: .apps, directIDs: []) == nil)
        #expect(AppSectionDrop.resolve(payload: AppSectionDrop.payload(for: "b"), target: .direct, directIDs: ["b"]) == nil)
    }

    @Test("the alert row has no payload, so it cannot go to Direct")
    func alertRejected() {
        #expect(AppSectionDrop.payload(for: SoundsRow.alert) == nil)
    }

    @Test("the pointer picks the section it is inside")
    func hitTest() {
        let frames: [AppSection: CGRect] = [
            .apps: CGRect(x: 0, y: 0, width: 400, height: 200),
            .direct: CGRect(x: 0, y: 220, width: 400, height: 60),
        ]
        #expect(AppSectionDrop.section(at: CGPoint(x: 50, y: 100), frames: frames) == .apps)
        #expect(AppSectionDrop.section(at: CGPoint(x: 50, y: 250), frames: frames) == .direct)
        #expect(AppSectionDrop.section(at: CGPoint(x: 50, y: 210), frames: frames) == nil)
        #expect(AppSectionDrop.section(at: CGPoint(x: 50, y: 100), frames: [:]) == nil)
    }
}

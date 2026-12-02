// FineTuneTests/AppStatusNoteTests.swift
// BetterTune: PS-7 interface warning and member name persistence.

import Testing
import Foundation
@testable import FineTune

@Suite("AppStatusNote")
struct AppStatusNoteTests {

    @Test("duplex USB and Thunderbolt devices get a latency warning with the IO cycle")
    func interfaceWarning() {
        let note = AppStatusNote.interfaceWarning(transport: .usb, hasInputs: true, bufferFrames: 256, sampleRate: 48_000, locale: enLocale)
        #expect(note?.isWarning == true)
        #expect(note?.text == "Through BetterTune · +5.3 ms")
        #expect(note?.disablesControls == false)
        #expect(AppStatusNote.interfaceWarning(transport: .thunderbolt, hasInputs: true, bufferFrames: 128, sampleRate: 96_000, locale: enLocale)?.text == "Through BetterTune · +1.3 ms")
    }

    @Test("output-only DACs, built-in and Bluetooth devices get no warning")
    func noWarning() {
        #expect(AppStatusNote.interfaceWarning(transport: .usb, hasInputs: false, bufferFrames: 512, sampleRate: 44_100, locale: enLocale) == nil)
        #expect(AppStatusNote.interfaceWarning(transport: .builtIn, hasInputs: true, bufferFrames: 512, sampleRate: 44_100, locale: enLocale) == nil)
        #expect(AppStatusNote.interfaceWarning(transport: .bluetooth, hasInputs: true, bufferFrames: 512, sampleRate: 44_100, locale: enLocale) == nil)
    }

    @Test("with several interfaces the biggest added latency is shown")
    func largestLatencyWins() {
        let small = AppStatusNote.interfaceWarning(transport: .usb, hasInputs: true, bufferFrames: 64, sampleRate: 48_000, locale: enLocale)
        let big = AppStatusNote.interfaceWarning(transport: .usb, hasInputs: true, bufferFrames: 512, sampleRate: 48_000, locale: enLocale)
        let unknown = AppStatusNote.interfaceWarning(transport: .usb, hasInputs: true, bufferFrames: 0, sampleRate: 48_000, locale: enLocale)
        #expect(AppStatusNote.largestLatency([small, big, unknown].compactMap { $0 }) == big)
        #expect(AppStatusNote.largestLatency([]) == nil)
    }

    @Test("unknown buffer or rate still warns, without a number")
    func unknownTiming() {
        #expect(AppStatusNote.interfaceWarning(transport: .usb, hasInputs: true, bufferFrames: 0, sampleRate: 48_000, locale: enLocale)?.text == "Through BetterTune · adds latency")
    }

    @Test("member device names survive encoding and are optional when decoding")
    func memberName() throws {
        let member = GroupMember(deviceUID: "hp", deviceName: "Headphone Jack")
        let decoded = try JSONDecoder().decode(GroupMember.self, from: JSONEncoder().encode(member))
        #expect(decoded.deviceName == "Headphone Jack")
        let legacy = try JSONDecoder().decode(GroupMember.self, from: Data(#"{"deviceUID":"hp"}"#.utf8))
        #expect(legacy.deviceName == nil)
    }

    @Test("performance mode has a shortcut with a stable id and no auto-repeat")
    func performanceShortcut() {
        #expect(ShortcutAction.allCases.contains(.togglePerformanceMode))
        #expect(ShortcutAction.togglePerformanceMode.supportsRepeat == false)
        #expect(ShortcutAction.togglePerformanceMode.rawValue == "togglePerformanceMode")
    }
}

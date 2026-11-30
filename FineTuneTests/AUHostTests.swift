// FineTuneTests/AUHostTests.swift
// BetterTune: instantiating and configuring Apple's built-in effects offline (design 9.1, 9.2, 9.4, 9.5).
import AudioToolbox
import AVFoundation
import Foundation
import Testing
@testable import FineTune

@Suite("AUHost", .serialized)
struct AUHostTests {

    // MARK: Instantiate and allocate

    @Test("Apple effects instantiate in process and allocate stereo float")
    func instantiateAndAllocate() async throws {
        for id in [AUTest.delayID, AUTest.limiterID, AUTest.lowpassID, AUTest.dynamicsID, AUTest.graphicEQID] {
            let host = try await AUTest.host(id)
            #expect(host.isAllocated, "\(id.fourCCString)")
            #expect(host.loadedMode == .inProcess)
            #expect(host.sampleRate == AUTest.rate)
            #expect(host.maxFrames == AUTest.maxFrames)
            let format = host.audioUnit.outputBusses[0].format
            #expect(format.channelCount == 2)
            #expect(format.commonFormat == .pcmFormatFloat32)
            #expect(!format.isInterleaved)
            #expect(host.audioUnit.maximumFramesToRender == AUAudioFrameCount(AUTest.maxFrames))
            #expect(!host.audioUnit.isRenderingOffline)
            _ = try host.renderBlock()
            host.deallocate()
            #expect(!host.isAllocated)
        }
    }

    @Test("automatic mode loads an Apple unit in process")
    func automaticMode() async throws {
        let host = try await AUHost.instantiate(component: AUTest.lowpassID)
        #expect(host.loadedMode == .inProcess)
    }

    @Test("an unknown component fails to instantiate")
    func unknownComponent() async {
        let missing = AUComponentID(type: "aufx", subType: "nope", manufacturer: "nope")
        await #expect(throws: AUHostError.self) {
            _ = try await AUHost.instantiate(component: missing, mode: .inProcess)
        }
    }

    @Test("non-effect components are refused before touching the system")
    func nonEffect() async {
        let instrument = AUComponentID(type: "aumu", subType: "dls ", manufacturer: "appl")
        await #expect(throws: AUHostError.invalidConfiguration("aumu/dls /appl is not an effect")) {
            _ = try await AUHost.instantiate(component: instrument, mode: .inProcess)
        }
    }

    @Test("the render block is unavailable before allocation")
    func renderBlockBeforeAllocation() async throws {
        let host = try await AUHost.instantiate(component: AUTest.delayID, mode: .inProcess)
        #expect(throws: AUHostError.notAllocated) { _ = try host.renderBlock() }
    }

    @Test("invalid sample rates and frame counts are rejected")
    func invalidConfiguration() async throws {
        let host = try await AUHost.instantiate(component: AUTest.delayID, mode: .inProcess)
        for rate in [0.0, -44_100, .nan, .infinity, 100, 1e9] {
            #expect(throws: AUHostError.self) { try host.allocate(sampleRate: rate, maxFrames: 512) }
        }
        for frames in [0, -1, 1_000_000] {
            #expect(throws: AUHostError.self) { try host.allocate(sampleRate: 48_000, maxFrames: frames) }
        }
        #expect(!host.isAllocated)
        try host.allocate(sampleRate: 48_000, maxFrames: 512)
        #expect(host.isAllocated)
    }

    @Test("reallocate switches the sample rate and recomputes latency")
    func rateChange() async throws {
        let host = try await AUTest.host(AUTest.limiterID, rate: 44_100)
        let at44 = host.latencyFrames
        try host.reallocate(sampleRate: 48_000, maxFrames: 1024)
        #expect(host.sampleRate == 48_000)
        #expect(host.maxFrames == 1024)
        #expect(host.audioUnit.outputBusses[0].format.sampleRate == 48_000)
        let at48 = host.latencyFrames
        // AUPeakLimiter reports 2 ms: 89 frames at 44.1 kHz, 96 at 48 kHz.
        #expect(at44 == 89, "got \(at44)")
        #expect(at48 == 96, "got \(at48)")
        try host.reallocate(sampleRate: 96_000, maxFrames: 256)
        #expect(host.latencyFrames > at48)
    }

    @Test("the in-process unit reports the mode it was loaded in")
    func loadedMode() async throws {
        let host = try await AUHost.instantiate(component: AUTest.delayID, mode: .inProcess)
        #expect(host.loadedMode == .inProcess)
        #expect(host.audioUnit.isLoadedInProcess)
    }

    @Test("an Apple unit can also load out of process, or reports why not")
    func outOfProcess() async throws {
        // Out-of-process loading goes through the system AU host service. It must either work
        // (and be reported as out of process) or fail with a clean error within the timeout.
        do {
            let host = try await AUHost.instantiate(component: AUTest.lowpassID, mode: .outOfProcess, timeout: 15)
            try host.allocate(sampleRate: 48_000, maxFrames: 512)
            #expect(host.isAllocated)
            _ = host.loadedMode // .outOfProcess when the service took it, .inProcess if the system declined
            host.deallocate()
        } catch let error as AUHostError {
            #expect(error != .notAllocated)
        }
    }

    // MARK: Quarantine

    @Test("a quarantined component is refused")
    func quarantinedRefused() async {
        let q = AUQuarantine(directory: AUTest.tempDirectory(), processID: 1, isProcessAlive: { _ in false })
        let third = AUComponentID(type: "aufx", subType: "abcd", manufacturer: "Acme")
        q.quarantine(third, reason: "test")
        await #expect(throws: AUHostError.quarantined(third)) {
            _ = try await AUHost.instantiate(component: third, mode: .inProcess, quarantine: q)
        }
        // Nothing was left in flight by the refused call.
        #expect(q.inflightEntries.isEmpty)
    }

    @Test("Apple units instantiate with a quarantine and leave no record")
    func appleWithQuarantine() async throws {
        let q = AUQuarantine(directory: AUTest.tempDirectory(), processID: 1, isProcessAlive: { _ in false })
        let host = try await AUTest.host(AUTest.delayID, quarantine: q)
        #expect(host.beginRenderTracking() == nil)
        #expect(q.inflightEntries.isEmpty)
    }

    // MARK: Channel layout

    @Test("stereo capability rules")
    func stereoCapabilities() {
        func caps(_ values: [Int]) -> [NSNumber] { values.map { NSNumber(value: $0) } }
        #expect(AUHost.supportsStereo(nil))
        #expect(AUHost.supportsStereo([]))
        #expect(AUHost.supportsStereo(caps([2, 2])))
        #expect(AUHost.supportsStereo(caps([-1, -1])))
        #expect(AUHost.supportsStereo(caps([-1, -2])))
        #expect(AUHost.supportsStereo(caps([1, 1, 2, 2])))
        #expect(!AUHost.supportsStereo(caps([1, 1])))
        #expect(!AUHost.supportsStereo(caps([1, 2])))
        #expect(!AUHost.supportsStereo(caps([6, 6])))
        #expect(!AUHost.supportsStereo(caps([0, 2])))
        #expect(!AUHost.supportsStereo(caps([2])), "an odd-length list has no complete pair")
    }

    // MARK: Latency and tail

    @Test("frame conversion rounds up and rejects nonsense")
    func frameConversion() {
        #expect(AUHost.frames(seconds: 0.002, sampleRate: 48_000, capSeconds: nil) == 96)
        #expect(AUHost.frames(seconds: 0.0000001, sampleRate: 48_000, capSeconds: nil) == 1)
        #expect(AUHost.frames(seconds: 0.0020000000949949026, sampleRate: 48_000, capSeconds: nil) == 96)
        #expect(AUHost.frames(seconds: 0.0021, sampleRate: 48_000, capSeconds: nil) == 101)
        #expect(AUHost.frames(seconds: 0, sampleRate: 48_000, capSeconds: nil) == 0)
        #expect(AUHost.frames(seconds: -1, sampleRate: 48_000, capSeconds: nil) == 0)
        #expect(AUHost.frames(seconds: .nan, sampleRate: 48_000, capSeconds: nil) == 0)
        #expect(AUHost.frames(seconds: .infinity, sampleRate: 48_000, capSeconds: nil) == 0)
        #expect(AUHost.frames(seconds: 1, sampleRate: 0, capSeconds: nil) == 0)
        #expect(AUHost.frames(seconds: 30, sampleRate: 48_000, capSeconds: 10) == 480_000)
    }

    @Test("latency and tail are read from the plugin")
    func latencyAndTail() async throws {
        let limiter = try await AUTest.host(AUTest.limiterID)
        #expect(limiter.latencyFrames == 96)
        #expect(limiter.tailFrames == 4_800)

        let lowpass = try await AUTest.host(AUTest.lowpassID)
        #expect(lowpass.latencyFrames == 0)

        // AUDelay reports a 20.9 s tail: the host caps it at 10 s.
        let delay = try await AUTest.host(AUTest.delayID)
        #expect(delay.tailFrames == 480_000)
    }

    @Test("latency is re-read after allocation because some units change it")
    func latencyAfterAllocation() async throws {
        let host = try await AUHost.instantiate(component: AUTest.dynamicsID, mode: .inProcess)
        try host.allocate(sampleRate: 48_000, maxFrames: 4096)
        #expect(abs(host.latencyFrames - Int((host.audioUnit.latency * 48_000).rounded())) <= 1)
        #expect(host.latencyFrames > 0)
    }

    // MARK: Full state

    @Test("fullState survives a save, change and restore")
    func stateRoundTrip() async throws {
        let host = try await AUTest.host(AUTest.delayID)
        AUTest.setParameter(host, address: 1, 0.321)
        AUTest.setParameter(host, address: 2, -33)
        let saved = try host.saveState()
        #expect(!saved.isEmpty)

        AUTest.setParameter(host, address: 1, 0.05)
        AUTest.setParameter(host, address: 2, 10)
        try host.restoreState(saved)
        #expect(abs((AUTest.parameter(host, address: 1) ?? 0) - 0.321) < 1e-4)
        #expect(abs((AUTest.parameter(host, address: 2) ?? 0) + 33) < 1e-3)
    }

    @Test("state restores onto a fresh instance before allocation (design order)")
    func stateBeforeAllocate() async throws {
        let source = try await AUTest.host(AUTest.delayID)
        AUTest.setParameter(source, address: 1, 0.456)
        AUTest.setParameter(source, address: 0, 77)
        let saved = try source.saveState()

        let clone = try await AUHost.instantiate(component: AUTest.delayID, mode: .inProcess)
        try clone.restoreState(saved)
        try clone.allocate(sampleRate: 48_000, maxFrames: 4096)
        #expect(abs((AUTest.parameter(clone, address: 1) ?? 0) - 0.456) < 1e-4)
        #expect(abs((AUTest.parameter(clone, address: 0) ?? 0) - 77) < 1e-3)
    }

    @Test("state saved at one rate restores at another")
    func stateAcrossRates() async throws {
        let host = try await AUTest.host(AUTest.lowpassID, rate: 44_100)
        AUTest.setParameter(host, address: 0, 1234)
        let saved = try host.saveState()
        let other = try await AUTest.host(AUTest.lowpassID, rate: 96_000)
        try other.restoreState(saved)
        #expect(abs((AUTest.parameter(other, address: 0) ?? 0) - 1234) < 0.5)
    }

    @Test("garbage state is rejected without changing the plugin")
    func invalidState() async throws {
        let host = try await AUTest.host(AUTest.lowpassID)
        AUTest.setParameter(host, address: 0, 2000)
        #expect(throws: AUHostError.self) { try host.restoreState(Data([0, 1, 2, 3, 4])) }
        #expect(throws: AUHostError.self) { try host.restoreState(Data()) }
        // A valid plist that is not a dictionary.
        let array = try PropertyListSerialization.data(fromPropertyList: [1, 2, 3], format: .binary, options: 0)
        #expect(throws: AUHostError.stateInvalid("not a dictionary")) { try host.restoreState(array) }
        #expect(abs((AUTest.parameter(host, address: 0) ?? 0) - 2000) < 0.5)
    }

    @Test("saveState with a timeout returns the same data for a healthy plugin")
    func timedSave() async throws {
        let host = try await AUTest.host(AUTest.graphicEQID)
        let data = try await host.saveState(timeout: 2)
        #expect(!data.isEmpty)
        #expect(try PropertyListSerialization.propertyList(from: data, options: [], format: nil) is [String: Any])
    }

    @Test("pluginBypass toggles shouldBypassEffect")
    func pluginBypass() async throws {
        let host = try await AUTest.host(AUTest.lowpassID)
        host.pluginBypass = true
        #expect(host.audioUnit.shouldBypassEffect)
        host.pluginBypass = false
        #expect(!host.audioUnit.shouldBypassEffect)
    }
}

// FineTune/Views/Rows/AppStatusNote.swift
// BetterTune: why an app row's controls are inactive, or why it deserves a caution.
import AudioToolbox
import Foundation

struct AppStatusNote: Equatable {
    let text: String
    let isWarning: Bool
    /// The app is not processed right now, so its sliders would do nothing.
    let disablesControls: Bool

    static let performanceMode = AppStatusNote(text: "Performance mode · not processed", isWarning: false, disablesControls: true)
    static let directWhileUsingInput = AppStatusNote(text: "Direct while using input", isWarning: false, disablesControls: true)

    /// PS-7: routing an app through BetterTune to an audio interface adds one IO cycle.
    /// Duplex USB/Thunderbolt devices are treated as interfaces; output-only DACs are not.
    static func interfaceWarning(transport: TransportType, hasInputs: Bool, bufferFrames: UInt32, sampleRate: Double) -> AppStatusNote? {
        guard hasInputs else { return nil }
        switch transport {
        case .usb, .thunderbolt: break
        default: return nil
        }
        guard sampleRate > 0, bufferFrames > 0 else {
            return AppStatusNote(text: "Through BetterTune · adds latency", isWarning: true, disablesControls: false)
        }
        let ms = Double(bufferFrames) / sampleRate * 1000
        return AppStatusNote(text: String(format: "Through BetterTune · +%.1f ms", ms), isWarning: true, disablesControls: false)
    }

    @MainActor
    static func resolve(for app: AudioApp, engine: AudioEngine) -> AppStatusNote? {
        if engine.isPerformanceModeActive { return .performanceMode }
        if engine.isAutoDirect(app) { return .directWhileUsingInput }
        guard !engine.isFollowingDefault(for: app),
              let uid = engine.getDeviceUID(for: app),
              let device = engine.deviceMonitor.device(for: uid) else { return nil }
        let frames = (try? device.id.read(kAudioDevicePropertyBufferFrameSize, defaultValue: UInt32(0))) ?? 0
        let rate = (try? device.id.readNominalSampleRate()) ?? 0
        return interfaceWarning(transport: device.id.readTransportType(), hasInputs: device.id.hasInputStreams(), bufferFrames: frames, sampleRate: rate)
    }
}

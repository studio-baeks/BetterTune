// FineTune/Views/Rows/AppStatusNote.swift
// BetterTune: why an app row's controls are inactive, or why it deserves a caution.
import AudioToolbox
import Foundation

struct AppStatusNote: Equatable {
    let text: String
    let isWarning: Bool
    /// The app is not processed right now, so its sliders would do nothing.
    let disablesControls: Bool

    static func directWhileUsingInput(_ locale: Locale) -> AppStatusNote {
        AppStatusNote(text: l10n("Direct while using input", locale), isWarning: false, disablesControls: true)
    }

    /// PS-7: routing an app through BetterTune to an audio interface adds one IO cycle.
    /// Duplex USB/Thunderbolt devices are treated as interfaces; output-only DACs are not.
    static func interfaceWarning(transport: TransportType, hasInputs: Bool, bufferFrames: UInt32, sampleRate: Double, locale: Locale) -> AppStatusNote? {
        guard hasInputs else { return nil }
        switch transport {
        case .usb, .thunderbolt: break
        default: return nil
        }
        guard sampleRate > 0, bufferFrames > 0 else {
            return AppStatusNote(text: l10n("Through BetterTune · adds latency", locale), isWarning: true, disablesControls: false)
        }
        let ms = Double(bufferFrames) / sampleRate * 1000
        return AppStatusNote(text: String(format: l10n("Through BetterTune · +%.1f ms", locale), locale: locale, ms), isWarning: true, disablesControls: false)
    }

    @MainActor
    static func resolve(for app: AudioApp, engine: AudioEngine, locale: Locale) -> AppStatusNote? {
        if engine.isAutoDirect(app) { return directWhileUsingInput(locale) }
        // Every output the app plays on counts: follow-default (a group's members when one
        // is anchored on the default), a multi-device selection, or a single explicit device.
        let uids: [String]
        switch engine.getDeviceSelectionMode(for: app) {
        case .multi:
            uids = Array(engine.getSelectedDeviceUIDs(for: app))
        case .single:
            if engine.isFollowingDefault(for: app) {
                uids = engine.deviceVolumeMonitor.defaultDeviceUID.map { engine.followDefaultOutputUIDs(defaultUID: $0) } ?? []
            } else {
                uids = engine.getDeviceUID(for: app).map { [$0] } ?? []
            }
        }
        let notes: [AppStatusNote] = uids.compactMap { uid in
            guard let device = engine.deviceMonitor.device(for: uid) else { return nil }
            let frames = (try? device.id.read(kAudioDevicePropertyBufferFrameSize, defaultValue: UInt32(0))) ?? 0
            let rate = (try? device.id.readNominalSampleRate()) ?? 0
            return interfaceWarning(transport: device.id.readTransportType(), hasInputs: device.id.hasInputStreams(), bufferFrames: frames, sampleRate: rate, locale: locale)
        }
        return largestLatency(notes)
    }

    /// The warning with the biggest "+N ms" among several interfaces (a numberless
    /// "adds latency" note only wins when no other has a number).
    static func largestLatency(_ notes: [AppStatusNote]) -> AppStatusNote? {
        func ms(_ note: AppStatusNote) -> Double {
            guard let range = note.text.range(of: "+"),
                  let value = Double(note.text[range.upperBound...].prefix { $0.isNumber || $0 == "." }) else { return -1 }
            return value
        }
        return notes.max { ms($0) < ms($1) }
    }
}

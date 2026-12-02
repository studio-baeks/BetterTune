// FineTune/Audio/System/AlertVolumeController.swift
// BetterTune: the macOS alert volume (System Settings > Sound > "Alert volume").
import AppKit
import Observation

/// Reads and writes the macOS alert (sound effects) volume. AppleScript's `volume settings`
/// is the public way to reach it and needs no permission. The test host never touches it.
@MainActor
@Observable
final class AlertVolumeController {
    /// 0…1.
    private(set) var level: Double = 1
    /// Level to restore when un-muting.
    private var levelBeforeMute: Double = 1
    /// True once the system value was read. Until then `level` is only the placeholder 1, and a
    /// row that never appeared (it is hidden) must not act on it: unmuting or restoring would
    /// write 100% over the real alert volume.
    private(set) var isLoaded = false

    @ObservationIgnored private let read: () -> Int?
    @ObservationIgnored private let write: (Int) -> Void

    var isMuted: Bool { level <= 0.0001 }

    init(read: (() -> Int?)? = nil, write: ((Int) -> Void)? = nil) {
        let inert = RuntimeEnvironment.isHostingTests
        self.read = read ?? {
            guard !inert, let value = Self.runScript("alert volume of (get volume settings)")?.int32Value else { return nil }
            return Int(value)
        }
        self.write = write ?? { percent in
            guard !inert else { return }
            _ = Self.runScript("set volume alert volume \(percent)")
        }
        // No read here: this object is created inside a SwiftUI view update (@State), and
        // changing observed state there crashes (AttributeGraph precondition). The row
        // calls refresh() once it appears.
    }

    /// Picks up changes made elsewhere (System Settings).
    func refresh() {
        guard let percent = read() else { return }
        isLoaded = true
        level = Double(min(max(percent, 0), 100)) / 100
        if level > 0 { levelBeforeMute = level }
    }

    func setLevel(_ newLevel: Double) {
        if !isLoaded { refresh() }
        let clamped = min(max(newLevel, 0), 1)
        let percent = Int((clamped * 100).rounded())
        guard percent != Int((level * 100).rounded()) else { return }
        level = Double(percent) / 100
        if level > 0 { levelBeforeMute = level }
        write(percent)
    }

    func setMuted(_ muted: Bool) {
        if !isLoaded { refresh() }
        if muted {
            guard !isMuted else { return }
            levelBeforeMute = level
            level = 0
            write(0)
        } else {
            setLevel(levelBeforeMute > 0 ? levelBeforeMute : 1)
        }
    }

    private static func runScript(_ source: String) -> NSAppleEventDescriptor? {
        var error: NSDictionary?
        return NSAppleScript(source: source)?.executeAndReturnError(&error)
    }
}

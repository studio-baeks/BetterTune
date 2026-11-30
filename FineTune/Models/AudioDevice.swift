// FineTune/Models/AudioDevice.swift
import AppKit
import AudioToolbox

struct AudioDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let icon: NSImage?
    /// Hint only: the device looks like headphones (the kind AutoEQ profiles target).
    let supportsAutoEQ: Bool
    /// Whether AutoEQ correction may be used on this device. True for every
    /// non-virtual output, so speaker profiles can be applied too.
    var allowsAutoEQ: Bool = true

    func hash(into hasher: inout Hasher) {
        hasher.combine(uid)
    }

    static func == (lhs: AudioDevice, rhs: AudioDevice) -> Bool {
        lhs.uid == rhs.uid
    }
}

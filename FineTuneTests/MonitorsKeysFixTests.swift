// FineTuneTests/MonitorsKeysFixTests.swift
import AppKit
import Testing
@testable import FineTune

@Suite("Monitors and keys audit fixes")
@MainActor
struct MonitorsKeysFixTests {

    private func device(_ id: AudioDeviceID, _ uid: String) -> AudioDevice {
        AudioDevice(id: id, uid: uid, name: uid, icon: nil, supportsAutoEQ: false)
    }

    @Test("a duplicate UID from a driver is dropped instead of trapping the dictionary build")
    func duplicateUIDs() {
        let list = [device(1, "a"), device(2, "a"), device(3, "b")]
        let deduped = AudioDeviceMonitor.dedupedByUID(list)
        #expect(deduped.map(\.id) == [1, 3])
        // The call that used to trap.
        _ = Dictionary(uniqueKeysWithValues: deduped.map { ($0.uid, $0) })
    }

    @Test("a missing systemSoundsFollowsDefault key means 'never chosen', not true")
    func followChoiceUnset() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let settings = SettingsManager(directory: dir)
        #expect(settings.systemSoundsFollowChoice == nil)
        #expect(settings.isSystemSoundsFollowingDefault)
        settings.setSystemSoundsFollowDefault(false)
        #expect(settings.systemSoundsFollowChoice == false)
    }

    @Test("a device that is not yet in the list is inserted ahead of listed virtual UIDs only")
    func insertAheadOfVirtual() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let settings = SettingsManager(directory: dir)
        settings.ensureDeviceInPriority("spk")
        settings.ensureDeviceInPriority("bh")
        settings.ensureDeviceInPriority("usb", aheadOf: ["bh"])
        #expect(settings.devicePriorityOrder == ["spk", "usb", "bh"])
        settings.ensureDeviceInPriority("virt2")
        #expect(settings.devicePriorityOrder == ["spk", "usb", "bh", "virt2"])
    }
}

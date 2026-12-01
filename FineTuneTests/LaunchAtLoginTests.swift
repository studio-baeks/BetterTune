// FineTuneTests/LaunchAtLoginTests.swift
// The saved Launch at Login flag follows what the system really did.
import Testing
import Foundation
@testable import FineTune

@MainActor
final class FakeLoginItems: LoginItemService {
    var active = false
    var failRegister = false
    private(set) var registerCalls = 0

    func register() throws {
        registerCalls += 1
        if failRegister { throw NSError(domain: "test", code: 1) }
        active = true
    }

    func unregister() throws { active = false }
    var isActive: Bool { active }
}

@MainActor
@Suite("Launch at Login")
struct LaunchAtLoginTests {
    private func make(_ items: FakeLoginItems) -> SettingsManager {
        SettingsManager(
            directory: FileManager.default.temporaryDirectory.appendingPathComponent("LoginItems-\(UUID().uuidString)"),
            loginItems: items
        )
    }

    @Test("A failed registration leaves the toggle off")
    func failedRegisterStaysOff() {
        let items = FakeLoginItems()
        items.failRegister = true
        let m = make(items)
        var s = m.appSettings
        s.launchAtLogin = true
        m.updateAppSettings(s)
        #expect(m.appSettings.launchAtLogin == false)
    }

    @Test("A successful registration turns the toggle on")
    func successfulRegister() {
        let items = FakeLoginItems()
        let m = make(items)
        var s = m.appSettings
        s.launchAtLogin = true
        m.updateAppSettings(s)
        #expect(m.appSettings.launchAtLogin)
    }

    @Test("Sync adopts the system state without registering")
    func syncFromSystem() {
        let items = FakeLoginItems()
        let m = make(items)
        items.active = true
        m.syncLaunchAtLoginFromSystem()
        #expect(m.appSettings.launchAtLogin)
        items.active = false
        m.syncLaunchAtLoginFromSystem()
        #expect(!m.appSettings.launchAtLogin)
        #expect(items.registerCalls == 0)
    }
}

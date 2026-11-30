// FineTune/Utilities/RuntimeEnvironment.swift
// BetterTune: detects when the app binary is only hosting unit tests.
import Foundation

nonisolated enum RuntimeEnvironment {
    /// True when Xcode launched the app as the host for XCTest / Swift Testing.
    ///
    /// The test host must not behave like the real app: it would request audio-capture,
    /// Bluetooth and notification permission (every rebuild has a new ad-hoc signature, so
    /// macOS asks again each time), tap other apps' audio, read and write the user's real
    /// settings file, and destroy "BetterTune-*" aggregates belonging to a running copy.
    static let isHostingTests: Bool = {
        let env = ProcessInfo.processInfo.environment
        return env["XCTestConfigurationFilePath"] != nil
            || env["XCTestBundlePath"] != nil
            || env["XCTestSessionIdentifier"] != nil
            || NSClassFromString("XCTestCase") != nil
    }()
}

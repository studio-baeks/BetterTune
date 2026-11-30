// FineTune/Shortcuts/PerformanceModeShortcut.swift
// BetterTune: lets shortcuts and URLs toggle performance mode without a concrete engine.
import Foundation

@MainActor
protocol PerformanceModeControlling: AnyObject {
    var isPerformanceModeActive: Bool { get }
    func setPerformanceMode(_ enabled: Bool)
    func togglePerformanceMode()
}

extension AudioEngine: PerformanceModeControlling {}

extension AudioEngine: MetronomeProviding {}

// FineTune/Audio/Bus/BusEngineAvailability.swift
// BetterTune: single switch that keeps the mix-bus engine unselectable until it has been
// validated on real hardware.
import Foundation

nonisolated enum BusEngineAvailability {
    /// False until the mix-bus engine has passed hardware validation. While false the
    /// "Mix bus" choice is disabled in Settings and a persisted `.bus` mode is treated as
    /// `.legacy` by `EffectsGating`.
    static let isReady = false
}

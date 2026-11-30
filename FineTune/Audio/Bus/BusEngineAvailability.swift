// FineTune/Audio/Bus/BusEngineAvailability.swift
// BetterTune: switches that keep the mix-bus engine opt-in until it has been validated on
// real hardware.
import Foundation

nonisolated enum BusEngineAvailability {
    /// False until the mix-bus engine has passed hardware validation. While false the engine
    /// stays legacy by default; the Settings picker still offers "Mix bus (beta)" as an opt-in.
    static let isReady = false

    /// The beta opt-in: lets the Settings picker choose the bus engine before `isReady`.
    static let isBetaSelectable = true

    /// `--legacy-engine` on the command line forces the legacy engine whatever the setting says.
    static let legacyEngineArgument = "--legacy-engine"

    static func launchForcesLegacy(arguments: [String] = CommandLine.arguments) -> Bool {
        arguments.contains(legacyEngineArgument)
    }

    /// Whether a persisted `.bus` choice may take effect now.
    static var allowsBusEngine: Bool { (isReady || isBetaSelectable) && !launchForcesLegacy() }
}

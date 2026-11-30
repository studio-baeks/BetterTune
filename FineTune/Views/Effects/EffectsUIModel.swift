// FineTune/Views/Effects/EffectsUIModel.swift
// BetterTune: shared state behind the effects, balance and leveler controls. One instance
// per SettingsManager, handed to the popup and the Settings window through the environment.
import Observation
import SwiftUI

@MainActor
@Observable
final class EffectsUIModel {
    let settings: SettingsManager
    let controller: EffectsController
    @ObservationIgnored let windows: PluginWindowController
    /// Overridable so previews and tests can show the enabled state.
    @ObservationIgnored var busReady: Bool

    init(settings: SettingsManager,
         controller: EffectsController? = nil,
         busReady: Bool = BusEngineAvailability.isReady) {
        self.settings = settings
        let controller = controller ?? EffectsController(settings: settings, quarantine: AUQuarantine())
        self.controller = controller
        self.busReady = busReady
        let windows = PluginWindowController()
        windows.controller = controller
        controller.presenter = windows
        self.windows = windows
    }

    /// True when the mix-bus engine is the one running, so the controls take effect.
    var controlsEnabled: Bool {
        EffectsGating.controlsEnabled(requested: settings.appSettings.engineMode, busReady: busReady)
    }

    private static var shared: [ObjectIdentifier: EffectsUIModel] = [:]

    /// The model for `settings`, created on first use so the popup and the Settings window
    /// edit the same chains through the same controller.
    static func shared(for settings: SettingsManager) -> EffectsUIModel {
        let key = ObjectIdentifier(settings)
        if let model = shared[key] { return model }
        let model = EffectsUIModel(settings: settings)
        shared[key] = model
        return model
    }
}

private struct EffectsUIKey: EnvironmentKey {
    static let defaultValue: EffectsUIModel? = nil
}

extension EnvironmentValues {
    /// Nil where the effects controls are not wired (previews), which hides them.
    var effectsUI: EffectsUIModel? {
        get { self[EffectsUIKey.self] }
        set { self[EffectsUIKey.self] = newValue }
    }
}

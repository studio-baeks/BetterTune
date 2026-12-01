// FineTune/Views/Rows/AppExpandedPanel.swift
// The panel under an app or alert row, on the shared panel grid: Output, Boost, EQ with
// its bands, then Balance, Leveler and Effects. One surface (the row's), no nested card.
import SwiftUI

struct AppExpandedPanel<Output: View>: View {
    @Binding var eq: EQSettings
    let boost: BoostLevel
    let onBoostChange: (BoostLevel) -> Void
    let userPresets: [UserEQPreset]
    let onEQChange: (EQSettings) -> Void
    let onUserPresetSelected: (UserEQPreset) -> Void
    let onSavePreset: (String, EQSettings) -> Void
    let onDeleteUserPreset: (UUID) -> Void
    let onRenameUserPreset: (UUID, String) -> Void
    /// Identifier of the per-app effects (balance, leveler, plugin chain).
    let effectsIdentifier: String
    let effectsOwnerName: String
    @ViewBuilder let output: Output

    @Environment(\.effectsUI) private var effectsUI

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            PanelRow(label: "Output") { output }
            PanelRow(label: "Boost") { BoostSelector(level: boost, onChange: onBoostChange) }

            PanelSeparator()

            EQPanelView(
                settings: $eq,
                userPresets: userPresets,
                onPresetSelected: { preset in
                    eq = preset.settings
                    onEQChange(preset.settings)
                },
                onUserPresetSelected: { userPreset in
                    eq = userPreset.settings
                    onUserPresetSelected(userPreset)
                },
                onSettingsChanged: onEQChange,
                onSavePreset: onSavePreset,
                onDeleteUserPreset: onDeleteUserPreset,
                onRenameUserPreset: onRenameUserPreset,
                showsBackground: false,
                usesPanelGrid: true
            )

            if let effectsUI {
                PanelSeparator()
                AppEffectsSection(identifier: effectsIdentifier, name: effectsOwnerName, model: effectsUI)
            }
        }
        .padding(.top, DesignTokens.Spacing.sm)
        .padding(.bottom, DesignTokens.Spacing.xs)
    }
}

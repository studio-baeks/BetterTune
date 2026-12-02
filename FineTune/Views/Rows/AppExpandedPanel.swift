// FineTune/Views/Rows/AppExpandedPanel.swift
// The panel under an app or alert row, in FineTune's EQ panel style: one recessed card with the Output picker and boost button,
// the EQ with its bands, then Balance, Leveler and Effects.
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
    /// BetterTune: the per-app "send to groups while using input" switch; nil hides the row.
    var sendToGroups: SendToGroupsOption? = nil
    @ViewBuilder let output: (CGFloat) -> Output

    @Environment(\.effectsUI) private var effectsUI
    /// Height of the output menu, which the boost squares match.
    @State private var menuHeight: CGFloat = 22

    var body: some View {
        PanelCard {
            PanelGroup {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    PanelLabel("Output")
                    Spacer(minLength: DesignTokens.Spacing.sm)
                    output(150)
                        .reportHeight($menuHeight)
                }
                .panelRow()
                .zIndex(1)

                HStack(spacing: DesignTokens.Spacing.sm) {
                    PanelLabel("Boost")
                    Spacer(minLength: DesignTokens.Spacing.sm)
                    BoostSquares(level: boost, height: menuHeight, onChange: onBoostChange)
                }
                .panelRow()

                if let sendToGroups {
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        PanelLabel("Send to groups while using input")
                        Spacer(minLength: DesignTokens.Spacing.sm)
                        Toggle("", isOn: Binding(get: { sendToGroups.isOn }, set: sendToGroups.onChange))
                            .toggleStyle(.paperSwitch)
                            .labelsHidden()
                    }
                    .panelRow()
                    PanelNote(text: "In performance mode, apps using input play directly. Turn on to keep this app routed anyway; adds roughly one I/O buffer of latency.")
                }
            }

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
                AppEffectsSection(identifier: effectsIdentifier, name: effectsOwnerName, model: effectsUI,
                                  showsLevelerAndEffects: false)
            }
        }
    }
}

/// The state and action of the panel's "Send to groups while using input" row.
struct SendToGroupsOption {
    let isOn: Bool
    let onChange: (Bool) -> Void
}

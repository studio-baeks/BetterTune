// FineTune/Views/Groups/MasterEQPanel.swift
// BetterTune: Master EQ editing inline in the popup (same panel as Settings → Audio).
import SwiftUI

struct MasterEQPanel: View {
    let audioEngine: AudioEngine

    /// Local copy so slider drags stay smooth; written through to the engine.
    @State private var masterEQ = EQSettings(isEnabled: false)

    private var settings: SettingsManager { audioEngine.settingsManager }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            Text("Master EQ")
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(DesignTokens.Colors.textSecondary)
                .padding(.horizontal, DesignTokens.Spacing.sm)
            EQPanelView(
                settings: $masterEQ,
                userPresets: settings.getUserPresets(),
                onPresetSelected: { preset in
                    masterEQ = preset.settings
                    audioEngine.setMasterEQ(preset.settings)
                },
                onUserPresetSelected: { userPreset in
                    // Apply only the curve; keep the on/off state.
                    masterEQ.bandGains = userPreset.settings.bandGains
                    audioEngine.setMasterEQ(masterEQ)
                },
                onSettingsChanged: { eq in audioEngine.setMasterEQ(eq) },
                onSavePreset: { name, eq in settings.createUserPreset(name: name, settings: eq) },
                onDeleteUserPreset: { id in settings.deleteUserPreset(id: id) },
                onRenameUserPreset: { id, newName in settings.updateUserPreset(id: id, name: newName) }
            )
        }
        .padding(.vertical, DesignTokens.Spacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Dimensions.rowRadius)
                .fill(DesignTokens.Colors.recessedBackground)
        )
        .onAppear { masterEQ = audioEngine.masterEQ }
    }
}

/// Header button that opens the Master EQ panel; accent-tinted while the EQ is on.
struct MasterEQHeaderButton: View {
    let isOpen: Bool
    let isEnabled: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "slider.vertical.3")
                .font(.system(size: 13, weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(
                    isEnabled
                        ? DesignTokens.Colors.accentPrimary
                        : (isHovered || isOpen ? DesignTokens.Colors.textPrimary : DesignTokens.Colors.textTertiary)
                )
                .frame(width: 26, height: 26)
                .background {
                    if isOpen {
                        RoundedRectangle(cornerRadius: DesignTokens.Dimensions.buttonRadius)
                            .fill(DesignTokens.Colors.glassFillStrong)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(isOpen ? "Close Master EQ" : "Master EQ")
        .accessibilityLabel("Master EQ")
        .accessibilityAddTraits(isOpen ? .isSelected : [])
    }
}

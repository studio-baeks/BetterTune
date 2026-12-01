// FineTune/Views/Groups/MasterEQPanel.swift
// BetterTune: Master EQ editing inline in the popup (same panel as Settings → Audio).
import SwiftUI

struct MasterEQPanel: View {
    let audioEngine: AudioEngine

    /// Local copy so slider drags stay smooth; written through to the engine.
    @State private var masterEQ = EQSettings(isEnabled: false)

    private var settings: SettingsManager { audioEngine.settingsManager }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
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
                onRenameUserPreset: { id, newName in settings.updateUserPreset(id: id, name: newName) },
                showsToggle: false,
                showsBackground: false
            )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { masterEQ = audioEngine.masterEQ }
        // Settings → Audio or a settings reset can change the master EQ while this panel is up;
        // mirror it so the next band move does not write the stale copy back over it.
        .onChange(of: audioEngine.masterEQ) { _, new in
            if new != masterEQ { masterEQ = new }
        }
    }

    /// Badge, title and on/off switch; the preset menu below already names the preset.
    private var header: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            DeviceBadge(icon: nil, isSelected: masterEQ.isEnabled, fallbackSymbol: "slider.vertical.3")
            Text("Master EQ")
                .font(DesignTokens.Typography.rowNameBold)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            Toggle("", isOn: $masterEQ.isEnabled)
                .toggleStyle(.switch)
                .scaleEffect(0.7)
                .labelsHidden()
                .onChange(of: masterEQ.isEnabled) { _, _ in audioEngine.setMasterEQ(masterEQ) }
        }
        .frame(height: DesignTokens.Dimensions.rowContentHeight)
        .hoverableRow()
    }
}

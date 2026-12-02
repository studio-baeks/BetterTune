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
                showsBackground: false,
                usesPanelGrid: true
            )
            // Inset like the rows below, so "Preset" and the menu sit inside the popup edge.
            .padding(.horizontal, DesignTokens.Spacing.sm)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { masterEQ = audioEngine.masterEQ }
        // Settings → Audio or a settings reset can change the master EQ while this panel is up;
        // mirror it so the next band move does not write the stale copy back over it.
        .onChange(of: audioEngine.masterEQ) { _, new in
            if new != masterEQ { masterEQ = new }
        }
    }

    /// A section title like Devices and Sounds, with the on/off switch at its right end.
    private var header: some View {
        HStack {
            SectionHeader(title: "Master EQ")
            Spacer()
            Toggle("", isOn: $masterEQ.isEnabled)
                .toggleStyle(.paperSwitch)
                .labelsHidden()
                .onChange(of: masterEQ.isEnabled) { _, _ in audioEngine.setMasterEQ(masterEQ) }
        }
        .padding(.bottom, DesignTokens.Spacing.xs)
    }
}

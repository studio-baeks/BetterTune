// FineTune/Views/Rows/DeviceSettingsPanel.swift
// The panel under a device row or a group member: one switch for the AutoEQ correction and
// the EQ together, the correction picker, then the preset menu and ten bands.
import SwiftUI

extension AudioEngine {
    /// The device's correction or EQ is audible: the switch is on and something is set.
    func isDeviceEffectActive(_ uid: String) -> Bool {
        let eq = deviceEQ(for: uid)
        let selection = getAutoEQSelection(for: uid)
        let on = eq.isEnabled || selection?.isEnabled == true
        return on && (selection != nil || eq.bandGains.contains { $0 != 0 })
    }
}

extension AudioEngine {
    /// A group member's own EQ or the device's correction is audible while the group plays.
    func isMemberEffectActive(groupID: UUID, deviceUID: String) -> Bool {
        let eq = groupMemberEQ(groupID: groupID, deviceUID: deviceUID)
        let selection = getAutoEQSelection(for: deviceUID)
        let on = eq.isEnabled || selection?.isEnabled == true
        return on && (selection != nil || eq.bandGains.contains { $0 != 0 })
    }
}

/// Unified panel of one output device. Applied order stays AutoEQ first, then the EQ.
///
/// With a `groupID` the preset and bands are that member's group EQ (used only while the
/// group plays); the AutoEQ correction is always the device's own.
struct DeviceEffectsPanel: View {
    @Environment(\.locale) private var locale
    let audioEngine: AudioEngine
    let deviceUID: String
    var groupID: UUID?
    var importError: String?
    var onImport: (String) -> Void = { _ in }

    /// Local copy so slider drags stay smooth; written through to the engine.
    @State private var eq = EQSettings(isEnabled: false)
    @Environment(\.effectsUI) private var effectsUI

    private var settings: SettingsManager { audioEngine.settingsManager }
    private var manager: AutoEQProfileManager { audioEngine.autoEQProfileManager }
    private var device: AudioDevice? { audioEngine.deviceMonitor.device(for: deviceUID) }
    private var selection: AutoEQSelection? { audioEngine.getAutoEQSelection(for: deviceUID) }

    private var isOn: Bool { eq.isEnabled || selection?.isEnabled == true }

    private var correctionName: String {
        guard let selection else { return l10n("None", locale) }
        return manager.profile(for: selection.profileID)?.name
            ?? manager.catalogEntry(for: selection.profileID)?.name
            ?? l10n("None", locale)
    }

    private func readEQ() -> EQSettings {
        if let groupID { return audioEngine.groupMemberEQ(groupID: groupID, deviceUID: deviceUID) }
        return audioEngine.deviceEQ(for: deviceUID)
    }

    private func writeEQ(_ value: EQSettings) {
        if let groupID {
            audioEngine.setGroupMemberEQ(value, groupID: groupID, deviceUID: deviceUID)
        } else {
            audioEngine.setDeviceEQ(value, for: deviceUID)
        }
    }

    private var switchBinding: Binding<Bool> {
        Binding(
            get: { isOn },
            set: { on in
                eq.isEnabled = on
                writeEQ(eq)
                if selection != nil { audioEngine.setAutoEQEnabled(for: deviceUID, enabled: on) }
            }
        )
    }

    var body: some View {
        // Same order as the app panel: [Correction] / [EQ, bands, Preset] / [Balance].
        PanelCard {
            if device?.allowsAutoEQ ?? true {
                PanelGroup {
                    correctionRow.panelRow()
                    if groupID != nil {
                        PanelNote(text: "AutoEQ belongs to the device, in and out of the group")
                    }
                }
            }
            EQPanelView(
                settings: $eq,
                userPresets: settings.getUserPresets(),
                onPresetSelected: { preset in
                    eq = preset.settings
                    writeEQ(preset.settings)
                },
                onUserPresetSelected: { userPreset in
                    eq = userPreset.settings
                    writeEQ(userPreset.settings)
                },
                onSettingsChanged: { writeEQ($0) },
                onSavePreset: { name, eq in settings.createUserPreset(name: name, settings: eq) },
                onDeleteUserPreset: { id in settings.deleteUserPreset(id: id) },
                onRenameUserPreset: { id, newName in settings.updateUserPreset(id: id, name: newName) },
                showsBackground: false,
                usesPanelGrid: true,
                panelSwitch: switchBinding
            )
            if groupID == nil {
                PanelGroup {
                    PanelBalanceRow(
                        value: Binding(
                            get: { settings.deviceBalance(for: deviceUID) },
                            set: { settings.setDeviceBalance($0, for: deviceUID) }),
                        isEnabled: effectsUI?.controlsEnabled ?? true)
                }
            }
        }
        .onAppear { eq = readEQ() }
    }

    private var correctionRow: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            PanelLabel("Correction")
            Spacer(minLength: DesignTokens.Spacing.sm)
            AutoEQPicker(
                profileManager: manager,
                profileName: selection != nil ? correctionName : nil,
                selection: selection,
                favoriteIDs: settings.favoriteAutoEQProfileIDs,
                onSelect: { profile in
                    audioEngine.setAutoEQProfile(for: deviceUID, profileID: profile?.id)
                    if profile != nil {
                        eq.isEnabled = true
                        writeEQ(eq)
                        audioEngine.setAutoEQEnabled(for: deviceUID, enabled: true)
                    }
                },
                onImport: { onImport(deviceUID) },
                onToggleFavorite: { id in
                    if settings.isAutoEQFavorite(id: id) {
                        settings.unfavoriteAutoEQProfile(id: id)
                    } else {
                        settings.favoriteAutoEQProfile(id: id)
                    }
                },
                importError: importError,
                looksLikeHeadphones: device?.supportsAutoEQ ?? true,
                isCorrectionEnabled: selection?.isEnabled ?? false,
                onCorrectionToggle: { audioEngine.setAutoEQEnabled(for: deviceUID, enabled: $0) },
                preampEnabled: audioEngine.autoEQPreampEnabled,
                onPreampToggle: { audioEngine.setAutoEQPreampEnabled(!audioEngine.autoEQPreampEnabled) },
                fieldTitle: correctionName,
                fieldWidth: 150
            )
        }
    }
}

// FineTune/Views/EQPanelView.swift
import SwiftUI

struct EQPanelView: View {
    @Environment(\.locale) private var locale
    @Binding var settings: EQSettings
    let userPresets: [UserEQPreset]
    let onPresetSelected: (EQPreset) -> Void
    let onUserPresetSelected: (UserEQPreset) -> Void
    let onSettingsChanged: (EQSettings) -> Void
    let onSavePreset: (String, EQSettings) -> Void
    let onDeleteUserPreset: (UUID) -> Void
    let onRenameUserPreset: (UUID, String) -> Void
    /// Set for per-app panels: adds balance, leveler and effects below the EQ.
    var effectsLocation: EffectsLocation? = nil
    var effectsOwnerName: String = ""
    /// False when the host row already carries the on/off switch (Master EQ).
    var showsToggle = true
    /// False when the panel sits directly on the popup background (Master EQ).
    var showsBackground = true
    /// Lays the header and bands on the panel grid (label column + controls), with no
    /// surface of its own; the host panel supplies the effects rows.
    var usesPanelGrid = false
    /// Panel grid: the switch's own binding when it does more than the EQ (a device's correction).
    var panelSwitch: Binding<Bool>?

    @Environment(\.effectsUI) private var effectsUI

    @State private var isSaving = false
    @State private var savePresetName = ""
    @FocusState private var isSaveFieldFocused: Bool

    @State private var isRenaming = false
    @State private var renamePresetName = ""
    @State private var renamingPresetID: UUID?
    @FocusState private var isRenameFieldFocused: Bool

    private let frequencyLabels = ["32", "64", "125", "250", "500", "1k", "2k", "4k", "8k", "16k"]

    // MARK: - Preset Matching

    /// Finds the matching built-in preset for the current band gains, if any.
    private var currentBuiltInPreset: EQPreset? {
        EQPreset.allCases.first { $0.settings.bandGains == settings.bandGains }
    }

    /// Finds the matching user preset for the current band gains, if any.
    private var currentUserPreset: UserEQPreset? {
        userPresets.first { $0.settings.bandGains == settings.bandGains }
    }

    /// The currently selected picker item (built-in, user, or nil for "Custom").
    private var selectedPickerItem: EQPickerItem? {
        if let builtIn = currentBuiltInPreset {
            return EQPickerItem(builtIn: builtIn, locale: locale)
        } else if let user = currentUserPreset {
            return EQPickerItem(user: user)
        }
        return nil
    }

    /// Whether the current curve is custom (doesn't match any preset).
    private var isCustomCurve: Bool { selectedPickerItem == nil }

    var body: some View {
        if usesPanelGrid { gridBody } else { legacyBody }
    }

    /// Inside a host's recessed card (app, device, group member): the same header and bands as
    /// FineTune's own EQ panel, without a surface of its own.
    private var gridBody: some View {
        // Order: EQ + switch, the bands, then the preset row under them. A host with its own
        // switch (the popup's EQ tab) leaves the title row out.
        VStack(spacing: DesignTokens.Dimensions.panelRowGap) {
            if showsToggle { gridTitleRow.panelRow() }
            bands
            gridPresetRow.panelRow()
        }
        .animation(DesignTokens.Animation.quick, value: isSaving)
        .animation(DesignTokens.Animation.quick, value: isRenaming)
    }

    /// Panel-grid header, laid out like the other rows: "EQ" label at the left; at the right the
    /// save (or rename) button, the preset menu and the on/off switch.
    private var gridHeaderBar: some View {
        VStack(alignment: .leading, spacing: 12) {
            gridTitleRow
            gridPresetRow
        }
        .zIndex(1)  // Ensure dropdown renders above sliders
    }

    /// "EQ" like the other row labels, the switch at the right edge.
    private var gridTitleRow: some View {
            HStack(spacing: DesignTokens.Spacing.sm) {
                PanelLabel("EQ")
                Spacer(minLength: DesignTokens.Spacing.sm)
                if showsToggle {
                    if let panelSwitch {
                        Toggle("", isOn: panelSwitch)
                            .toggleStyle(.paperSwitch)
                            .labelsHidden()
                            .help("Turns the correction and the equalizer on or off")
                    } else {
                        Toggle("", isOn: $settings.isEnabled)
                            .toggleStyle(.paperSwitch)
                            .labelsHidden()
                            .onChange(of: settings.isEnabled) { _, _ in
                                onSettingsChanged(settings)
                            }
                    }
                }
            }
    }

    /// "Preset" like the other row labels; save / rename beside the preset menu, which is as wide
    /// as the other rows' controls.
    private var gridPresetRow: some View {
            HStack(spacing: DesignTokens.Spacing.sm) {
                PanelLabel("Preset")
                if isRenaming {
                    renamePresetField
                        .transition(.blurReplace.combined(with: .opacity))
                } else if isSaving {
                    savePresetField
                        .transition(.blurReplace.combined(with: .opacity))
                } else {
                    Spacer(minLength: DesignTokens.Spacing.sm)
                    if currentUserPreset != nil {
                        renameButton
                            .transition(.blurReplace.combined(with: .opacity))
                    } else if isCustomCurve {
                        saveButton
                            .transition(.blurReplace.combined(with: .opacity))
                    }
                }
                EQPresetPicker(
                    selectedItem: selectedPickerItem,
                    userPresets: userPresets,
                    onBuiltInSelected: onPresetSelected,
                    onUserPresetSelected: onUserPresetSelected,
                    onDeleteUserPreset: onDeleteUserPreset,
                    onRenameUserPreset: onRenameUserPreset,
                    width: DesignTokens.Dimensions.panelControlWidth
                )
            }
            .zIndex(1)  // The preset menu's dropdown renders above the rows around it
    }


    private var headerBar: some View {
        if usesPanelGrid { return AnyView(gridHeaderBar) }
        return AnyView(legacyHeaderBar)
    }

    private var legacyHeaderBar: some View {
        // Header: Toggle left, save field or spacer in middle, Preset right
        HStack {
            // EQ toggle on left
            if showsToggle {
                HStack(spacing: 6) {
                    if let panelSwitch {
                        Toggle("", isOn: panelSwitch)
                            .toggleStyle(.paperSwitch)
                            .labelsHidden()
                            .help("Turns the correction and the equalizer on or off")
                    } else {
                        Toggle("", isOn: $settings.isEnabled)
                            .toggleStyle(.paperSwitch)
                            .labelsHidden()
                            .onChange(of: settings.isEnabled) { _, _ in
                                onSettingsChanged(settings)
                            }
                    }
                    Text("EQ")
                        .font(DesignTokens.Typography.pickerText)
                        .foregroundStyle(.primary)
                }

            }

            if isRenaming {
                renamePresetField
                    .transition(.blurReplace.combined(with: .opacity))
            } else if isSaving {
                savePresetField
                    .transition(.blurReplace.combined(with: .opacity))
            } else {
                Spacer()

                if currentUserPreset != nil {
                    renameButton
                        .transition(.blurReplace.combined(with: .opacity))
                } else if isCustomCurve {
                    saveButton
                        .transition(.blurReplace.combined(with: .opacity))
                }
            }

            // Preset picker on right (always visible)
            HStack(spacing: DesignTokens.Spacing.sm) {
                EQPresetPicker(
                    selectedItem: selectedPickerItem,
                    userPresets: userPresets,
                    onBuiltInSelected: onPresetSelected,
                    onUserPresetSelected: onUserPresetSelected,
                    onDeleteUserPreset: onDeleteUserPreset,
                    onRenameUserPreset: onRenameUserPreset
                )
            }
        }
        .zIndex(1)  // Ensure dropdown renders above sliders
    }

    private var bands: some View {
        HStack(spacing: 0) {
            ForEach(0..<10, id: \.self) { index in
                EQSliderView(
                    frequency: frequencyLabels[index],
                    gain: Binding(
                        get: { settings.bandGains[index] },
                        set: { newValue in
                            settings.bandGains[index] = newValue
                            onSettingsChanged(settings)
                        }
                    )
                )
                .frame(width: 26, height: 100)
                .frame(maxWidth: .infinity)
            }
        }
        .frame(height: 100)
        .opacity(settings.isEnabled ? 1.0 : 0.3)
        .allowsHitTesting(settings.isEnabled)
        .animation(.easeInOut(duration: 0.2), value: settings.isEnabled)
    }

    private var legacyBody: some View {
        // Entire EQ panel content inside recessed background
        VStack(spacing: 12) {
            headerBar

            bands

            if let effectsUI, case .app(let identifier)? = effectsLocation {
                AppEffectsSection(identifier: identifier, name: effectsOwnerName, model: effectsUI)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background {
            if showsBackground {
                RoundedRectangle(cornerRadius: 10)
                    .fill(DesignTokens.Colors.recessedBackground)
            }
        }
        .padding(.horizontal, 2)
        .padding(.top, DesignTokens.Spacing.xs)
        .padding(.bottom, DesignTokens.Spacing.xs)
        .animation(DesignTokens.Animation.quick, value: isSaving)
        .animation(DesignTokens.Animation.quick, value: isRenaming)
    }

    // MARK: - Save Button

    private var saveButton: some View {
        Button {
            savePresetName = ""
            isSaving = true
            Task { @MainActor in
                isSaveFieldFocused = true
            }
        } label: {
            Image(systemName: "plus.circle")
                .font(.system(size: 13))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(DesignTokens.Colors.interactiveDefault)
        }
        .buttonStyle(.plain)
        .help("Save current EQ as preset")
        .accessibilityLabel("Save current EQ curve as a new preset")
    }

    // MARK: - Save Preset Field

    private var savePresetField: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            TextField("Preset name", text: $savePresetName)
                .textFieldStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .focused($isSaveFieldFocused)
                .onSubmit { commitSave() }
                .onExitCommand { cancelSave() }

            Button {
                commitSave()
            } label: {
                Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(
                        savePresetName.trimmingCharacters(in: .whitespaces).isEmpty
                            ? DesignTokens.Colors.textTertiary
                            : DesignTokens.Colors.accentPrimary
                    )
            }
            .buttonStyle(.plain)
            .disabled(savePresetName.trimmingCharacters(in: .whitespaces).isEmpty)
            .help("Save preset")
            .accessibilityLabel("Confirm save preset")

            Button {
                cancelSave()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(DesignTokens.Colors.textTertiary)
            }
            .buttonStyle(.plain)
            .help("Cancel")
            .accessibilityLabel("Cancel saving preset")
        }
        .padding(.horizontal, DesignTokens.Spacing.sm)
        .padding(.vertical, 4)
        .background {
            RoundedRectangle(cornerRadius: DesignTokens.Dimensions.buttonRadius)
                .fill(.regularMaterial)
        }
        .overlay {
            RoundedRectangle(cornerRadius: DesignTokens.Dimensions.buttonRadius)
                .strokeBorder(DesignTokens.Colors.menuBorderHover, lineWidth: 0.5)
        }
    }

    // MARK: - Save Actions

    private func commitSave() {
        let trimmed = savePresetName.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        // Store with isEnabled = true — isEnabled is per-app state, not preset state
        var presetSettings = settings
        presetSettings.isEnabled = true
        onSavePreset(trimmed, presetSettings)
        isSaving = false
        savePresetName = ""
    }

    private func cancelSave() {
        isSaving = false
        savePresetName = ""
    }

    // MARK: - Rename Button

    private var renameButton: some View {
        Button {
            if let preset = currentUserPreset {
                renamingPresetID = preset.id
                renamePresetName = preset.name
                isRenaming = true
                Task { @MainActor in
                    isRenameFieldFocused = true
                }
            }
        } label: {
            Image(systemName: "pencil")
                .font(.system(size: 12))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(DesignTokens.Colors.interactiveDefault)
        }
        .buttonStyle(.plain)
        .help("Rename preset")
        .accessibilityLabel("Rename current preset")
    }

    // MARK: - Rename Preset Field

    private var renamePresetField: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            TextField("Preset name", text: $renamePresetName)
                .textFieldStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .focused($isRenameFieldFocused)
                .onSubmit { commitRename() }
                .onExitCommand { cancelRename() }

            Button {
                commitRename()
            } label: {
                Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(
                        renamePresetName.trimmingCharacters(in: .whitespaces).isEmpty
                            ? DesignTokens.Colors.textTertiary
                            : DesignTokens.Colors.accentPrimary
                    )
            }
            .buttonStyle(.plain)
            .disabled(renamePresetName.trimmingCharacters(in: .whitespaces).isEmpty)
            .help("Confirm rename")
            .accessibilityLabel("Confirm rename preset")

            Button {
                cancelRename()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(DesignTokens.Colors.textTertiary)
            }
            .buttonStyle(.plain)
            .help("Cancel")
            .accessibilityLabel("Cancel renaming preset")
        }
        .padding(.horizontal, DesignTokens.Spacing.sm)
        .padding(.vertical, 4)
        .background {
            RoundedRectangle(cornerRadius: DesignTokens.Dimensions.buttonRadius)
                .fill(.regularMaterial)
        }
        .overlay {
            RoundedRectangle(cornerRadius: DesignTokens.Dimensions.buttonRadius)
                .strokeBorder(DesignTokens.Colors.menuBorderHover, lineWidth: 0.5)
        }
    }

    // MARK: - Rename Actions

    private func commitRename() {
        let trimmed = renamePresetName.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, let id = renamingPresetID else { return }
        onRenameUserPreset(id, trimmed)
        isRenaming = false
        renamePresetName = ""
        renamingPresetID = nil
    }

    private func cancelRename() {
        isRenaming = false
        renamePresetName = ""
        renamingPresetID = nil
    }
}

// MARK: - Previews

#Preview {
    // Simulating how it appears inside ExpandableGlassRow
    VStack {
        EQPanelView(
            settings: .constant(EQSettings()),
            userPresets: [
                UserEQPreset(name: "My Bass", settings: EQSettings(bandGains: [6, 5, 4, 0, 0, 0, 0, 0, 0, 0]))
            ],
            onPresetSelected: { _ in },
            onUserPresetSelected: { _ in },
            onSettingsChanged: { _ in },
            onSavePreset: { _, _ in },
            onDeleteUserPreset: { _ in },
            onRenameUserPreset: { _, _ in }
        )
    }
    .padding(.horizontal, DesignTokens.Spacing.sm)
    .padding(.vertical, DesignTokens.Spacing.xs)
    .frame(width: 550)
    .padding()
    .background(Color.black.opacity(0.4))
}

#Preview("Custom Curve - Save Visible") {
    VStack {
        EQPanelView(
            settings: .constant(EQSettings(bandGains: [3, 2, 1, 0, -1, 0, 2, 3, 1, 0])),
            userPresets: [],
            onPresetSelected: { _ in },
            onUserPresetSelected: { _ in },
            onSettingsChanged: { _ in },
            onSavePreset: { _, _ in },
            onDeleteUserPreset: { _ in },
            onRenameUserPreset: { _, _ in }
        )
    }
    .padding(.horizontal, DesignTokens.Spacing.sm)
    .padding(.vertical, DesignTokens.Spacing.xs)
    .frame(width: 550)
    .padding()
    .background(Color.black)
}

// FineTune/Views/Settings/Tabs/ShortcutsTab.swift
import SwiftUI
import KeyboardShortcuts

@MainActor
struct ShortcutsTab: View {
    @Environment(\.locale) private var locale
    @Bindable var settings: SettingsManager
    @Bindable var accessibility: AccessibilityPermissionService
    @Bindable var mediaKeyStatus: MediaKeyStatus
    let mediaKeyMonitor: MediaKeyMonitor
    let shortcutsRegistry: ShortcutsRegistry

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                volumeSection
                mediaKeysSection
                hotkeysSection
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.never)
        .onChange(of: settings.appSettings.mediaKeyControlEnabled) { _, _ in
            mediaKeyMonitor.reconcile()
        }
    }

    // MARK: - Volume

    private var volumeSection: some View {
        SettingsSection("Volume") {
            SettingsRow(
                "Volume Step",
                description: "How much each keypress changes the volume. Applies to media keys, configured hotkeys, and arrow-key nav in the popup."
            ) {
                Picker("", selection: $settings.appSettings.volumeHotkeyStep) {
                    ForEach(VolumeHotkeyStep.allCases) { step in
                        Text(step.title(locale)).tag(step)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
            }
        }
    }

    // MARK: - Media Keys

    private var mediaKeysSection: some View {
        SettingsSection("Media Keys") {
            SettingsRow(
                "Media Keys Control",
                description: "Use F11/F12 (or volume keys) to control BetterTune"
            ) {
                Toggle("", isOn: $settings.appSettings.mediaKeyControlEnabled)
                    .toggleStyle(.paperSwitch)
                    .labelsHidden()
            }

            if !accessibility.isTrustedCached {
                SettingsRowDivider()
                AccessibilityPromptStrip(accessibility: accessibility)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
            }

            if mediaKeyStatus.isOffline {
                SettingsRowDivider()
                MediaKeyOfflineCard {
                    mediaKeyMonitor.retry()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }

            // Always reachable: the per-app hotkey HUD obeys this style too, and those
            // hotkeys work without media-key control or Accessibility trust.
            SettingsRowDivider()
            SettingsRow(
                "HUD Style",
                description: "How the volume indicator appears"
            ) {
                HUDStyleSegmentedControl(selection: $settings.appSettings.hudStyle)
            }
        }
    }

    // MARK: - Hotkeys

    private var hotkeysSection: some View {
        SettingsSection("Hotkeys") {
            ForEach(Array(ShortcutAction.allCases.enumerated()), id: \.element) { index, action in
                if index > 0 { SettingsRowDivider() }
                SettingsRow(
                    titleText: action.displayName(locale),
                    descriptionText: description(for: action)
                ) {
                    KeyboardShortcuts.Recorder(
                        for: shortcutsRegistry.name(for: action),
                        onChange: shortcutsRegistry.recordCallback(for: action)
                    )
                }
            }
            // The recorder refuses a key without ⌘, ⌥ or ⌃ (Shift alone does not count) with only a
            // beep, so say it up front.
            SettingsRowDivider()
            Text("Press the keys together with ⌘, ⌥ or ⌃. A key on its own, or with only ⇧, is refused with a beep. Function keys (F1–F20) work alone.")
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(DesignTokens.Colors.textTertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
        }
    }

    private func description(for action: ShortcutAction) -> String {
        switch action {
        case .togglePopup: l10n("Show or hide the menu bar popup", locale)
        case .targetAppVolumeUp: l10n("Raise volume for the app playing audio", locale)
        case .targetAppVolumeDown: l10n("Lower volume for the app playing audio", locale)
        case .targetAppMuteToggle: l10n("Mute or unmute the app playing audio", locale)
        case .toggleOutputGroup: l10n("Turn the last used output group on or off", locale)
        case .nextOutputGroup: l10n("Cycle through output groups, then a single device", locale)
        case .togglePerformanceMode: l10n("Stop or resume all processing for instruments and DAWs", locale)
        case .toggleMetronome: l10n("Start or stop the metronome", locale)
        }
    }
}

// FineTune/Views/Settings/Tabs/GeneralTab.swift
import SwiftUI

@MainActor
struct GeneralTab: View {
    @Bindable var settings: SettingsManager
    let onResetAll: () -> Void
    var onShowStarter: () -> Void = {}

    @State private var showResetConfirmation = false
    @Environment(\.locale) private var locale
    @State private var showImportConfirmation = false
    @State private var importResult: ImportResult?

    private struct ImportResult: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                generalSection
                menuBarSection
                dataSection
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.never)
        .onAppear { settings.syncLaunchAtLoginFromSystem() }
        .confirmationDialog(
            "Reset all settings?",
            isPresented: $showResetConfirmation,
            titleVisibility: .visible
        ) {
            Button("Reset", role: .destructive) { onResetAll() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This cannot be undone.")
        }
    }

    private func languageRow(
        _ title: LocalizedStringKey,
        description: LocalizedStringKey,
        selection: Binding<AppLanguage>
    ) -> some View {
        SettingsRow(title, description: description) {
            DropdownMenu(
                items: AppLanguage.allCases,
                selectedItem: selection.wrappedValue,
                maxVisibleItems: nil,
                width: 180,
                popoverWidth: nil,
                onSelect: { selection.wrappedValue = $0 }
            ) { selected in
                Text(verbatim: selected?.title(in: locale) ?? "")
            } itemContent: { item, _ in
                Text(verbatim: item.title(in: locale))
            }
        }
    }

    // MARK: - General

    private var generalSection: some View {
        SettingsSection("General") {
            SettingsRow(
                "Launch at Login",
                description: "Start BetterTune when you log in"
            ) {
                Toggle("", isOn: $settings.appSettings.launchAtLogin)
                    .toggleStyle(.paperSwitch)
                    .labelsHidden()
            }
            SettingsRowDivider()
            SettingsRow(
                "Theme",
                description: "Match macOS, or lock to Light or Dark"
            ) {
                ThemeTilePicker(selection: $settings.appSettings.appearance)
            }
            SettingsRowDivider()
            languageRow(
                "Menu bar popup language",
                description: "Language of the menu bar popup and its notifications",
                selection: $settings.appSettings.popupLanguage
            )
            SettingsRowDivider()
            languageRow(
                "Settings language",
                description: "Language of this window",
                selection: $settings.appSettings.settingsLanguage
            )
            SettingsRowDivider()
            SettingsRow(
                "Device Disconnect Alerts",
                description: "Show notification when an audio device disconnects"
            ) {
                Toggle("", isOn: $settings.appSettings.showDeviceDisconnectAlerts)
                    .toggleStyle(.paperSwitch)
                    .labelsHidden()
            }
            SettingsRowDivider()
            SettingsRow(
                "Starter",
                description: "Go through the first-run introduction again"
            ) {
                Button("Show Starter…") { onShowStarter() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
    }

    // MARK: - Menu Bar

    private var menuBarSection: some View {
        SettingsSection("Menu Bar") {
            SettingsRow(
                "Icon Style",
                description: "How BetterTune appears in your menu bar"
            ) {
                IconStyleSegmentedControl(selection: $settings.appSettings.menuBarIconStyle)
            }
            SettingsRowDivider()
            SettingsRow(
                "Popup Size",
                description: "Smaller fits more on screen; larger leaves more breathing room."
            ) {
                PopupSizeTilePicker(selection: $settings.appSettings.popupSize)
            }
        }
    }

    // MARK: - Data

    private var dataSection: some View {
        SettingsSection("Data") {
            SettingsRow(
                "Import from FineTune",
                description: FineTuneImporter.isAvailable()
                    ? "Bring over app volumes, EQ, presets, devices and preferences"
                    : "No FineTune settings found on this Mac"
            ) {
                Button("Import from FineTune…") {
                    showImportConfirmation = true
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!FineTuneImporter.isAvailable())
            }
            SettingsRowDivider()
            SettingsRow(
                "Reset All Settings",
                description: "Clear all volumes, EQ, and device routings"
            ) {
                Button(role: .destructive) {
                    showResetConfirmation = true
                } label: {
                    Text("Reset")
                }
                .buttonStyle(.bordered)
                .tint(.red)
                .controlSize(.small)
            }
        }
        .confirmationDialog(
            "Import settings from FineTune?",
            isPresented: $showImportConfirmation,
            titleVisibility: .visible
        ) {
            Button("Import") { runImport() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This replaces matching per-app and device settings. Output groups and other BetterTune-only settings are kept.")
        }
        .alert(item: $importResult) { result in
            Alert(title: Text(result.title), message: Text(result.message), dismissButton: .default(Text("OK")))
        }
    }

    private func runImport() {
        do {
            let summary = try FineTuneImporter.performImport(settings: settings)
            var message = summary.isEmpty
                ? l10n("Nothing to import.", locale)
                : summary.lines(locale).map { "• \($0)" }.joined(separator: "\n")
            if !summary.isEmpty { message += "\n\n" + l10n("Restart BetterTune to apply everything.", locale) }
            importResult = ImportResult(title: l10n("Imported your FineTune settings", locale), message: message)
        } catch {
            importResult = ImportResult(
                title: l10n("Import failed", locale),
                message: (error as? FineTuneImportError)?.message(locale) ?? l10n("Something went wrong.", locale)
            )
        }
    }
}

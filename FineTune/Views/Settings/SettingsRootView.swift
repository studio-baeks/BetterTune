// FineTune/Views/Settings/SettingsRootView.swift
import SwiftUI

@MainActor
struct SettingsRootView: View {
    @Environment(\.locale) private var locale
    @Bindable var settings: SettingsManager
    @Bindable var audioEngine: AudioEngine
    @Bindable var deviceVolumeMonitor: DeviceVolumeMonitor
    @Bindable var accessibility: AccessibilityPermissionService
    @Bindable var mediaKeyStatus: MediaKeyStatus
    let mediaKeyMonitor: MediaKeyMonitor
    let shortcutsRegistry: ShortcutsRegistry
    @ObservedObject var updateManager: UpdateManager
    var onShowStarter: () -> Void = {}

    enum Section: String, Hashable, CaseIterable, Identifiable {
        case general, audio, outputGroups, shortcuts, updates, about
        var id: Self { self }
    }

    @State private var selection: Section = .general

    private let navigator = SettingsNavigator.shared

    var body: some View {
        TabView(selection: $selection) {
            GeneralTab(
                settings: settings,
                onResetAll: {
                    audioEngine.handleSettingsReset()
                    deviceVolumeMonitor.setSystemFollowDefault()
                },
                onShowStarter: onShowStarter
            )
            .tabItem { Label("General", systemImage: "gearshape") }
            .tag(Section.general)

            AudioTab(
                settings: settings,
                audioEngine: audioEngine
            )
            .tabItem { Label("Audio", systemImage: "speaker.wave.2") }
            .tag(Section.audio)

            OutputGroupsTab(settings: settings, audioEngine: audioEngine)
                .tabItem { Label("Output Groups", systemImage: "hifispeaker.2") }
                .tag(Section.outputGroups)

            ShortcutsTab(
                settings: settings,
                accessibility: accessibility,
                mediaKeyStatus: mediaKeyStatus,
                mediaKeyMonitor: mediaKeyMonitor,
                shortcutsRegistry: shortcutsRegistry
            )
            .tabItem { Label("Shortcuts", systemImage: "command") }
            .tag(Section.shortcuts)

            UpdatesTab(updateManager: updateManager)
                .tabItem { Label("Updates", systemImage: "arrow.triangle.2.circlepath") }
                .tag(Section.updates)

            AboutTab()
                .tabItem { Label("About", systemImage: "info.circle") }
                .tag(Section.about)
        }
        .frame(width: 720, height: 560)
        .onAppear { consumeNavigationRequest() }
        .onChange(of: navigator.requestedSection) { _, requested in
            if requested != nil { consumeNavigationRequest() }
        }
        .onChange(of: selection) { _, _ in TestSignalPlayer.shared.stop() }
        .onDisappear { TestSignalPlayer.shared.stop() }
        .preferredColorScheme(settings.appSettings.appearance.swiftUIColorScheme)
        .background(WindowAppearanceBridge(appearance: settings.appSettings.appearance.nsAppearance))
        .background(WindowTitleBridge(title: l10n("BetterTune Settings", locale)))
    }

    /// The popup can ask for a tab (and a group inside it) before or while this window is open.
    private func consumeNavigationRequest() {
        guard let requested = navigator.requestedSection else { return }
        selection = requested
        navigator.clearSectionRequest()
    }
}

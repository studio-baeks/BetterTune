// FineTune/Views/Settings/Tabs/AudioTab.swift
import AppKit
import SwiftUI

@MainActor
struct AudioTab: View {
    @Bindable var settings: SettingsManager
    @Bindable var audioEngine: AudioEngine
    @Bindable var deviceVolumeMonitor: DeviceVolumeMonitor

    /// Memoized sorted output devices for the system-sounds picker.
    @State private var sortedOutputDevices: [AudioDevice] = []
    /// Local copy of the master EQ so slider drags stay smooth; written through to the engine.
    @State private var masterEQ = EQSettings(isEnabled: false)

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                volumeSection
                masterEQSection
                MasterEffectsSection(model: EffectsUIModel.shared(for: settings))
                engineSection
                devicesSection
                performanceSection
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.never)
        .onAppear {
            updateSortedDevices()
            masterEQ = audioEngine.masterEQ
        }
        .onChange(of: audioEngine.masterEQ) { _, new in
            if new != masterEQ { masterEQ = new }
        }
        .onChange(of: audioEngine.outputDevices) { _, _ in updateSortedDevices() }
        .onChange(of: settings.appSettings.engineMode) { _, _ in audioEngine.engineModeChanged() }
        .onChange(of: settings.appSettings.lockInputDevice) { oldValue, newValue in
            if !oldValue && newValue {
                audioEngine.handleInputLockEnabled()
            }
        }
        .onChange(of: settings.appSettings.loudnessCompensationEnabled) { _, newValue in
            audioEngine.setLoudnessCompensationEnabled(newValue)
        }
        .onChange(of: settings.appSettings.loudnessEqualizationEnabled) { _, newValue in
            audioEngine.setLoudnessEqualizationEnabled(newValue)
        }
        .onChange(of: settings.appSettings.pauseWhenIdle) { _, _ in
            audioEngine.idleSuspensionChanged()
        }
        .onChange(of: settings.appSettings.autoDirectInputApps) { _, _ in
            audioEngine.autoDirectInputAppsChanged()
        }
        .onChange(of: settings.appSettings.performanceModeAutoDeviceUIDs) { _, _ in
            audioEngine.performanceSettingsChanged()
        }
        .onChange(of: settings.appSettings.performanceModeAutoBundleIDs) { _, _ in
            audioEngine.performanceSettingsChanged()
        }
    }

    // MARK: - Volume

    private var volumeSection: some View {
        SettingsSection("Volume") {
            SettingsRow(
                "Default Volume",
                description: "Initial volume for new apps"
            ) {
                VolumeSlider(
                    $settings.appSettings.defaultNewAppVolume,
                    range: 0.1...1.0,
                    width: 280
                )
            }
            SettingsRowDivider()
            SettingsRow(
                "Loudness Compensation",
                description: "Boost low frequencies at low volume"
            ) {
                Toggle("", isOn: $settings.appSettings.loudnessCompensationEnabled)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
            }
            SettingsRowDivider()
            SettingsRow(
                "Loudness Leveler",
                description: "Even out loud and quiet passages"
            ) {
                Toggle("", isOn: $settings.appSettings.loudnessEqualizationEnabled)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
            }
        }
    }

    // MARK: - Master EQ

    private var masterEQSection: some View {
        SettingsSection("Master EQ") {
            SettingsRow(
                "Master EQ",
                description: "Shapes everything BetterTune plays"
            ) {
                EmptyView()
            }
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
                onSettingsChanged: { eq in
                    audioEngine.setMasterEQ(eq)
                },
                onSavePreset: { name, eq in
                    settings.createUserPreset(name: name, settings: eq)
                },
                onDeleteUserPreset: { id in
                    settings.deleteUserPreset(id: id)
                },
                onRenameUserPreset: { id, newName in
                    settings.updateUserPreset(id: id, name: newName)
                }
            )
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
        }
    }

    // MARK: - Engine

    private var engineSection: some View {
        SettingsSection("Engine") {
            SettingsRow(
                "Engine",
                descriptionText: EffectsGating.summary(settings.appSettings.engineMode)
            ) {
                HStack(spacing: 6) {
                    ForEach(EngineMode.allCases, id: \.self) { mode in
                        engineChoice(mode)
                    }
                }
            }
            if !BusEngineAvailability.isReady {
                Text(BusEngineAvailability.allowsBusEngine
                     ? "Mix bus is in beta. Switching takes effect at once. Launch with --legacy-engine to force Legacy."
                     : "Mix bus: \(EffectsGating.busUnavailableNote)")
                    .font(.system(size: 11))
                    .foregroundStyle(DesignTokens.Colors.textTertiary)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 10)
            }
        }
    }

    private func engineChoice(_ mode: EngineMode) -> some View {
        let selectable = EffectsGating.isSelectable(mode, busReady: BusEngineAvailability.allowsBusEngine)
        let effective = EffectsGating.effectiveMode(requested: settings.appSettings.engineMode,
                                                    busReady: BusEngineAvailability.allowsBusEngine)
        let selected = effective == mode
        return Button {
            if let next = EffectsGating.selection(mode, busReady: BusEngineAvailability.allowsBusEngine) {
                settings.appSettings.engineMode = next
            }
        } label: {
            Text(EffectsGating.displayName(mode))
                .font(.system(size: 12, weight: selected ? .semibold : .regular))
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background {
                    RoundedRectangle(cornerRadius: DesignTokens.Dimensions.buttonRadius)
                        .fill(selected ? DesignTokens.Colors.glassFillStrong : DesignTokens.Colors.pickerBackground)
                }
        }
        .buttonStyle(.plain)
        .disabled(!selectable)
        .opacity(selectable ? 1 : 0.45)
        .accessibilityLabel(EffectsGating.displayName(mode))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: - Devices

    private var devicesSection: some View {
        SettingsSection("Devices") {
            SettingsRow(
                "Lock Input Device",
                description: "Prevent auto-switching when devices connect"
            ) {
                Toggle("", isOn: $settings.appSettings.lockInputDevice)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
            }
            SettingsRowDivider()
            SettingsRow(
                "System Sounds",
                description: "Where alerts and effects play"
            ) {
                SystemSoundsDevicePicker(
                    devices: sortedOutputDevices,
                    deviceIconOverrides: audioEngine.settingsManager.deviceIconOverrides,
                    selectedDeviceUID: deviceVolumeMonitor.systemDeviceUID,
                    defaultDeviceUID: deviceVolumeMonitor.defaultDeviceUID,
                    isFollowingDefault: deviceVolumeMonitor.isSystemFollowingDefault,
                    onDeviceSelected: { deviceUID in
                        if let device = sortedOutputDevices.first(where: { $0.uid == deviceUID }) {
                            deviceVolumeMonitor.setSystemDeviceExplicit(device.id)
                        }
                    },
                    onSelectFollowDefault: {
                        deviceVolumeMonitor.setSystemFollowDefault()
                    }
                )
            }
            SettingsRowDivider()
            SettingsRow(
                "Alert Volume",
                description: "Volume for alerts and notifications"
            ) {
                VolumeSlider(
                    Binding(
                        get: { deviceVolumeMonitor.alertVolume },
                        set: { deviceVolumeMonitor.setAlertVolume($0) }
                    ),
                    range: 0...1,
                    width: 280
                )
            }
            .task {
                // No CoreAudio listener for alert volume — must poll via AppleScript.
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(2))
                    deviceVolumeMonitor.refreshAlertVolume()
                }
            }
        }
    }

    // MARK: - Performance

    private var performanceSection: some View {
        SettingsSection("Performance") {
            SettingsRow(
                "Pause BetterTune when nothing plays (lets the Mac sleep)",
                description: "Stops audio capture while no app plays. The first moment of a sound after a pause may play unprocessed"
            ) {
                Toggle("", isOn: $settings.appSettings.pauseWhenIdle)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
            }
            SettingsRowDivider()
            SettingsRow(
                "Skip Apps Using Input",
                description: "Apps that record or monitor input are never tapped"
            ) {
                Toggle("", isOn: $settings.appSettings.autoDirectInputApps)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
            }
            SettingsRowDivider()
            directAppsRows
            SettingsRowDivider()
            autoDeviceRows
            SettingsRowDivider()
            autoAppRows
        }
    }

    private var directAppsRows: some View {
        VStack(spacing: 0) {
            SettingsRow(
                "Direct Apps",
                description: "BetterTune leaves these apps alone. Amp sims, DAWs and call apps are added automatically."
            ) {
                addMenu(candidates: runningCandidatesForDirectList) { candidate in
                    if let app = audioEngine.apps.first(where: { $0.persistenceIdentifier == candidate.id }) {
                        audioEngine.ignoreApp(app)
                    }
                }
            }
            ForEach(audioEngine.directAppInfos, id: \.persistenceIdentifier) { info in
                listEntry(
                    title: info.displayName,
                    badge: audioEngine.isDefaultDirectApp(identifier: info.persistenceIdentifier) ? "Default" : nil,
                    removeHelp: "Remove from direct apps"
                ) {
                    audioEngine.unignoreApp(info.persistenceIdentifier)
                }
            }
        }
    }

    private var autoDeviceRows: some View {
        VStack(spacing: 0) {
            SettingsRow(
                "Performance Mode: Devices",
                description: "Turn performance mode on while another app uses one of these devices. Input apps stay direct and these devices are left alone; other apps keep playing without EQ, effects or leveling."
            ) {
                EmptyView()
            }
            ForEach(autoDeviceChoices, id: \.uid) { choice in
                HStack {
                    Toggle(choice.name, isOn: Binding(
                        get: { settings.appSettings.performanceModeAutoDeviceUIDs.contains(choice.uid) },
                        set: { isOn in setAutoDevice(choice.uid, enabled: isOn) }
                    ))
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12))
                    Spacer()
                    if !choice.isConnected {
                        Text("Not connected")
                            .font(.system(size: 11))
                            .foregroundStyle(DesignTokens.Colors.textTertiary)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 4)
            }
            Spacer().frame(height: 8)
        }
    }

    private var autoAppRows: some View {
        VStack(spacing: 0) {
            SettingsRow(
                "Performance Mode: Apps",
                description: "Turn performance mode on while one of these apps runs. Input apps stay direct; other apps keep playing without EQ, effects or leveling."
            ) {
                addMenu(candidates: runningCandidatesForPerformanceList) { candidate in
                    addAutoBundleID(candidate.id)
                }
            }
            ForEach(settings.appSettings.performanceModeAutoBundleIDs, id: \.self) { bundleID in
                listEntry(title: appDisplayName(forBundleID: bundleID), badge: nil, removeHelp: "Remove from list") {
                    settings.appSettings.performanceModeAutoBundleIDs.removeAll { $0 == bundleID }
                }
            }
        }
    }

    private struct ListCandidate: Identifiable {
        let id: String  // persistence identifier or bundle ID
        let name: String
    }

    private var runningCandidatesForDirectList: [ListCandidate] {
        audioEngine.apps
            .filter { !audioEngine.isIgnored(identifier: $0.persistenceIdentifier) }
            .map { ListCandidate(id: $0.persistenceIdentifier, name: $0.name) }
    }

    private var runningCandidatesForPerformanceList: [ListCandidate] {
        let configured = Set(settings.appSettings.performanceModeAutoBundleIDs)
        return NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap { app -> ListCandidate? in
                guard let id = app.bundleIdentifier, !configured.contains(id) else { return nil }
                return ListCandidate(id: id, name: app.localizedName ?? id)
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func addMenu(candidates: [ListCandidate], onPick: @escaping (ListCandidate) -> Void) -> some View {
        Menu("Add App") {
            if candidates.isEmpty {
                Text("No running apps")
            } else {
                ForEach(candidates) { candidate in
                    Button(candidate.name) { onPick(candidate) }
                }
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private func listEntry(title: String, badge: LocalizedStringKey?, removeHelp: LocalizedStringKey, onRemove: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 12))
                .foregroundStyle(DesignTokens.Colors.textPrimary)
            if let badge {
                Text(badge)
                    .font(.system(size: 10))
                    .foregroundStyle(DesignTokens.Colors.textTertiary)
            }
            Spacer()
            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(DesignTokens.Colors.textTertiary)
            }
            .buttonStyle(.plain)
            .help(removeHelp)
            .accessibilityLabel(removeHelp)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 5)
    }

    private struct DeviceChoice {
        let uid: String
        let name: String
        let isConnected: Bool
    }

    /// Connected outputs plus any configured device that is currently unplugged.
    private var autoDeviceChoices: [DeviceChoice] {
        var choices = sortedOutputDevices.map { DeviceChoice(uid: $0.uid, name: $0.name, isConnected: true) }
        let known = Set(choices.map(\.uid))
        for uid in settings.appSettings.performanceModeAutoDeviceUIDs where !known.contains(uid) {
            choices.append(DeviceChoice(uid: uid, name: uid, isConnected: false))
        }
        return choices
    }

    private func setAutoDevice(_ uid: String, enabled: Bool) {
        var uids = settings.appSettings.performanceModeAutoDeviceUIDs
        if enabled {
            if !uids.contains(uid) { uids.append(uid) }
        } else {
            uids.removeAll { $0 == uid }
        }
        settings.appSettings.performanceModeAutoDeviceUIDs = uids
    }

    private func addAutoBundleID(_ bundleID: String) {
        guard !settings.appSettings.performanceModeAutoBundleIDs.contains(bundleID) else { return }
        settings.appSettings.performanceModeAutoBundleIDs.append(bundleID)
    }

    private func appDisplayName(forBundleID bundleID: String) -> String {
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.localizedName {
            return running
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        }
        return bundleID
    }

    private func updateSortedDevices() {
        sortedOutputDevices = audioEngine.prioritySortedOutputDevices
    }
}

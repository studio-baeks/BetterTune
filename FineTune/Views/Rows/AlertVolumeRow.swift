// FineTune/Views/Rows/AlertVolumeRow.swift
// BetterTune: the macOS alert volume as a row at the top of the Apps section.
import SwiftUI

/// Built like an app row (VU meter, app-icon tile, name, mute, slider, %, and the empty
/// boost / device / EQ controls) so it reads as one more source in the Apps list.
struct AlertVolumeRow: View {
    let controller: AlertVolumeController
    /// Owns the alert output device (System Settings' "Play sound effects through").
    let deviceVolumeMonitor: DeviceVolumeMonitor
    let devices: [AudioDevice]
    var deviceIconOverrides: [String: String] = [:]
    let boost: BoostLevel
    let onBoostChange: (BoostLevel) -> Void
    let eqSettings: EQSettings
    let userPresets: [UserEQPreset]
    let onEQChange: (EQSettings) -> Void
    let onUserPresetSelected: (UserEQPreset) -> Void
    let onSavePreset: (String, EQSettings) -> Void
    let onDeleteUserPreset: (UUID) -> Void
    let onRenameUserPreset: (UUID, String) -> Void
    let isEQExpanded: Bool
    let onEQToggle: () -> Void

    @State private var localEQSettings: EQSettings

    init(
        controller: AlertVolumeController,
        deviceVolumeMonitor: DeviceVolumeMonitor,
        devices: [AudioDevice],
        deviceIconOverrides: [String: String] = [:],
        boost: BoostLevel,
        onBoostChange: @escaping (BoostLevel) -> Void,
        eqSettings: EQSettings,
        userPresets: [UserEQPreset],
        onEQChange: @escaping (EQSettings) -> Void,
        onUserPresetSelected: @escaping (UserEQPreset) -> Void,
        onSavePreset: @escaping (String, EQSettings) -> Void,
        onDeleteUserPreset: @escaping (UUID) -> Void,
        onRenameUserPreset: @escaping (UUID, String) -> Void,
        isEQExpanded: Bool,
        onEQToggle: @escaping () -> Void
    ) {
        self.controller = controller
        self.deviceVolumeMonitor = deviceVolumeMonitor
        self.devices = devices
        self.deviceIconOverrides = deviceIconOverrides
        self.boost = boost
        self.onBoostChange = onBoostChange
        self.eqSettings = eqSettings
        self.userPresets = userPresets
        self.onEQChange = onEQChange
        self.onUserPresetSelected = onUserPresetSelected
        self.onSavePreset = onSavePreset
        self.onDeleteUserPreset = onDeleteUserPreset
        self.onRenameUserPreset = onRenameUserPreset
        self.isEQExpanded = isEQExpanded
        self.onEQToggle = onEQToggle
        self._localEQSettings = State(initialValue: eqSettings)
    }

    var body: some View {
        ExpandableGlassRow(isExpanded: isEQExpanded, isFocused: false, usesCardPadding: true) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                VUMeter(level: 0, isMuted: controller.isMuted)
                    .padding(.trailing, 6)
                AlertSoundsTile()
                    .boostBadge(boost)
                    .rowIconSlot()
                Text("Alert Volume")
                    .font(DesignTokens.Typography.rowName)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help("macOS alert and sound-effect volume")
                MuteButton(isMuted: controller.isMuted, levelFraction: controller.level) {
                    controller.setMuted(!controller.isMuted)
                }
                LiquidGlassSlider(value: Binding(get: { controller.level }, set: { controller.setLevel($0) }))
                    .frame(width: DesignTokens.Dimensions.rowSliderWidth)
                    .opacity(controller.isMuted ? 0.5 : 1)
                EditablePercentage(
                    percentage: Binding(
                        get: { Int((controller.level * 100).rounded()) },
                        set: { controller.setLevel(Double($0) / 100) }
                    ),
                    range: 0...100
                )
                EQToggleButton(isExpanded: isEQExpanded, action: onEQToggle)
                    .rowTrailingSlot()
            }
            .frame(height: DesignTokens.Dimensions.rowContentHeight)
        } expandedContent: {
            AppExpandedPanel(
                eq: $localEQSettings,
                boost: boost,
                onBoostChange: onBoostChange,
                userPresets: userPresets,
                onEQChange: onEQChange,
                onUserPresetSelected: onUserPresetSelected,
                onSavePreset: onSavePreset,
                onDeleteUserPreset: onDeleteUserPreset,
                onRenameUserPreset: onRenameUserPreset,
                effectsIdentifier: AudioApp.alertSourceIdentifier,
                effectsOwnerName: "Alert Sounds"
            ) { width in
                DevicePicker(
                    devices: devices,
                    deviceIconOverrides: deviceIconOverrides,
                    selectedDeviceUID: deviceVolumeMonitor.systemDeviceUID ?? "",
                    selectedDeviceUIDs: [],
                    isFollowingDefault: deviceVolumeMonitor.isSystemFollowingDefault,
                    defaultDeviceUID: deviceVolumeMonitor.defaultDeviceUID,
                    mode: .single,
                    onModeChange: { _ in },
                    onDeviceSelected: { uid in
                        if let device = devices.first(where: { $0.uid == uid }) {
                            deviceVolumeMonitor.setSystemDeviceExplicit(device.id)
                        }
                    },
                    onDevicesSelected: { _ in },
                    onSelectFollowDefault: { deviceVolumeMonitor.setSystemFollowDefault() },
                    showModeToggle: false,
                    triggerWidth: width
                )
                .help("Where alert sounds play")
            }
        }
        .onChange(of: eqSettings) { _, newValue in
            localEQSettings = newValue
        }
        .task { controller.refresh() }
    }
}

/// The Alert Sounds icon: a system-app style tile with a bell, so it sits in the icon column
/// like the apps (popup row and edit row).
struct AlertSoundsTile: View {
    /// App icons keep Apple's icon-grid margin (the visible tile is 824/1024 of the canvas), so a
    /// full-bleed 28 pt tile looked bigger than the apps next to it. Same tile size and corner here.
    private static let side = DesignTokens.Dimensions.rowIconSlot * 824 / 1024

    var body: some View {
        RoundedRectangle(cornerRadius: Self.side * 0.225, style: .continuous)
            .fill(LinearGradient(colors: [Color(white: 0.62), Color(white: 0.42)], startPoint: .top, endPoint: .bottom))
            .overlay {
                Image(systemName: "bell.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.white)
            }
            .frame(width: Self.side, height: Self.side)
            .frame(width: DesignTokens.Dimensions.rowIconSlot, height: DesignTokens.Dimensions.rowIconSlot)
    }
}

// FineTune/Views/Rows/AppRowControls.swift
import SwiftUI

/// Shared controls for app rows: mute button, volume slider, percentage and the settings button.
/// Used by both AppRow (active apps) and InactiveAppRow (pinned inactive apps).
struct AppRowControls: View {
    let volume: Float
    let isMuted: Bool
    let isEQExpanded: Bool
    let onVolumeChange: (Float) -> Void
    let onMuteChange: (Bool) -> Void
    let onEQToggle: () -> Void
    var isRowFocused: Bool = false

    @State private var dragOverrideValue: Double?
    @State private var isDraggingSlider = false

    private var sliderValue: Double {
        dragOverrideValue ?? VolumeMapping.gainToSlider(volume)
    }

    private var sliderBinding: Binding<Double> {
        Binding(
            get: { sliderValue },
            set: { newValue in
                dragOverrideValue = newValue
                let gain = VolumeMapping.sliderToGain(newValue)
                onVolumeChange(gain)
                if isMuted {
                    onMuteChange(false)
                }
            }
        )
    }

    /// The displayed percentage value, matching EditablePercentage's formula.
    private var displayedPercentage: Int { Int(round(sliderValue * 100)) }

    /// Show muted icon when muted OR displayed volume is 0%.
    /// Uses percentage threshold (not exact sliderValue == 0) because the x² volume
    /// mapping round-trip can leave sliderValue at tiny non-zero values (e.g. 0.003)
    /// that display as "0%" but fail exact Double equality.
    private var showMutedIcon: Bool { isMuted || displayedPercentage == 0 }

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            // Mute button
            MuteButton(isMuted: showMutedIcon, levelFraction: sliderValue) {
                if showMutedIcon {
                    if displayedPercentage == 0 {
                        onVolumeChange(1.0)
                    }
                    onMuteChange(false)
                } else {
                    onMuteChange(true)
                }
            }

            // Volume slider
            LiquidGlassSlider(
                value: sliderBinding,
                showUnityMarker: false,
                onEditingChanged: { editing in
                    isDraggingSlider = editing
                    if !editing {
                        dragOverrideValue = nil
                    }
                }
            )
            .frame(width: DesignTokens.Dimensions.rowSliderWidth)
            .opacity(showMutedIcon ? 0.5 : 1.0)
            .scrollWheelStep(sliderBinding, in: 0.0...1.0)
            .onChange(of: volume) { _, newVolume in
                // Scroll-wheel changes never end an editing session, so drop an override
                // that an outside change (keys, hotkeys, URL) has made stale.
                if !isDraggingSlider, let override = dragOverrideValue,
                   VolumeMapping.isOverrideStale(override: override, gain: newVolume) {
                    dragOverrideValue = nil
                }
            }

            // Editable volume percentage (shows slider position, not raw gain)
            EditablePercentage(
                percentage: Binding(
                    get: {
                        Int(round(sliderValue * 100))
                    },
                    set: { newPercentage in
                        let typed = VolumeMapping.typedPercentage(newPercentage, isMuted: isMuted)
                        onVolumeChange(typed.gain)
                        if typed.unmute { onMuteChange(false) }
                    }
                ),
                range: 0...100,
                isRowFocused: isRowFocused
            )

            // The one trailing slot: opens the panel (Output, EQ).
            HStack(spacing: 0) {
                EQToggleButton(isExpanded: isEQExpanded, action: onEQToggle)
                    .rowTrailingSlot()
            }
        }
        .fixedSize()
    }
}

/// The equalizer button of a row: the sliders icon that turns into a close mark while the panel is open.
struct EQToggleButton: View {
    let isExpanded: Bool
    /// Accent tint while the effects behind the panel are on.
    var isActive = false
    let action: () -> Void

    @State private var isHovered = false

    private var color: Color {
        if isExpanded {
            return DesignTokens.Colors.interactiveActive
        } else if isActive {
            return DesignTokens.Colors.accentPrimary
        } else if isHovered {
            return DesignTokens.Colors.interactiveHover
        } else {
            return DesignTokens.Colors.interactiveDefault
        }
    }

    var body: some View {
        Button(action: action) {
            ZStack {
                Image(systemName: "slider.vertical.3")
                    .opacity(isExpanded ? 0 : 1)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))

                Image(systemName: "xmark")
                    .opacity(isExpanded ? 1 : 0)
                    .rotationEffect(.degrees(isExpanded ? 0 : -90))
            }
            .font(.system(size: 12))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(color)
            .frame(width: DesignTokens.Dimensions.rowTrailingSlot, height: DesignTokens.Dimensions.rowTrailingSlot)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .rowButtonHover(width: DesignTokens.Dimensions.rowTrailingSlot, height: DesignTokens.Dimensions.rowTrailingSlot)
        .accessibilityLabel(isExpanded ? "Close Equalizer" : "Equalizer")
        .onHover { isHovered = $0 }
        .help(isExpanded ? "Close Equalizer" : "Equalizer")
        .animation(.spring(response: 0.3, dampingFraction: 0.75), value: isExpanded)
        .animation(DesignTokens.Animation.hover, value: isHovered)
    }
}

/// The routing picker of an app's expanded panel (incl. groups), as the old trailing picker.
struct AppOutputPicker: View {
    let devices: [AudioDevice]
    var deviceIconOverrides: [String: String] = [:]
    let selectedDeviceUID: String
    let selectedDeviceUIDs: Set<String>
    let isFollowingDefault: Bool
    let defaultDeviceUID: String?
    let deviceSelectionMode: DeviceSelectionMode
    let onDeviceSelected: (String) -> Void
    let onDevicesSelected: (Set<String>) -> Void
    let onDeviceModeChange: (DeviceSelectionMode) -> Void
    let onSelectFollowDefault: () -> Void
    var triggerWidth: CGFloat = 105

    var body: some View {
        DevicePicker(
            devices: devices,
            deviceIconOverrides: deviceIconOverrides,
            selectedDeviceUID: selectedDeviceUID,
            selectedDeviceUIDs: selectedDeviceUIDs,
            isFollowingDefault: isFollowingDefault,
            defaultDeviceUID: defaultDeviceUID,
            mode: deviceSelectionMode,
            onModeChange: onDeviceModeChange,
            onDeviceSelected: onDeviceSelected,
            onDevicesSelected: onDevicesSelected,
            onSelectFollowDefault: onSelectFollowDefault,
            showModeToggle: true,
            triggerWidth: triggerWidth
        )
    }
}

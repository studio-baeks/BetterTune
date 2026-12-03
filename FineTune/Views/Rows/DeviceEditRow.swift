// FineTune/Views/Rows/DeviceEditRow.swift
import SwiftUI
import AppKit

/// Priority-edit-mode row with drag handle, icon+name,
/// DEFAULT badge, hide toggle, and an info/close button that expands the
/// Device Inspector pane. Icon opens the icon picker; name+badge is the
/// tap region for expand — siblings keep their own gestures.
struct DeviceEditRow<ExpandedContent: View>: View {
    let device: AudioDevice
    var iconOverrideSymbol: String? = nil
    let isDefault: Bool
    /// The device plays as a member of the active output group (light accent badge, as in the popup).
    var isGroupMember: Bool = false
    let isInputDevice: Bool
    let isExpanded: Bool
    let isHidden: Bool
    let onToggleExpand: () -> Void
    let onToggleHidden: () -> Void
    var onIconSelect: ((String?) -> Void)? = nil
    /// Output group rows reuse this row: the group's SF Symbol replaces the device glyph (no
    /// picker), `caption` lists the members, and the info slot opens the group's info sheet.
    var groupSymbol: String? = nil
    var caption: String? = nil
    /// [speaker][slider][%] of the device or group, before the two slots.
    var volume: AnyView? = nil
    /// Live reorder: pointer travel of a drag that starts on the row header.
    var onDrag: ((ReorderDragEvent) -> Void)? = nil
    @ViewBuilder let expandedContent: () -> ExpandedContent

    @State private var isInfoButtonHovered = false
    @State private var showingIconPicker = false
    @State private var isIconHovered = false
    @State private var isDragging = false

    private var displayIcon: NSImage? {
        DeviceIconResolver.displayIcon(
            overrideSymbol: iconOverrideSymbol,
            automatic: device.icon,
            deviceName: device.name
        )
    }

    var body: some View {
        ExpandableGlassRow(isExpanded: isExpanded) {
            headerRow
                .opacity(isHidden ? 0.5 : 1.0)
                .animation(.easeOut(duration: 0.2), value: isHidden)
        } expandedContent: {
            expandedContent()
        }
    }

    private var infoButtonColor: Color {
        if isExpanded {
            return DesignTokens.Colors.interactiveActive
        } else if isInfoButtonHovered {
            return DesignTokens.Colors.interactiveHover
        } else {
            return DesignTokens.Colors.interactiveDefault
        }
    }

    private var headerRow: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            // Only handle, icon and name start a reorder; the volume controls keep their own drags.
            HStack(spacing: DesignTokens.Spacing.sm) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(DesignTokens.Colors.textTertiary)
                .frame(width: DesignTokens.Dimensions.editHandleWidth)
                .frame(height: DesignTokens.Dimensions.rowIconSlot)
                .contentShape(Rectangle())
                .pointerStyle(isDragging ? .grabActive : .grabIdle)

            iconButton

            HStack(spacing: DesignTokens.Spacing.sm) {
                nameBlock

                Spacer()
            }
            .contentShape(Rectangle())
            .onTapGesture { onToggleExpand() }
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(isExpanded ? "Collapse device details" : "Expand device details")
            }
            .contentShape(Rectangle())
            // Global space, so the reading does not shift while the row itself moves.
            .simultaneousGesture(
                DragGesture(minimumDistance: 4, coordinateSpace: .global)
                    .onChanged { isDragging = true; onDrag?(.changed($0.translation.height)) }
                    .onEnded { isDragging = false; onDrag?(.ended($0.translation.height)) }
            )

            volume

            hideToggleButton
                .frame(width: DesignTokens.Dimensions.editSlot, height: DesignTokens.Dimensions.editSlot)

            infoButton
                .frame(width: DesignTokens.Dimensions.editSlot, height: DesignTokens.Dimensions.editSlot)
        }
        .frame(height: DesignTokens.Dimensions.rowContentHeight)
    }

    @ViewBuilder
    private var nameBlock: some View {
        if let caption {
            VStack(alignment: .leading, spacing: 1) {
                Text(device.name)
                    .font(DesignTokens.Typography.rowName)
                    .lineLimit(1)
                Text(caption)
                    .font(DesignTokens.Typography.rowSubtitle)
                    .foregroundStyle(DesignTokens.Colors.textTertiary)
                    .lineLimit(1)
            }
        } else {
            Text(device.name)
                .font(DesignTokens.Typography.rowName)
                .lineLimit(1)
                .help(device.uid)
        }
    }

    @ViewBuilder
    private var iconButton: some View {
        if let groupSymbol {
            // The same badge as the popup rows, so editing does not change the icons.
            DeviceBadge(icon: nil, isSelected: isDefault, fallbackSymbol: groupSymbol)
                .rowIconSlot()
        } else {
            deviceIconButton
        }
    }

    private var deviceIconButton: some View {
        Button {
            showingIconPicker = true
        } label: {
            DeviceBadge(icon: displayIcon, isSelected: isDefault,
                        fallbackSymbol: isInputDevice ? "mic" : "speaker.wave.2.fill",
                        isGroupMember: isGroupMember)
            .rowIconSlot()
            .overlay(alignment: .bottomTrailing) {
                if isIconHovered {
                    Image(systemName: "pencil.circle.fill")
                        .font(.system(size: 9))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(Color.white, DesignTokens.Colors.accentPrimary)
                        .offset(x: 3, y: 3)
                }
            }
        }
        .buttonStyle(.plain)
        .onHover { isIconHovered = $0 }
        .animation(DesignTokens.Animation.hover, value: isIconHovered)
        .help("Change icon")
        .accessibilityLabel("Change icon")
        .popover(isPresented: $showingIconPicker, arrowEdge: .bottom) {
            DeviceIconPicker(
                device: device,
                isInputDevice: isInputDevice,
                currentOverride: iconOverrideSymbol,
                onSelect: { symbol in onIconSelect?(symbol) }
            )
        }
    }

    /// Eye / eye-slash toggle, the same for devices and groups. The output in use can be hidden
    /// too: the popup keeps showing it while it is in use (blue badge) and drops it afterwards.
    private var hideToggleButton: some View {
        Button {
            onToggleHidden()
        } label: {
            Image(systemName: isHidden ? "eye.slash" : "eye")
                .font(.system(size: 11))
                .foregroundStyle(isHidden ? DesignTokens.Colors.mutedIndicator : DesignTokens.Colors.textTertiary)
                .contentTransition(.symbolEffect(.replace))
                .frame(
                    minWidth: DesignTokens.Dimensions.minTouchTarget,
                    minHeight: DesignTokens.Dimensions.minTouchTarget
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isHidden ? "Show in main view"
              : (isDefault ? "Hide from main view when not in use" : "Hide from main view"))
        .accessibilityLabel(isHidden ? "Show in main view" : "Hide from main view")
    }

    private var infoButton: some View {
        Button {
            onToggleExpand()
        } label: {
            ZStack {
                Image(systemName: "info.circle")
                    .opacity(isExpanded ? 0 : 1)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))

                Image(systemName: "xmark")
                    .opacity(isExpanded ? 1 : 0)
                    .rotationEffect(.degrees(isExpanded ? 0 : -90))
            }
            .font(.system(size: 12))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(infoButtonColor)
            .frame(
                minWidth: DesignTokens.Dimensions.minTouchTarget,
                minHeight: DesignTokens.Dimensions.minTouchTarget
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isInfoButtonHovered = $0 }
        .help(isExpanded ? "Close device inspector" : "Device inspector")
        .accessibilityLabel(isExpanded ? "Close device inspector" : "Open device inspector")
        .animation(.spring(response: 0.3, dampingFraction: 0.75), value: isExpanded)
        .animation(DesignTokens.Animation.hover, value: isInfoButtonHovered)
    }
}

// MARK: - Previews

#Preview("DeviceEditRow Tap Carveout") {
    DeviceEditRowTapCarveoutPreview()
}

struct DeviceEditRowTapCarveoutPreview: View {
    @State private var lastEvent: String = "Tap anywhere to test"
    @State private var expandedUID: String?

    var body: some View {
        PreviewContainer {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
                Text(lastEvent)
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)

                DeviceEditRow(
                    device: MockData.sampleDevices[0],
                    isDefault: true,
                    isInputDevice: false,
                    isExpanded: expandedUID == MockData.sampleDevices[0].uid,
                    isHidden: false,
                    onToggleExpand: {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                            let uid = MockData.sampleDevices[0].uid
                            expandedUID = (expandedUID == uid) ? nil : uid
                            lastEvent = "Toggled expand → \(expandedUID ?? "nil")"
                        }
                    },
                    onToggleHidden: {
                        lastEvent = "Toggle hidden"
                    },
                    expandedContent: {
                        Text("Expanded detail content here")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(DesignTokens.Colors.textTertiary)
                            .padding(.vertical, DesignTokens.Spacing.xs)
                    }
                )
            }
        }
    }
}

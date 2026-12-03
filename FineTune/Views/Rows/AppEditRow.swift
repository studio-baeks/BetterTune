// FineTune/Views/Rows/AppEditRow.swift
import SwiftUI

/// Shared eye button of the Sounds edit rows (apps and the alert row): same look and help texts
/// as the device rows' eye.
struct HideEyeButton: View {
    let isHidden: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: isHidden ? "eye.slash" : "eye")
                .font(.system(size: 11))
                .foregroundStyle(isHidden
                    ? DesignTokens.Colors.mutedIndicator
                    : (isHovered ? DesignTokens.Colors.interactiveHover : DesignTokens.Colors.textTertiary))
                .contentTransition(.symbolEffect(.replace))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(isHidden ? "Show in main view" : "Hide from main view")
        .accessibilityLabel(isHidden ? "Show in main view" : "Hide from main view")
        .frame(width: DesignTokens.Dimensions.editSlot, height: DesignTokens.Dimensions.editSlot)
    }
}

/// The drag handle of an edit row.
private struct EditHandle: View {
    let isDragging: Bool

    var body: some View {
        Image(systemName: "line.3.horizontal")
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(DesignTokens.Colors.textTertiary)
            .frame(width: DesignTokens.Dimensions.editHandleWidth)
            .frame(height: DesignTokens.Dimensions.rowIconSlot)
            .contentShape(Rectangle())
            .pointerStyle(isDragging ? .grabActive : .grabIdle)
    }
}

private extension View {
    /// Live reorder: pointer travel of a drag on the row (same gesture as the device rows). The
    /// pointer position (global) goes along so the popup can tell when it has left the section.
    func reorderGesture(isDragging: Binding<Bool>, onDrag: ((ReorderDragEvent, CGPoint) -> Void)?) -> some View {
        simultaneousGesture(
            DragGesture(minimumDistance: 4, coordinateSpace: .global)
                .onChanged { isDragging.wrappedValue = true; onDrag?(.changed($0.translation.height), $0.location) }
                .onEnded { isDragging.wrappedValue = false; onDrag?(.ended($0.translation.height), $0.location) }
        )
    }
}

/// App row of the Sounds list in edit mode: [handle][icon][name][pin][eye].
/// Dragging it reorders the list and pins the app; dragging it into Direct stops BetterTune
/// from tapping it. Hide only takes it out of the normal popup.
struct AppEditRow: View {
    let icon: NSImage
    let name: String
    let isPinned: Bool
    var boost: BoostLevel = .x1
    var isHidden: Bool = false
    /// The app's volume: [speaker][slider][%] before the slots.
    var volume: AnyView? = nil
    let onTogglePin: () -> Void
    let onToggleHidden: () -> Void
    var onDrag: ((ReorderDragEvent, CGPoint) -> Void)? = nil

    @State private var isDragging = false

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            // Only this part starts a reorder; the volume controls keep their own drags.
            HStack(spacing: DesignTokens.Spacing.sm) {
                EditHandle(isDragging: isDragging)

                Image(nsImage: icon)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: DesignTokens.Dimensions.rowIconSlot, height: DesignTokens.Dimensions.rowIconSlot)
                    .boostBadge(boost, pinned: isPinned)
                    .rowIconSlot()

                Text(name)
                    .font(DesignTokens.Typography.rowName)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
            }
            .contentShape(Rectangle())
            .reorderGesture(isDragging: $isDragging, onDrag: onDrag)

            volume

            EditPinButton(isPinned: isPinned, action: onTogglePin)

            HideEyeButton(isHidden: isHidden, action: onToggleHidden)
        }
        .frame(height: DesignTokens.Dimensions.rowContentHeight)
        .hoverableRow()
        .opacity(isHidden ? 0.5 : 1)
        .contentShape(Rectangle())
    }
}

/// The pin toggle of an edit row (Sounds and Direct), one slot wide.
struct EditPinButton: View {
    let isPinned: Bool
    let action: () -> Void
    @State private var isPinHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: isPinned ? "pin.fill" : "pin")
                .font(.system(size: 12))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(pinColor)
                .contentShape(Rectangle())
                .scaleEffect(isPinHovered ? 1.1 : 1.0)
        }
        .buttonStyle(.plain)
        .onHover { isPinHovered = $0 }
        .help(isPinned ? "Unpin app" : "Pin app")
        .animation(DesignTokens.Animation.quick, value: isPinHovered)
        .frame(width: DesignTokens.Dimensions.editSlot, height: DesignTokens.Dimensions.editSlot)
    }

    private var pinColor: Color {
        if isPinned {
            return isPinHovered ? DesignTokens.Colors.accentPrimary.opacity(0.8) : DesignTokens.Colors.accentPrimary
        } else {
            return isPinHovered ? DesignTokens.Colors.interactiveHover : DesignTokens.Colors.interactiveDefault
        }
    }
}

/// Direct app in edit mode: [handle][icon][name][pin][eye], the same columns as the Sounds
/// edit rows (no meter in edit mode, as there). No volume: a direct app is untouched. Dragging the handle part reorders Direct and pins the app; dragging it into Sounds
/// returns it. The row follows the pointer while dragged.
struct DirectEditRow: View {
    let icon: NSImage
    let name: String
    var isPinned: Bool = false
    var onTogglePin: () -> Void = {}
    var onToggleHidden: () -> Void = {}
    var onDrag: ((ReorderDragEvent, CGPoint) -> Void)? = nil

    @State private var isDragging = false

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                EditHandle(isDragging: isDragging)

                Image(nsImage: icon)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: DesignTokens.Dimensions.rowIconSlot, height: DesignTokens.Dimensions.rowIconSlot)
                    .boostBadge(.x1, pinned: isPinned)
                    .rowIconSlot()

                Text(name)
                    .font(DesignTokens.Typography.rowName)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
            }
            .contentShape(Rectangle())
            .reorderGesture(isDragging: $isDragging, onDrag: onDrag)

            EditPinButton(isPinned: isPinned, action: onTogglePin)
            HideEyeButton(isHidden: false, action: onToggleHidden)
        }
        .frame(height: DesignTokens.Dimensions.rowContentHeight)
        .hoverableRow()
        .contentShape(Rectangle())
    }
}

/// The alert-volume row of the Sounds list in edit mode: [handle][bell][name][volume][ ][eye]. It is
/// not an app, so it has no pin and cannot go to Direct; it can be dragged within Sounds.
struct AlertEditRow: View {
    let controller: AlertVolumeController
    let isVisible: Bool
    let onToggleVisible: () -> Void
    var onDrag: ((ReorderDragEvent, CGPoint) -> Void)? = nil

    @State private var isDragging = false

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                EditHandle(isDragging: isDragging)

                AlertSoundsTile()
                    .rowIconSlot()

                Text("Alert Volume")
                    .font(DesignTokens.Typography.rowName)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(Rectangle())
            .reorderGesture(isDragging: $isDragging, onDrag: onDrag)

            AlertEditVolume(controller: controller)

            DisabledPinMark(isPinned: true, help: "Alert sounds are always listed")
            HideEyeButton(isHidden: !isVisible, action: onToggleVisible)
        }
        .frame(height: DesignTokens.Dimensions.rowContentHeight)
        .hoverableRow()
        .opacity(isVisible ? 1 : 0.5)
        .contentShape(Rectangle())
    }
}

/// A pin column that shows the pin state but is not a button: the alert row (listed whether or
/// not an alert plays, so pinned by nature) and hidden rows. Looks like EditPinButton, dimmed
/// like a disabled control unless its row is dimmed already.
struct DisabledPinMark: View {
    let isPinned: Bool
    let help: LocalizedStringKey
    var dimmed = true

    var body: some View {
        EditRowSlot {
            Image(systemName: isPinned ? "pin.fill" : "pin")
                .font(.system(size: 12))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(isPinned ? DesignTokens.Colors.accentPrimary : DesignTokens.Colors.interactiveDefault)
                .opacity(dimmed ? 0.5 : 1)
        }
        .help(help)
        .accessibilityLabel(isPinned ? "Pinned" : "Not pinned")
    }
}

/// The alert volume of an edit row (the visible row and the hidden one), through its controller.
struct AlertEditVolume: View {
    let controller: AlertVolumeController

    var body: some View {
        EditVolumeControls(
            fraction: controller.level,
            isMuted: controller.isMuted,
            onFraction: { controller.setLevel($0) },
            setMuted: { controller.setMuted($0) }
        )
        // A hidden row never appeared in the normal list, so nothing has read the system value yet.
        .task { controller.refresh() }
    }
}

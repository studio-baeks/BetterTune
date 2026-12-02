// FineTune/Views/Rows/AppEditRow.swift
import SwiftUI

/// Shared eye button of the Sounds edit rows (apps and the alert row): same look and help texts
/// as the device rows' eye.
private struct HideEyeButton: View {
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
    let onTogglePin: () -> Void
    let onToggleHidden: () -> Void
    var onDrag: ((ReorderDragEvent, CGPoint) -> Void)? = nil

    @State private var isPinHovered = false
    @State private var isDragging = false

    var body: some View {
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

            Button(action: onTogglePin) {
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

            HideEyeButton(isHidden: isHidden, action: onToggleHidden)
        }
        .frame(height: DesignTokens.Dimensions.rowContentHeight)
        .hoverableRow()
        .opacity(isHidden ? 0.5 : 1)
        .contentShape(Rectangle())
        .reorderGesture(isDragging: $isDragging, onDrag: onDrag)
    }

    private var pinColor: Color {
        if isPinned {
            return isPinHovered ? DesignTokens.Colors.accentPrimary.opacity(0.8) : DesignTokens.Colors.accentPrimary
        } else {
            return isPinHovered ? DesignTokens.Colors.interactiveHover : DesignTokens.Colors.interactiveDefault
        }
    }
}

/// Direct app in edit mode: [handle][icon][name]. Dragging it into Sounds returns it; the row
/// follows the pointer while dragged (it never reorders, Direct is alphabetical).
struct DirectEditRow: View {
    let icon: NSImage
    let name: String
    /// Vertical pointer travel of the drag in progress (nil when idle).
    var dragOffset: CGFloat? = nil
    var onDrag: ((ReorderDragEvent, CGPoint) -> Void)? = nil

    @State private var isDragging = false

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            EditHandle(isDragging: isDragging)

            Image(nsImage: icon)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: DesignTokens.Dimensions.rowIconSlot, height: DesignTokens.Dimensions.rowIconSlot)
                .rowIconSlot()

            Text(name)
                .font(DesignTokens.Typography.rowName)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .foregroundStyle(DesignTokens.Colors.textPrimary)
        }
        .frame(height: DesignTokens.Dimensions.rowContentHeight)
        .hoverableRow()
        .contentShape(Rectangle())
        .reorderGesture(isDragging: $isDragging, onDrag: onDrag)
        .offset(y: dragOffset ?? 0)
        .zIndex(dragOffset == nil ? 0 : 1)
    }
}

/// The alert-volume row of the Sounds list in edit mode: [handle][bell][name][ ][eye]. It is
/// not an app, so it has no pin and cannot go to Direct; it can be dragged within Sounds.
struct AlertEditRow: View {
    let isVisible: Bool
    let onToggleVisible: () -> Void
    var onDrag: ((ReorderDragEvent, CGPoint) -> Void)? = nil

    @State private var isDragging = false

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            EditHandle(isDragging: isDragging)

            AlertSoundsTile()
                .rowIconSlot()

            Text("Alert Volume")
                .font(DesignTokens.Typography.rowName)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)

            EditRowSlot { EmptyView() }
            HideEyeButton(isHidden: !isVisible, action: onToggleVisible)
        }
        .frame(height: DesignTokens.Dimensions.rowContentHeight)
        .hoverableRow()
        .opacity(isVisible ? 1 : 0.5)
        .contentShape(Rectangle())
        .reorderGesture(isDragging: $isDragging, onDrag: onDrag)
    }
}

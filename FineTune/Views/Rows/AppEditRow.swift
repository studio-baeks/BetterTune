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

/// The drag handle of a Sounds edit row.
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
    /// Live reorder: pointer travel of a drag on the row (same gesture as the device rows).
    func reorderGesture(isDragging: Binding<Bool>, onDrag: ((ReorderDragEvent) -> Void)?) -> some View {
        simultaneousGesture(
            DragGesture(minimumDistance: 4, coordinateSpace: .global)
                .onChanged { isDragging.wrappedValue = true; onDrag?(.changed($0.translation.height)) }
                .onEnded { isDragging.wrappedValue = false; onDrag?(.ended($0.translation.height)) }
        )
    }
}

/// App row of the Sounds list in edit mode: [handle][icon][name][pin][eye][to Direct].
/// Dragging it reorders the list and pins the app. Hide only takes it out of the normal popup;
/// "Move to Direct" stops BetterTune from tapping it.
struct AppEditRow: View {
    let icon: NSImage
    let name: String
    let isPinned: Bool
    var boost: BoostLevel = .x1
    var isHidden: Bool = false
    let onTogglePin: () -> Void
    let onToggleHidden: () -> Void
    let onMoveToDirect: () -> Void
    var onDrag: ((ReorderDragEvent) -> Void)? = nil

    @State private var isPinHovered = false
    @State private var isDirectHovered = false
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

            Button(action: onMoveToDirect) {
                Image(systemName: "arrow.right.square")
                    .font(.system(size: 12))
                    .foregroundStyle(isDirectHovered ? DesignTokens.Colors.interactiveHover : DesignTokens.Colors.interactiveDefault)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isDirectHovered = $0 }
            .help("Move to Direct")
            .accessibilityLabel("Move to Direct")
            .frame(width: DesignTokens.Dimensions.editSlot, height: DesignTokens.Dimensions.editSlot)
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

/// Direct app in edit mode: [empty lead][icon][name][x]. The x returns it to Sounds.
struct DirectEditRow: View {
    let icon: NSImage
    let name: String
    let onRemove: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            EditRowLeadSpacer()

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

            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(isHovered ? DesignTokens.Colors.interactiveHover : DesignTokens.Colors.interactiveDefault)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHovered = $0 }
            .help("Remove from Direct")
            .accessibilityLabel("Remove from Direct")
            .frame(width: DesignTokens.Dimensions.editSlot, height: DesignTokens.Dimensions.editSlot)
        }
        .frame(height: DesignTokens.Dimensions.rowContentHeight)
        .hoverableRow()
        .contentShape(Rectangle())
    }
}

/// The alert-volume row of the Sounds list in edit mode: [handle][bell][name][ ][eye][ ]. It is
/// not an app, so it has no pin and no Direct; it can be dragged within Sounds.
struct AlertEditRow: View {
    let isVisible: Bool
    let onToggleVisible: () -> Void
    var onDrag: ((ReorderDragEvent) -> Void)? = nil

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
            EditRowSlot { EmptyView() }
        }
        .frame(height: DesignTokens.Dimensions.rowContentHeight)
        .hoverableRow()
        .opacity(isVisible ? 1 : 0.5)
        .contentShape(Rectangle())
        .reorderGesture(isDragging: $isDragging, onDrag: onDrag)
    }
}

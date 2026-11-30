// FineTune/Views/Rows/AppEditRow.swift
import SwiftUI

/// Simplified app row shown in edit mode: drag handle, icon, name, pin. Drag it to the other
/// section (or use the context menu) to move it between Apps and Direct.
/// Matches the glass row styling used by DeviceEditRow for visual consistency.
struct AppEditRow: View {
    let icon: NSImage
    let name: String
    let isIgnored: Bool
    let isPinned: Bool
    let persistenceID: String
    let onMove: () -> Void
    let onTogglePin: () -> Void

    @State private var isPinHovered = false

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(DesignTokens.Colors.textTertiary)
                .frame(width: 16)

            // App icon
            Image(nsImage: icon)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: DesignTokens.Dimensions.iconSize, height: DesignTokens.Dimensions.iconSize)
                .opacity(isIgnored ? 0.4 : 1.0)

            // App name
            Text(name)
                .font(DesignTokens.Typography.rowName)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .foregroundStyle(isIgnored ? DesignTokens.Colors.textSecondary : DesignTokens.Colors.textPrimary)

            // Pin toggle
            if !isIgnored {
                Button {
                    onTogglePin()
                } label: {
                    Image(systemName: isPinned ? "pin.fill" : "pin")
                        .font(.system(size: 12))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(pinColor)
                        .frame(
                            minWidth: DesignTokens.Dimensions.minTouchTarget,
                            minHeight: DesignTokens.Dimensions.minTouchTarget
                        )
                        .contentShape(Rectangle())
                        .scaleEffect(isPinHovered ? 1.1 : 1.0)
                }
                .buttonStyle(.plain)
                .onHover { isPinHovered = $0 }
                .help(isPinned ? "Unpin app" : "Pin app")
                .animation(DesignTokens.Animation.quick, value: isPinHovered)
            }
        }
        .frame(height: DesignTokens.Dimensions.rowContentHeight)
        .hoverableRow()
        .contentShape(Rectangle())
        .draggable(AppSectionDrop.payload(for: persistenceID)) {
            Text(name)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 6))
        }
        .contextMenu {
            Button(isIgnored ? "Move to Apps" : "Move to Direct", action: onMove)
        }
    }

    private var pinColor: Color {
        if isPinned {
            return isPinHovered ? DesignTokens.Colors.accentPrimary.opacity(0.8) : DesignTokens.Colors.accentPrimary
        } else {
            return isPinHovered ? DesignTokens.Colors.interactiveHover : DesignTokens.Colors.interactiveDefault
        }
    }
}

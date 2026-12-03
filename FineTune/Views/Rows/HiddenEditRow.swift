// FineTune/Views/Rows/HiddenEditRow.swift
import SwiftUI

/// A hidden item at the bottom of its own section in edit mode (Devices, or Sounds):
/// [empty lead][icon][name (+ subtitle)][ ][eye.slash], dimmed. It has no drag handle and no
/// drag; the eye returns the item to its stored place.
struct HiddenEditRow<Icon: View>: View {
    let name: String
    var subtitle: String? = nil
    let onUnhide: () -> Void
    @ViewBuilder let icon: Icon

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            EditRowLeadSpacer()

            icon.rowIconSlot()

            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                    .font(DesignTokens.Typography.rowName)
                    .lineLimit(1)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                if let subtitle {
                    Text(subtitle)
                        .font(DesignTokens.Typography.rowSubtitle)
                        .foregroundStyle(DesignTokens.Colors.textTertiary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            EditRowSlot { EmptyView() }
            HideEyeButton(isHidden: true, action: onUnhide)
        }
        .frame(height: DesignTokens.Dimensions.rowContentHeight)
        .hoverableRow()
        .opacity(Self.dimOpacity)
    }

    /// Hidden rows read as set aside: dimmed, eye.slash instead of a handle.
    static var dimOpacity: Double { 0.5 }
}

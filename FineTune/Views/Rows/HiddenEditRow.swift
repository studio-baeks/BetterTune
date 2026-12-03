// FineTune/Views/Rows/HiddenEditRow.swift
import SwiftUI

/// A hidden item at the bottom of its own section in edit mode (Devices, or Sounds):
/// [empty lead][icon][name (+ subtitle)][ ][eye.slash], dimmed. It has no drag handle and no
/// drag; the eye returns the item to its stored place.
struct HiddenEditRow<Icon: View>: View {
    let name: String
    var subtitle: String? = nil
    /// [speaker][slider][%] of the item, dimmed with the row.
    var volume: AnyView? = nil
    /// Devices and groups keep the eye in the first slot (their second slot is the info button),
    /// apps in the second (their first slot is the pin), so the eye stays in its column.
    var eyeInFirstSlot = false
    /// Apps and the alert row: their pin state, shown but not a button while hidden. nil: no pin.
    var pinned: Bool? = nil
    var pinHelp: LocalizedStringKey = "Show the app to change its pin"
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

            volume

            if eyeInFirstSlot {
                HideEyeButton(isHidden: true, action: onUnhide)
                EditRowSlot { EmptyView() }
            } else {
                if let pinned {
                    DisabledPinMark(isPinned: pinned, help: pinHelp, dimmed: false)  // the row is dimmed already
                } else {
                    EditRowSlot { EmptyView() }
                }
                HideEyeButton(isHidden: true, action: onUnhide)
            }
        }
        .frame(height: DesignTokens.Dimensions.rowContentHeight)
        .hoverableRow()
        .opacity(Self.dimOpacity)
    }

    /// Hidden rows read as set aside: dimmed, eye.slash instead of a handle.
    static var dimOpacity: Double { 0.5 }
}

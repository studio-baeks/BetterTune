// FineTune/Views/Rows/DirectAppRow.swift
// BetterTune: compact row for an app BetterTune never taps (a "direct" app).
import SwiftUI

struct DirectAppRow: View {
    let icon: NSImage
    let name: String
    /// Short live state when known: "Playing", "Using input", or nil.
    let activity: String?
    var isPinned = false
    var isPopupVisible = true
    /// Live level of the app's listen-only meter; nil leaves the meter column idle (all bars off).
    var getLevel: (() -> Float)? = nil

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            // Same columns as the Sounds rows: the level meter (read through a listen-only tap, the
            // app's audio is untouched; idle when there is none), then the 28 pt icon.
            RowLevelMeter(isPopupVisible: isPopupVisible, getLevel: getLevel)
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

            Text(activity.map { "Direct · untouched · \($0)" } ?? "Direct · untouched")
                .font(DesignTokens.Typography.rowSubtitle)
                .foregroundStyle(DesignTokens.Colors.textTertiary)
                .lineLimit(1)
        }
        .frame(height: DesignTokens.Dimensions.rowContentHeight)
        .padding(.horizontal, DesignTokens.Spacing.sm)
        .padding(.vertical, 6)
        .help("Not processed by BetterTune — plays exactly as macOS sends it")
        .accessibilityElement(children: .combine)
    }
}

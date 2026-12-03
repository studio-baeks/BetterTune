// FineTune/Views/Rows/DirectAppRow.swift
// BetterTune: compact row for an app BetterTune never taps (a "direct" app).
import SwiftUI

struct DirectAppRow: View {
    let icon: NSImage
    let name: String
    /// Short live state when known: "Playing", "Using input", or nil.
    let activity: String?
    var isPinned = false

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            // Same columns as the Sounds rows: a dash where their level meter is (a Direct app is
            // never tapped, so it has no level), then the 28 pt icon.
            DirectMeterDash()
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

/// The meter column of a Direct row: as wide as a row's level meter, with a dash.
private struct DirectMeterDash: View {
    var body: some View {
        VUMeter(level: 0, isMuted: false)
            .hidden()
            .overlay {
                Text(verbatim: "–")
                    .font(DesignTokens.Typography.rowSubtitle)
                    .foregroundStyle(DesignTokens.Colors.textTertiary)
            }
            .padding(.trailing, 6)
            .accessibilityHidden(true)
    }
}

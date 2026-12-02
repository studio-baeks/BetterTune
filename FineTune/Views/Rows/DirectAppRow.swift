// FineTune/Views/Rows/DirectAppRow.swift
// BetterTune: compact row for an app BetterTune never taps (a "direct" app), and the eye toggle
// on the section title bars in edit mode.
import SwiftUI

struct DirectAppRow: View {
    let icon: NSImage
    let name: String
    /// Short live state when known: "Playing", "Using input", or nil.
    let activity: String?

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            // Same columns as the Sounds rows: the level-meter column stays empty (a direct app
            // is not tapped, so there is no level), then the 28 pt icon.
            VUMeter(level: 0, isMuted: false)
                .padding(.trailing, 6)
                .hidden()
            Image(nsImage: icon)
                .resizable()
                .aspectRatio(contentMode: .fit)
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

/// Eye / eye-slash on a section title bar: whether the section shows in the normal popup.
struct SectionVisibilityButton: View {
    let isVisible: Bool
    let sectionName: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: isVisible ? "eye" : "eye.slash")
                .font(.system(size: 11))
                .foregroundStyle(
                    isVisible
                        ? (isHovered ? DesignTokens.Colors.interactiveHover : DesignTokens.Colors.textTertiary)
                        : DesignTokens.Colors.mutedIndicator
                )
                .contentTransition(.symbolEffect(.replace))
                .frame(minWidth: DesignTokens.Dimensions.minTouchTarget, minHeight: DesignTokens.Dimensions.minTouchTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(isVisible ? "Hide \(sectionName) outside edit mode" : "Show \(sectionName) in the popup")
        .accessibilityLabel(isVisible ? "Hide \(sectionName) section" : "Show \(sectionName) section")
    }
}

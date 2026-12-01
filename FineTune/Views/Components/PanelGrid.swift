// FineTune/Views/Components/PanelGrid.swift
// Building blocks of the expanded panels (app, alert, device, group member). They follow
// FineTune's own EQ panel: one recessed card, small 0.7x switches, 11 pt picker text,
// FineTune's dropdown pickers, 12 pt between lines.
import SwiftUI

/// FineTune's recessed card: what the EQ panel sits in under an app row.
struct PanelCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) { content }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 10)
                    .fill(DesignTokens.Colors.recessedBackground)
            }
            .padding(.horizontal, 2)
            .padding(.top, DesignTokens.Spacing.xs)
            .padding(.bottom, DesignTokens.Spacing.xs)
    }
}

/// A switch with its label, like the EQ header's.
struct PanelSwitchLabel: View {
    let title: LocalizedStringKey
    @Binding var isOn: Bool

    var body: some View {
        HStack(spacing: 6) {
            Toggle("", isOn: $isOn)
                .toggleStyle(.switch)
                .scaleEffect(0.7)
                .labelsHidden()
            Text(title)
                .font(DesignTokens.Typography.pickerText)
                .foregroundStyle(.primary)
        }
    }
}

/// A secondary-coloured label, like "Preset".
struct PanelLabel: View {
    let text: LocalizedStringKey

    init(_ text: LocalizedStringKey) { self.text = text }

    var body: some View {
        Text(text)
            .font(DesignTokens.Typography.pickerText)
            .foregroundStyle(DesignTokens.Colors.textSecondary)
    }
}

/// One quiet line under a line of the panel.
struct PanelNote: View {
    let text: Text

    init(text: LocalizedStringKey) { self.text = Text(text) }
    init(verbatim: String) { self.text = Text(verbatim: verbatim) }

    var body: some View {
        text
            .font(DesignTokens.Typography.caption)
            .foregroundStyle(DesignTokens.Colors.textTertiary)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Volume boost as one round button that shows the boost chevrons (neutral at 1x, accent above):
/// a click goes to the next level, the context menu lists all four.
struct BoostButton: View {
    let level: BoostLevel
    let onChange: (BoostLevel) -> Void

    static let size: CGFloat = 26

    private var count: Int {
        switch level {
        case .x1, .x2: 1
        case .x3: 2
        case .x4: 3
        }
    }

    var body: some View {
        let boosted = level != .x1
        Button {
            onChange(level.next)
        } label: {
            VStack(spacing: 0.8) {
                ForEach(0..<count, id: \.self) { _ in
                    BoostChevronShape()
                        .stroke(boosted ? Color.white : DesignTokens.Colors.textPrimary,
                                style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                        .frame(width: 8, height: 4)
                }
            }
            .frame(width: Self.size, height: Self.size)
            .background(Circle().fill(boosted ? DesignTokens.Colors.accentPrimary
                                              : DesignTokens.Colors.textQuaternary.opacity(0.25)))
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            ForEach(BoostLevel.allCases, id: \.self) { option in
                Button(option.label) { onChange(option) }
            }
        }
        .help("Volume boost: \(level.label) (click for the next, right-click to pick)")
        .accessibilityLabel("Volume boost \(level.label)")
    }
}

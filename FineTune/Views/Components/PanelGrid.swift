// FineTune/Views/Components/PanelGrid.swift
// The grid every expanded panel (app, alert, device, group member) follows: one label
// column on the left, all controls starting at the same x, one height per line.
import SwiftUI

extension DesignTokens.Dimensions {
    /// Left inset of a panel: lines up with the icon column of the row above.
    static let panelInset: CGFloat = rowVUColumn + 14
    /// Width of the label column.
    static let panelLabelWidth: CGFloat = 62
    /// Width of the dropdown fields (Output, Correction, Preset).
    static let panelFieldWidth: CGFloat = 210
    /// Height of a one-line panel row.
    static let panelRowHeight: CGFloat = 24
}

/// One line of a panel: a quiet label, then the controls.
struct PanelRow<Content: View>: View {
    var label: String = ""
    var help: String?
    var alignment: VerticalAlignment = .center
    @ViewBuilder let content: Content

    var body: some View {
        HStack(alignment: alignment, spacing: DesignTokens.Spacing.sm) {
            Text(label)
                .font(DesignTokens.Typography.pickerText)
                .foregroundStyle(DesignTokens.Colors.textSecondary)
                .lineLimit(1)
                .frame(width: DesignTokens.Dimensions.panelLabelWidth,
                       height: DesignTokens.Dimensions.panelRowHeight, alignment: .leading)
            content
                .frame(maxWidth: .infinity, minHeight: DesignTokens.Dimensions.panelRowHeight, alignment: .leading)
        }
        .padding(.leading, DesignTokens.Dimensions.panelInset)
        .help(help ?? "")
    }
}

/// Hairline between two groups of lines, inset like the lines themselves.
struct PanelSeparator: View {
    var body: some View {
        Rectangle()
            .fill(DesignTokens.Colors.separator)
            .frame(height: 0.5)
            .padding(.leading, DesignTokens.Dimensions.panelInset)
            .padding(.vertical, DesignTokens.Spacing.sm)
    }
}

/// Small caption under a line, in the control column.
struct PanelNote: View {
    let text: String

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Color.clear.frame(width: DesignTokens.Dimensions.panelLabelWidth, height: 1)
            Text(text)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(DesignTokens.Colors.textTertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, DesignTokens.Dimensions.panelInset)
    }
}

/// The on/off switch of a panel line.
struct PanelSwitch: View {
    @Binding var isOn: Bool

    var body: some View {
        Toggle("", isOn: $isOn)
            .toggleStyle(.switch)
            .controlSize(.mini)
            .labelsHidden()
    }
}

/// 1x 2x 3x 4x segmented selector; the selected segment is filled.
struct BoostSelector: View {
    let level: BoostLevel
    let onChange: (BoostLevel) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(BoostLevel.allCases, id: \.self) { option in
                let isSelected = option == level
                Button { onChange(option) } label: {
                    Text(option.label)
                        .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? Color.white : DesignTokens.Colors.textSecondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background {
                            if isSelected {
                                RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                                    .fill(DesignTokens.Colors.accentPrimary)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(2)
        .frame(width: DesignTokens.Dimensions.panelFieldWidth, height: 24)
        .background { RoundedRectangle(cornerRadius: DesignTokens.Dimensions.buttonRadius).fill(.regularMaterial) }
        .overlay {
            RoundedRectangle(cornerRadius: DesignTokens.Dimensions.buttonRadius)
                .strokeBorder(DesignTokens.Colors.glassRowBorder, lineWidth: 0.5)
        }
        .animation(.snappy(duration: 0.18), value: level)
        .help("Volume boost")
        .accessibilityLabel("Volume boost")
    }
}

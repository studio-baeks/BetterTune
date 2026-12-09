// FineTune/Views/Components/PanelGrid.swift
// Building blocks of the expanded panels (app, alert, device, group member). They follow
// FineTune's own EQ panel: one recessed card, small 0.7x switches, 11 pt picker text,
// FineTune's dropdown pickers, 12 pt between lines.
import SwiftUI

/// FineTune's recessed card: what the EQ panel sits in under an app row.
extension DesignTokens.Dimensions {
    /// Width of the right-hand control of every panel row (output menu, boost buttons,
    /// preset menu + switch, correction menu), so their right block lines up.
    static let panelControlWidth: CGFloat = 150
    /// Height of the panel menus and boost buttons (the output menu with its 20 pt icon).
    static let panelControlHeight: CGFloat = 28
    /// Vertical rhythm of every expanded row, in one place so nothing drifts apart again.
    /// Padding on all four sides of an expanded row's card and of the recessed card inside it;
    /// also the gap between the header and the first card and between the last card and the footer.
    static let cardPadding: CGFloat = 10
    /// Gap between stacked cards (group member boxes, a member and its EQ panel).
    static let cardStackGap: CGFloat = 8
    /// Gap between two rows of the same group inside a panel card.
    static let panelRowGap: CGFloat = 8
    /// Gap between two groups of a panel card; the hairline sits in its middle.
    static let panelGroupGap: CGFloat = 18
    /// Extra left inset of the panel's left-column text (labels and notes) inside the card's
    /// padding, so the words sit a little off the rounded edge; the controls keep the padding.
    static let panelLabelInset: CGFloat = 4
}

/// Every menu inside a panel card (output, correction, preset) draws its trigger to this one
/// spec, so they cannot drift apart again. PanelCard hands it down through the environment.
enum PanelMenuStyle {
    static let font = Font.system(size: 12, weight: .medium)
    static let iconSize: CGFloat = 16
    static var height: CGFloat { DesignTokens.Dimensions.panelControlHeight }
}

private struct InPanelCardKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// True inside an expanded panel's card: menus use PanelMenuStyle.
    var isInPanelCard: Bool {
        get { self[InPanelCardKey.self] }
        set { self[InPanelCardKey.self] = newValue }
    }
}

/// Each top-level child is one group: rows inside it are `panelRowGap` apart, groups are
/// `panelGroupGap` apart with a hairline in the middle.
struct PanelCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Group(subviews: content) { subviews in
                ForEach(subviews.indices, id: \.self) { index in
                    if index > 0 { PanelGroupDivider() }
                    subviews[index]
                }
            }
        }
        .environment(\.isInPanelCard, true)
        .padding(DesignTokens.Dimensions.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 10)
                .fill(DesignTokens.Colors.recessedBackground)
        }
    }
}

/// The rows of one group of a panel card.
struct PanelGroup<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Dimensions.panelRowGap) { content }
    }
}

/// The gap between two groups, with a hairline in its middle.
struct PanelGroupDivider: View {
    var body: some View {
        Color.clear
            .frame(height: DesignTokens.Dimensions.panelGroupGap)
            .overlay { DesignTokens.Colors.separator.frame(height: 0.5) }
    }
}

/// A switch with its label, like the EQ header's.
struct PanelSwitchLabel: View {
    let title: LocalizedStringKey
    @Binding var isOn: Bool

    var body: some View {
        HStack(spacing: 6) {
            Toggle("", isOn: $isOn)
                .toggleStyle(.paperSwitch)
                .labelsHidden()
            Text(title)
                .font(DesignTokens.Typography.pickerText)
                .foregroundStyle(.primary)
        }
    }
}

/// A secondary-coloured label, like "Preset".
extension View {
    /// Every row of a panel is at least as tall as its menus, so the left labels keep one
    /// rhythm whatever sits at the right (a menu, the buttons, a switch or a slider).
    func panelRow() -> some View {
        frame(minHeight: DesignTokens.Dimensions.panelControlHeight)
    }
}

struct PanelLabel: View {
    let text: LocalizedStringKey

    init(_ text: LocalizedStringKey) { self.text = text }

    var body: some View {
        Text(text)
            .font(DesignTokens.Typography.pickerText)
            .foregroundStyle(DesignTokens.Colors.textSecondary)
            .padding(.leading, DesignTokens.Dimensions.panelLabelInset)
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
            .padding(.leading, DesignTokens.Dimensions.panelLabelInset)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The panel's Balance line: label at the left, slider, then the value ("Center", "L 20").
struct PanelBalanceRow: View {
    @Environment(\.locale) private var locale
    @Binding var value: Float
    var isEnabled = true

    private static func valueText(_ value: Float, _ locale: Locale) -> String {
        let percent = BalanceMapping.percent(for: value)
        if percent == 0 { return l10n("Center", locale) }
        return percent < 0 ? l10n("L \(-percent)", locale) : l10n("R \(percent)", locale)
    }

    var body: some View {
        let fraction = Binding<Double>(
            get: { BalanceMapping.fraction(for: value) },
            set: { value = BalanceMapping.value(forFraction: $0) })
        HStack(spacing: DesignTokens.Spacing.sm) {
            PanelLabel("Balance")
                .frame(width: 52, alignment: .leading)
            LiquidGlassSlider(value: fraction, showUnityMarker: true, bipolar: true)
                .onTapGesture(count: 2) { value = 0 }
                .disabled(!isEnabled)
                .opacity(isEnabled ? 1 : 0.4)
                .accessibilityLabel("Balance")
                .accessibilityValue(BalanceMapping.label(for: value, locale))
            Text(Self.valueText(value, locale))
                .font(DesignTokens.Typography.percentage)
                .foregroundStyle(DesignTokens.Colors.textSecondary)
                .frame(width: 48, alignment: .trailing)
        }
        .panelRow()
        .help("Double-click the slider to centre")
    }
}

/// Volume boost as four square buttons (1x to 4x), each as tall as the output menu next to it:
/// the selected one accent-filled, the others in the menu's neutral fill.
struct BoostSquares: View {
    let level: BoostLevel
    let height: CGFloat
    let onChange: (BoostLevel) -> Void

    var body: some View {
        let gap: CGFloat = 4
        let count = CGFloat(BoostLevel.allCases.count)
        let side = (DesignTokens.Dimensions.panelControlWidth - gap * (count - 1)) / count
        HStack(spacing: gap) {
            ForEach(BoostLevel.allCases, id: \.self) { option in
                let selected = option == level
                Button {
                    onChange(option)
                } label: {
                    Text(option.label)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(selected ? Color.white : DesignTokens.Colors.textPrimary)
                        .frame(width: side, height: height)
                        .background {
                            RoundedRectangle(cornerRadius: DesignTokens.Dimensions.buttonRadius)
                                .fill(selected ? AnyShapeStyle(DesignTokens.Colors.accentPrimary)
                                               : AnyShapeStyle(.regularMaterial))
                        }
                        .overlay {
                            if !selected {
                                RoundedRectangle(cornerRadius: DesignTokens.Dimensions.buttonRadius)
                                    .strokeBorder(DesignTokens.Colors.glassRowBorder, lineWidth: 0.5)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Volume boost \(option.label)")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }
}

/// Reports a view's height so a sibling can match it.
private struct PanelHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

extension View {
    /// Writes this view's height into `height` (used to size the boost squares to the menu).
    func reportHeight(_ height: Binding<CGFloat>) -> some View {
        background(GeometryReader { Color.clear.preference(key: PanelHeightKey.self, value: $0.size.height) })
            .onPreferenceChange(PanelHeightKey.self) { if $0 > 0 { height.wrappedValue = $0 } }
    }
}

// FineTune/Views/PopupTabBar.swift
// BetterTune: the four popup tabs (Output, Input, EQ, Metronome) as one segmented icon group.
import SwiftUI

enum PopupTab: Int, CaseIterable {
    case output, input, eq, metronome

    var symbol: String {
        switch self {
        case .output: "speaker.wave.2.fill"
        case .input: "mic.fill"
        case .eq: "slider.vertical.3"
        case .metronome: "metronome.fill"
        }
    }

    var title: String {
        switch self {
        case .output: "Output Devices"
        case .input: "Input Devices"
        case .eq: "Master EQ"
        case .metronome: "Metronome"
        }
    }

    var isDeviceTab: Bool { self == .output || self == .input }

    func next(reverse: Bool = false) -> PopupTab {
        let all = Self.allCases
        return all[(rawValue + (reverse ? all.count - 1 : 1)) % all.count]
    }
}

struct PopupTabBar: View {
    @Binding var selection: PopupTab
    var namespace: Namespace.ID
    let eqEnabled: Bool
    let metronomeRunning: Bool
    let metronomeBeat: Int?

    @State private var hovered: PopupTab?

    private let iconSize: CGFloat = 13
    private let buttonSize: CGFloat = 26

    var body: some View {
        HStack(spacing: 2) {
            ForEach(PopupTab.allCases, id: \.self) { tab in
                tabButton(tab)
            }
        }
        .padding(3)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Dimensions.buttonRadius + 3)
                .fill(DesignTokens.Colors.glassFill)
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Dimensions.buttonRadius + 3)
                        .strokeBorder(DesignTokens.Colors.glassRowBorder, lineWidth: 0.5)
                )
        )
    }

    private func isActive(_ tab: PopupTab) -> Bool {
        (tab == .eq && eqEnabled) || (tab == .metronome && metronomeRunning)
    }

    private func tint(_ tab: PopupTab) -> Color {
        if isActive(tab) { return DesignTokens.Colors.accentPrimary }
        return selection == tab || hovered == tab ? DesignTokens.Colors.textPrimary : DesignTokens.Colors.textTertiary
    }

    private func tabButton(_ tab: PopupTab) -> some View {
        Button {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.75)) { selection = tab }
        } label: {
            Image(systemName: tab.symbol)
                .font(.system(size: iconSize, weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .symbolEffect(.bounce, options: .nonRepeating, value: tab == .metronome && metronomeRunning ? metronomeBeat : nil)
                .foregroundStyle(tint(tab))
                .frame(width: buttonSize, height: buttonSize)
                .background {
                    if selection == tab {
                        RoundedRectangle(cornerRadius: DesignTokens.Dimensions.buttonRadius)
                            .fill(DesignTokens.Colors.glassFillStrong)
                            .matchedGeometryEffect(id: "popupTab", in: namespace)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 ? tab : (hovered == tab ? nil : hovered) }
        .help(tab.title)
        .accessibilityLabel(tab.title)
        .accessibilityAddTraits(selection == tab ? .isSelected : [])
    }
}

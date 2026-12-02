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

    func title(_ locale: Locale) -> String {
        switch self {
        case .output: l10n("Output Devices", locale)
        case .input: l10n("Input Devices", locale)
        case .eq: l10n("Master EQ", locale)
        case .metronome: l10n("Metronome", locale)
        }
    }

    var isDeviceTab: Bool { self == .output || self == .input }

    func next(reverse: Bool = false) -> PopupTab {
        let all = Self.allCases
        return all[(rawValue + (reverse ? all.count - 1 : 1)) % all.count]
    }
}

struct PopupTabBar: View {
    @Environment(\.locale) private var locale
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
            Group {
                if tab == .metronome {
                    // Slightly larger and raised so it balances the speaker and mic glyphs.
                    MetronomeGlyph(running: metronomeRunning, beat: metronomeBeat)
                        .frame(width: 13, height: 15)
                        .offset(y: -1)
                } else {
                    Image(systemName: tab.symbol)
                        .font(.system(size: tab == .eq ? iconSize + 1 : iconSize, weight: .medium))
                        .symbolRenderingMode(.hierarchical)
                        .offset(y: tab == .eq ? -0.5 : 0)
                }
            }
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
        .help(tab.title(locale))
        .accessibilityLabel(tab.title(locale))
        .accessibilityAddTraits(selection == tab ? .isSelected : [])
    }
}

/// Metronome tab icon drawn after SF Symbols' `metronome.fill` (rounded body, separate base,
/// arm cut into the body), narrower and lighter so it sits with the other tab icons. On every
/// beat the arm snaps to the other side, like GarageBand's count-in; at rest it leans left.
struct MetronomeGlyph: View {
    let running: Bool
    let beat: Int?

    @State private var swings = 0

    private var degrees: Double {
        guard running else { return -42 }
        return swings.isMultiple(of: 2) ? -28 : 28
    }

    var body: some View {
        let angle = degrees * .pi / 180
        Canvas { ctx, size in
            let w = size.width, h = size.height
            var body = Path()
            let apex = CGPoint(x: w * 0.5, y: h * 0.04)
            let left = CGPoint(x: w * 0.06, y: h * 0.70)
            let right = CGPoint(x: w * 0.94, y: h * 0.70)
            body.move(to: CGPoint(x: (apex.x + left.x) / 2, y: (apex.y + left.y) / 2))
            body.addArc(tangent1End: apex, tangent2End: right, radius: w * 0.12)
            body.addLine(to: right)
            body.addLine(to: left)
            body.closeSubpath()
            ctx.fill(body, with: .foreground)
            ctx.fill(Path(roundedRect: CGRect(x: 0, y: h * 0.78, width: w, height: h * 0.17), cornerRadius: h * 0.07), with: .foreground)

            let pivot = CGPoint(x: w * 0.5, y: h * 0.66)
            let length = h * 0.62
            var arm = Path()
            arm.move(to: pivot)
            arm.addLine(to: CGPoint(x: pivot.x + sin(angle) * length, y: pivot.y - cos(angle) * length))
            ctx.blendMode = .destinationOut
            ctx.stroke(arm, with: .foreground, style: StrokeStyle(lineWidth: w * 0.26, lineCap: .round))
            ctx.blendMode = .normal
            ctx.stroke(arm, with: .foreground, style: StrokeStyle(lineWidth: w * 0.11, lineCap: .round))
        }
        .onChange(of: beat) { _, _ in if running { swings &+= 1 } }
        .accessibilityHidden(true)
    }
}

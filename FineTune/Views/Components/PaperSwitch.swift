// FineTune/Views/Components/PaperSwitch.swift
// BetterTune: the on/off switch of the popup, drawn like Paper UI's Switch (studio-baeks
// design system, packages/paper-ui/src/atoms/Switch.css.ts) at its xs size: a round lifted
// thumb inset by the 2 pt rim, on a track 1.8× as long as it is tall.
import SwiftUI

extension ToggleStyle where Self == PaperSwitchStyle {
    static var paperSwitch: PaperSwitchStyle { PaperSwitchStyle() }
}

struct PaperSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        PaperSwitchBody(configuration: configuration)
    }
}

/// Paper UI markParts at box 16 (track = box + rim, thumb = box − rim), with a longer track
/// than Paper UI's 1.5× (that read too stubby next to macOS controls): 1.8×, close to a macOS
/// switch. Every switch in the app uses this one style.
enum PaperSwitchMetrics {
    static let rim: CGFloat = 2
    static let box: CGFloat = 16
    static var trackHeight: CGFloat { box + rim }
    static var trackWidth: CGFloat { (trackHeight * 1.8).rounded() }
    static var thumb: CGFloat { box - rim }
}

private struct PaperSwitchBody: View {
    let configuration: ToggleStyleConfiguration
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    var body: some View {
        let on = configuration.isOn
        Capsule()
            .fill(on ? AnyShapeStyle(DesignTokens.Colors.accentPrimary) : AnyShapeStyle(Color.primary.opacity(isHovered ? 0.24 : 0.18)))
            .overlay(alignment: on ? .trailing : .leading) {
                Circle()
                    .fill(Color.white)
                    .frame(width: PaperSwitchMetrics.thumb, height: PaperSwitchMetrics.thumb)
                    .shadow(color: .black.opacity(0.25), radius: 0.8, y: 0.5)
                    .shadow(color: .black.opacity(0.10), radius: 2, y: 1)
                    .padding(PaperSwitchMetrics.rim)
            }
            .frame(width: PaperSwitchMetrics.trackWidth, height: PaperSwitchMetrics.trackHeight)
            .opacity(isEnabled ? 1 : 0.45)
            .contentShape(Capsule())
            .onTapGesture {
                guard isEnabled else { return }
                withAnimation(.snappy(duration: 0.18)) { configuration.isOn.toggle() }
            }
            .onHover { isHovered = $0 }
            .animation(DesignTokens.Animation.hover, value: isHovered)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityValue(on ? Text("On") : Text("Off"))
            .accessibilityAction { configuration.isOn.toggle() }
    }
}

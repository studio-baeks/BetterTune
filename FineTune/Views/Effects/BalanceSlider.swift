// FineTune/Views/Effects/BalanceSlider.swift
// BetterTune: centred balance slider, -100 L ... 100 R, with a centre detent and
// double-click reset.
import SwiftUI

struct BalanceSlider: View {
    @Environment(\.locale) private var locale
    @Binding var value: Float
    var isEnabled: Bool = true

    private let trackHeight = DesignTokens.Dimensions.sliderTrackHeight
    private let thumb = DesignTokens.Dimensions.sliderThumbSize

    var body: some View {
        GeometryReader { proxy in
            let width = max(proxy.size.width - thumb, 1)
            let position = CGFloat(BalanceMapping.fraction(for: value)) * width + thumb / 2
            let centre = width / 2 + thumb / 2
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(DesignTokens.Colors.sliderTrack)
                    .frame(height: trackHeight)
                Capsule()
                    .fill(DesignTokens.Colors.sliderFill)
                    .frame(width: abs(position - centre), height: trackHeight)
                    .offset(x: min(position, centre))
                Rectangle()
                    .fill(DesignTokens.Colors.unityMarker)
                    .frame(width: 1, height: 8)
                    .offset(x: centre - 0.5)
                Circle()
                    .fill(DesignTokens.Colors.sliderThumb)
                    .overlay(Circle().strokeBorder(Color.black.opacity(0.15), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.2), radius: 1, y: 0.5)
                    .frame(width: thumb, height: thumb)
                    .offset(x: position - thumb / 2)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { drag in
                        let fraction = Double((drag.location.x - thumb / 2) / width)
                        let next = BalanceMapping.value(forFraction: fraction)
                        if next != value { value = next }
                    }
            )
            .onTapGesture(count: 2) { value = 0 }
        }
        .frame(height: 16)
        .opacity(isEnabled ? 1 : 0.4)
        .allowsHitTesting(isEnabled)
        .accessibilityElement()
        .accessibilityLabel("Balance")
        .accessibilityValue(BalanceMapping.label(for: value, locale))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: value = BalanceMapping.stepped(value, by: 1)
            case .decrement: value = BalanceMapping.stepped(value, by: -1)
            @unknown default: break
            }
        }
    }
}

/// "Balance  L ---o--- R  Center" row used by the app panel and the device inspector.
struct BalanceRow: View {
    @Environment(\.locale) private var locale
    @Binding var value: Float
    var isEnabled: Bool = true

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Text("Balance")
                .font(DesignTokens.Typography.pickerText)
                .foregroundStyle(DesignTokens.Colors.textSecondary)
                .frame(width: 52, alignment: .leading)
            Text("L")
                .font(DesignTokens.Typography.eqLabel)
                .foregroundStyle(DesignTokens.Colors.textTertiary)
            BalanceSlider(value: $value, isEnabled: isEnabled)
                .frame(maxWidth: 220)
            Text("R")
                .font(DesignTokens.Typography.eqLabel)
                .foregroundStyle(DesignTokens.Colors.textTertiary)
            Text(BalanceMapping.label(for: value, locale))
                .font(DesignTokens.Typography.percentage)
                .foregroundStyle(DesignTokens.Colors.textSecondary)
                .frame(width: 44, alignment: .trailing)
            Spacer(minLength: 0)
        }
        .help("Double-click the slider to centre")
    }
}

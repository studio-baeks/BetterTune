// FineTune/Views/Components/LiquidGlassSlider.swift
import SwiftUI

/// A slider using native SwiftUI Slider for Liquid Glass effect on macOS 26+
/// Styled to match the minimal track appearance of device sliders
struct LiquidGlassSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let showUnityMarker: Bool
    /// Snaps to whole steps of this size (a stepped slider such as boost).
    var step: Double?
    /// Number of evenly spaced stops drawn on the track.
    var detents = 0
    /// Fills from the middle of the track instead of from the left (balance).
    var bipolar = false
    let onEditingChanged: ((Bool) -> Void)?

    @State private var isEditing = false
    @State private var isHovered = false

    /// Show thumb only when hovering or dragging
    private var showThumb: Bool {
        isHovered || isEditing
    }

    init(
        value: Binding<Double>,
        in range: ClosedRange<Double> = 0...1,
        showUnityMarker: Bool = false,
        step: Double? = nil,
        detents: Int = 0,
        bipolar: Bool = false,
        onEditingChanged: ((Bool) -> Void)? = nil
    ) {
        self.step = step
        self.detents = detents
        self.bipolar = bipolar
        self._value = value
        self.range = range
        self.showUnityMarker = showUnityMarker
        self.onEditingChanged = onEditingChanged
    }

    private let trackHeight: CGFloat = 4

    private var normalizedValue: Double {
        (value - range.lowerBound) / (range.upperBound - range.lowerBound)
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                // Custom track overlay (always visible, hides native track)
                ZStack(alignment: .leading) {
                    // Track background
                    Capsule()
                        .fill(DesignTokens.Colors.sliderTrack)
                        .frame(height: trackHeight)

                    // Filled track
                    if bipolar {
                        let centre = geo.size.width / 2
                        let position = geo.size.width * normalizedValue
                        Capsule()
                            .fill(DesignTokens.Colors.accentPrimary)
                            .frame(width: abs(position - centre), height: trackHeight)
                            .offset(x: min(position, centre))
                    } else {
                        Capsule()
                            .fill(DesignTokens.Colors.accentPrimary)
                            .frame(width: max(trackHeight, geo.size.width * normalizedValue), height: trackHeight)
                    }

                    if detents > 1 {
                        ForEach(0..<detents, id: \.self) { stop in
                            Circle()
                                .fill(Double(stop) / Double(detents - 1) <= normalizedValue
                                      ? Color.white.opacity(0.85) : DesignTokens.Colors.unityMarker)
                                .frame(width: 3, height: 3)
                                .offset(x: (geo.size.width - 3) * Double(stop) / Double(detents - 1))
                        }
                    }
                }
                .frame(maxHeight: .infinity)
                .allowsHitTesting(false)

                // Unity marker at 50% (horizontally centered, vertically centered via frame)
                if showUnityMarker {
                    HStack {
                        Spacer()
                        Rectangle()
                            .fill(DesignTokens.Colors.unityMarker)
                            .frame(width: 1.5, height: 8)
                        Spacer()
                    }
                    .frame(maxHeight: .infinity)
                    .allowsHitTesting(false)
                }

                // Native SwiftUI Slider - gets Liquid Glass thumb on macOS 26+
                // Thumb only visible on hover/drag
                Group {
                    if let step {
                        Slider(value: $value, in: range, step: step) { editing in
                            isEditing = editing
                            onEditingChanged?(editing)
                        }
                    } else {
                        Slider(value: $value, in: range) { editing in
                            isEditing = editing
                            onEditingChanged?(editing)
                        }
                    }
                }
                .controlSize(.mini)
                .tint(.clear)  // Hide native track, we draw our own
                .opacity(showThumb ? 1 : 0.01)  // Nearly invisible when not hovered, but still interactive
            }
        }
        .frame(height: DesignTokens.Dimensions.sliderThumbHeight)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

// MARK: - Preview

#Preview("Liquid Glass Slider") {
    struct PreviewWrapper: View {
        @State private var value: Double = 0.5

        var body: some View {
            VStack(spacing: 30) {
                LiquidGlassSlider(value: $value, showUnityMarker: true)
                    .frame(width: 200)

                Text("\(Int(value * 200))%")
                    .foregroundStyle(.secondary)
            }
            .padding(40)
            .background(Color.black)
        }
    }
    return PreviewWrapper()
}

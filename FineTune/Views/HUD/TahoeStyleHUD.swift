// FineTune/Views/HUD/TahoeStyleHUD.swift
import SwiftUI

/// 308×66 interactive volume HUD redrawn after macOS 27.2's own (no label, one glyph,
/// a 16-segment bar). The Liquid Glass behind it is HUDWindowController's NSGlassEffectView.
/// The Liquid Glass behind it is an `NSGlassEffectView` that `HUDWindowController` puts
/// around the hosting view (SwiftUI's glass modifier did not render in the borderless,
/// non-activating panel).
struct TahoeStyleHUD: View {
    let sliderFraction: Float
    let mute: Bool
    let deviceName: String
    var onSliderChange: ((Float) -> Void)? = nil
    var onHoverChange: ((Bool) -> Void)? = nil
    /// The animated level and the output's icon, fed by `HUDWindowController`. Without it
    /// (previews, tests) the bar draws `sliderFraction` as is and the glyph follows the level.
    var level: HUDLevelModel? = nil

    // MARK: - Constants

    static let nameFont: Font = DesignTokens.Typography.rowNameBold

    static let frameWidth: CGFloat = 308
    static let frameHeight: CGFloat = 66
    static let cornerRadius: CGFloat = 33
    private static let glyphLeading: CGFloat = 16.25
    private static let barLeading: CGFloat = 62.5
    private static let barLength: CGFloat = 213.5

    // MARK: - State

    @State private var dragValue: Double? = nil
    @State private var isHovering = false
    @State private var bounce = 0

    // MARK: - Derived state

    private var displayFloat: Float {
        if let dragValue { return Float(max(0, min(1, dragValue))) }
        return max(0, min(1, sliderFraction))
    }

    private var displayedPercent: Int {
        Int((displayFloat * 100).rounded())
    }

    private var displayMute: Bool {
        if let dragValue { return Int((dragValue * 100).rounded()) == 0 }
        return mute
    }

    private var waveIconName: String {
        switch displayedPercent {
        case 0:        return "speaker.fill"
        case 1...33:   return "speaker.wave.1.fill"
        case 34...66:  return "speaker.wave.2.fill"
        default:       return "speaker.wave.3.fill"
        }
    }

    #if DEBUG
    var waveIconNameForTest: String { waveIconName }
    #endif

    private var accessibilityDescription: String {
        let device = deviceName.isEmpty ? l10n("Unknown device", L10n.popup) : deviceName
        let percent = Int((displayFloat * 100).rounded())
        if displayMute { return l10n("\(device), muted, volume at \(percent) percent", L10n.popup) }
        return l10n("\(device), volume \(percent) percent", L10n.popup)
    }

    private var sliderBinding: Binding<Double> {
        Binding(
            get: { Double(displayFloat) },
            set: { newValue in
                dragValue = newValue
                onSliderChange?(Float(newValue))
            }
        )
    }

    // MARK: - Body

    /// macOS 27.2's volume HUD redrawn from measurements (Crisp, MIT, docs/osd-notes.md
    /// "macOS 27.2 capsule shape and content"): no label, one 25.5 pt medium glyph on the
    /// left, and a 4 pt bar of 16 segments from 62.5 to 276 pt. Drawn at the final size and
    /// scaled with the window, as the system's content shrinks with its capsule on exit.
    var body: some View {
        GeometryReader { geo in
            row
                .frame(width: Self.frameWidth, height: Self.frameHeight)
                .overlay { rim }
                .scaleEffect(geo.size.width / Self.frameWidth)
                .frame(width: geo.size.width, height: geo.size.height)
        }
        .frame(minWidth: 1, minHeight: 1)
        .contentShape(Capsule())
        .onHover { hovering in
            isHovering = hovering
            onHoverChange?(hovering)
        }
        .onChange(of: sliderFraction) { _, _ in
            // External source pushed a value; drop the sticky drag snapshot.
            dragValue = nil
        }
        .onChange(of: mute) { _, isMuted in
            dragValue = nil
            if isMuted { bounce += 1 }
        }
        .onChange(of: displayedPercent) { old, new in
            if new != old, new == 0 || new == 100 { bounce += 1 }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityDescription)
    }

    private var row: some View {
        HStack(spacing: 0) {
            glyph
                .foregroundStyle(Color.white)
                .symbolEffect(.bounce, value: bounce)
                .padding(.leading, Self.glyphLeading)
                .frame(width: Self.barLeading, alignment: .leading)
            bar
                .frame(width: Self.barLength)
            Spacer(minLength: 0)
        }
        .offset(y: -0.25)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    /// The system capsule's light rim: a bright 1 pt line along the straight top and
    /// bottom edges that falls off toward the round ends (0.51, 0.79, 0.91 and 0.97 of
    /// full at 20, 25, 30 and 35 pt in), plus a soft glow just inside the edges. Both are
    /// added light, so they brighten whatever the glass shows.
    private var rim: some View {
        let w = Self.frameWidth
        let ends = Gradient(stops: [
            .init(color: .white.opacity(0.35), location: 0),
            .init(color: .white.opacity(0.51), location: 20 / w),
            .init(color: .white.opacity(0.79), location: 25 / w),
            .init(color: .white.opacity(0.91), location: 30 / w),
            .init(color: .white.opacity(0.97), location: 35 / w),
            .init(color: .white, location: 0.5),
            .init(color: .white.opacity(0.97), location: 1 - 35 / w),
            .init(color: .white.opacity(0.91), location: 1 - 30 / w),
            .init(color: .white.opacity(0.79), location: 1 - 25 / w),
            .init(color: .white.opacity(0.51), location: 1 - 20 / w),
            .init(color: .white.opacity(0.35), location: 1)
        ])
        let edges = LinearGradient(stops: [
            .init(color: .white.opacity(0.5), location: 0),
            .init(color: .white.opacity(0.12), location: 0.5),
            .init(color: .white.opacity(0.35), location: 1)
        ], startPoint: .top, endPoint: .bottom)
        return ZStack {
            Capsule()
                .strokeBorder(edges, lineWidth: 0.5)
                .mask(LinearGradient(gradient: ends, startPoint: .leading, endPoint: .trailing))
            Capsule()
                .strokeBorder(edges.opacity(0.2), lineWidth: 3)
                .blur(radius: 2)
                .mask(Capsule())
                .mask(LinearGradient(gradient: ends, startPoint: .leading, endPoint: .trailing))
        }
        .blendMode(.plusLighter)
        .allowsHitTesting(false)
    }

    /// The output's own icon (what the popup shows for it); the speaker-level glyph only
    /// when the output has none.
    @ViewBuilder private var glyph: some View {
        if let icon = level?.icon {
            Image(nsImage: icon)
                .renderingMode(.template)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 36, height: 36)
        } else {
            Image(systemName: glyphName)
                .font(.system(size: 25.5, weight: .medium))
        }
    }

    /// 0 or muted shows the slashed speaker; the waves follow thirds of the range.
    private var glyphName: String {
        displayMute || displayedPercent == 0 ? "speaker.slash.fill" : waveIconName
    }

    /// The pointer turns the segments into a live slider, as the system HUD does.
    @ViewBuilder private var bar: some View {
        if isHovering {
            Slider(value: sliderBinding, in: 0...1)
                .controlSize(.small)
                .tint(.white)
                .environment(\.controlActiveState, .key)
                .scrollWheelStep(sliderBinding, in: 0.0...1.0)
        } else {
            ZStack(alignment: .leading) {
                HUDSegmentsShape()
                    .fill(Color.white.opacity(28.0 / 255))
                    .blendMode(.plusLighter)
                filledSegments
            }
            .frame(height: 4)
            .contentShape(Rectangle().inset(by: -8))
            .scrollWheelStep(sliderBinding, in: 0.0...1.0)
        }
    }
}

extension TahoeStyleHUD {
    /// A continuous fill under the segment mask: it sweeps from the old to the new value, so
    /// the segment under its edge is lit part way, as in the system HUD.
    @ViewBuilder fileprivate var filledSegments: some View {
        if let level {
            let _ = level.animation   // a new target re-evaluates the timeline
            TimelineView(.animation(paused: !level.isAnimating)) { _ in
                segmentsFill(width: Self.barLength * CGFloat(level.displayValue()))
            }
        } else {
            segmentsFill(width: displayMute ? 0 : Self.barLength * CGFloat(displayFloat))
        }
    }

    private func segmentsFill(width: CGFloat) -> some View {
        HUDSegmentsShape()
            .fill(Color.white)
            .mask(alignment: .leading) {
                Rectangle().frame(width: width)
            }
    }
}

/// The bar's 16 segments (12.44 pt, 1 pt gaps), round only at the bar's outer ends.
struct HUDSegmentsShape: Shape {
    static let count = 16
    static let gap: CGFloat = 1

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let radius = rect.height / 2
        let width = (rect.width - Self.gap * CGFloat(Self.count - 1)) / CGFloat(Self.count)
        for index in 0..<Self.count {
            let segment = CGRect(x: rect.minX + CGFloat(index) * (width + Self.gap), y: rect.minY, width: width, height: rect.height)
            let leading = index == 0 ? radius : 0
            let trailing = index == Self.count - 1 ? radius : 0
            path.addRoundedRect(in: segment, cornerRadii: RectangleCornerRadii(
                topLeading: leading, bottomLeading: leading, bottomTrailing: trailing, topTrailing: trailing))
        }
        return path
    }
}

#Preview("Tahoe — mid volume") {
    TahoeStyleHUD(sliderFraction: 0.5, mute: false, deviceName: "Ronit's AirPods Pro")
        .padding()
        .background(Color.black)
}

#Preview("Tahoe — muted") {
    TahoeStyleHUD(sliderFraction: 0.5, mute: true, deviceName: "Ronit's AirPods Pro")
        .padding()
        .background(Color.black)
}

#Preview("Tahoe — long name") {
    TahoeStyleHUD(sliderFraction: 0.75, mute: false,
                  deviceName: "Ronit's MacBook Pro Speakers (Built-in Audio Output)")
        .padding()
        .background(Color.black)
}

#Preview("Tahoe — empty name") {
    TahoeStyleHUD(sliderFraction: 0.25, mute: false, deviceName: "")
        .padding()
        .background(Color.black)
}

#Preview("Tahoe — max volume") {
    TahoeStyleHUD(sliderFraction: 1.0, mute: false, deviceName: "Ronit's AirPods Pro")
        .padding()
        .background(Color.black)
}

#Preview("Tahoe — zero volume") {
    TahoeStyleHUD(sliderFraction: 0.0, mute: false, deviceName: "Ronit's AirPods Pro")
        .padding()
        .background(Color.black)
}

#Preview("Tahoe — light washout") {
    TahoeStyleHUD(sliderFraction: 0.5, mute: false, deviceName: "Ronit's AirPods Pro")
        .padding()
        .background(Color.white)
}

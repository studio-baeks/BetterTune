// FineTune/Views/HUD/ClassicStyleHUD.swift
import SwiftUI

/// 200×200 pre-Tahoe-style volume HUD: 80 pt glyph + 16-tile segment row. Stateless.
struct ClassicStyleHUD: View {
    let sliderFraction: Float
    let mute: Bool
    /// The animated level and the output's icon, fed by `HUDWindowController` (see `TahoeStyleHUD`).
    var level: HUDLevelModel? = nil

    // MARK: - Constants

    static let hasPercentageLabel: Bool = false

    private static let tileCount: Int = 16
    private static let frameSize: CGFloat = 200
    private static let cornerRadius: CGFloat = 16
    private static let iconSize: CGFloat = 80
    private static let tileSize: CGFloat = 7.5
    private static let tileSpacing: CGFloat = 2
    private static let tileSideInset: CGFloat = 20

    // MARK: - Derived state

    private var displayValue: Float {
        mute ? 0 : max(0, min(1, sliderFraction))
    }

    private var displayedPercent: Int {
        Int((displayValue * 100).rounded())
    }

    private var filledTileCount: Int {
        Int((displayValue * Float(Self.tileCount)).rounded())
    }

    private var waveIconName: String {
        switch displayedPercent {
        case 0:        return "speaker.fill"
        case 1...33:   return "speaker.wave.1.fill"
        case 34...66:  return "speaker.wave.2.fill"
        default:       return "speaker.wave.3.fill"
        }
    }

    /// `speaker.slash.fill` sits 2pt high vs the rest of the `speaker.*` glyphs at 80pt.
    private var iconYOffset: CGFloat {
        (mute || displayedPercent == 0) ? 2 : 0
    }

    #if DEBUG
    var waveIconNameForTest: String { waveIconName }
    #endif

    private var accessibilityDescription: String {
        if mute { return l10n("Muted", L10n.popup) }
        return l10n("Volume \(Int((displayValue * 100).rounded())) percent", L10n.popup)
    }

    // MARK: - Body

    var body: some View {
        VStack(spacing: 0) {
            iconSection
            tileSection
        }
        .frame(width: Self.frameSize, height: Self.frameSize)
        .background {
            RoundedRectangle(cornerRadius: Self.cornerRadius)
                .fill(.regularMaterial)
        }
        .overlay {
            RoundedRectangle(cornerRadius: Self.cornerRadius)
                .strokeBorder(DesignTokens.Colors.hudBorder, lineWidth: 1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityDescription)
    }

    private var iconSection: some View {
        VStack(spacing: 0) {
            Spacer().frame(height: 56)
            if let icon = level?.icon {
                Image(nsImage: icon)
                    .renderingMode(.template)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: Self.iconSize, height: Self.iconSize)
                    .foregroundStyle(DesignTokens.Colors.hudTileActive)
            } else {
                // Hard-swap — symbolEffect(.replace.*) cross-fades the whole wave glyph on every bin change.
                Image(systemName: mute ? "speaker.slash.fill" : waveIconName)
                    .font(.system(size: Self.iconSize, weight: .medium))
                    .foregroundStyle(DesignTokens.Colors.hudTileActive)
                    .offset(y: iconYOffset)
            }
            Spacer()
        }
        .frame(height: 100)
    }

    private var tileSection: some View {
        VStack(spacing: 0) {
            Spacer().frame(height: 40)
            HStack(spacing: Self.tileSpacing) {
                Spacer().frame(width: Self.tileSideInset)
                tiles
                Spacer().frame(width: Self.tileSideInset)
            }
        }
        .frame(height: 80)
    }
}

extension ClassicStyleHUD {
    /// The tiles as a mask: a continuous fill sweeps under them, so the tile at its edge is
    /// lit part way while the level moves.
    @ViewBuilder fileprivate var tiles: some View {
        if let level {
            let _ = level.animation
            TimelineView(.animation(paused: !level.isAnimating)) { _ in
                tileRow(fillUnits: level.displayValue() * Double(Self.tileCount))
            }
        } else {
            tileRow(fillUnits: Double(filledTileCount))
        }
    }

    private func tileRow(fillUnits: Double) -> some View {
        let pitch = Self.tileSize + Self.tileSpacing
        let width = Self.tileSize * CGFloat(Self.tileCount) + Self.tileSpacing * CGFloat(Self.tileCount - 1)
        let tileMask = HStack(spacing: Self.tileSpacing) {
            ForEach(0..<Self.tileCount, id: \.self) { _ in
                Rectangle().frame(width: Self.tileSize, height: Self.tileSize)
            }
        }
        return ZStack(alignment: .leading) {
            DesignTokens.Colors.hudTileInactive
            DesignTokens.Colors.hudTileActive
                .frame(width: min(width, CGFloat(fillUnits) * pitch))
        }
        .frame(width: width, height: Self.tileSize)
        .mask(tileMask)
    }
}

#Preview("Classic — mid volume") {
    ClassicStyleHUD(sliderFraction: 0.5, mute: false)
        .padding()
        .background(Color.black)
}

#Preview("Classic — muted") {
    ClassicStyleHUD(sliderFraction: 0.5, mute: true)
        .padding()
        .background(Color.black)
}

#Preview("Classic — max volume") {
    ClassicStyleHUD(sliderFraction: 1.0, mute: false)
        .padding()
        .background(Color.black)
}

#Preview("Classic — zero volume") {
    ClassicStyleHUD(sliderFraction: 0.0, mute: false)
        .padding()
        .background(Color.black)
}

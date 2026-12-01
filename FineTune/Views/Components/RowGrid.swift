// FineTune/Views/Components/RowGrid.swift
// Shared pieces of the one column grid every Output-tab row follows:
// [VU 10][gap 14][icon 28][gap 10][name flex][mute][slider][%][one trailing slot]
import SwiftUI

extension View {
    /// Centers a control in one of the three trailing slots.
    func rowTrailingSlot() -> some View {
        frame(width: DesignTokens.Dimensions.rowTrailingSlot, height: DesignTokens.Dimensions.rowContentHeight)
    }

    /// Centers an icon in the icon slot; the trailing 2 pt widen the 8 pt row spacing to a 10 pt gap.
    func rowIconSlot() -> some View {
        frame(width: DesignTokens.Dimensions.rowIconSlot, height: DesignTokens.Dimensions.rowIconSlot)
            .padding(.trailing, 2)
    }
}

/// Stacked chevrons on an app icon's corner while its boost is above 1x: one for 2x, two
/// for 3x, three for 4x (the glyph of `BoostChevrons`).
struct BoostBadge: View {
    let level: BoostLevel

    private var count: Int {
        switch level {
        case .x1: 0
        case .x2: 1
        case .x3: 2
        case .x4: 3
        }
    }

    var body: some View {
        if count > 0 {
            VStack(spacing: -3) {
                ForEach(0..<count, id: \.self) { _ in
                    Image(systemName: "chevron.compact.up")
                        .font(.system(size: 11, weight: .heavy))
                }
            }
            .foregroundStyle(DesignTokens.Colors.accentPrimary)
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .background(
                Capsule()
                    .fill(Color.white)
                    .shadow(color: .black.opacity(0.3), radius: 1, y: 0.5)
            )
            .offset(x: 5, y: 4)
            .accessibilityLabel("Volume boost \(level.label)")
        }
    }
}

/// An empty trailing slot that keeps its width.
struct RowTrailingSpacer: View {
    var body: some View {
        Color.clear.rowTrailingSlot()
    }
}

/// The leading meter column. Without a level provider it draws a silent (dim) meter.
struct RowLevelMeter: View {
    var isMuted: Bool = false
    var isPopupVisible: Bool = true
    var getLevel: (() -> Float)?

    @State private var level: Float = 0
    @State private var timer: Timer?

    var body: some View {
        VUMeter(level: level, isMuted: isMuted)
            .padding(.trailing, 6)
        .onAppear { if isPopupVisible { start() } }
        .onDisappear { stop() }
        .onChange(of: isPopupVisible) { _, visible in
            if visible { start() } else { stop(); level = 0 }
        }
    }

    private func start() {
        guard getLevel != nil, timer == nil else { return }
        level = getLevel?() ?? 0
        timer = Timer.scheduledTimer(withTimeInterval: DesignTokens.Timing.vuMeterUpdateInterval, repeats: true) { _ in
            MainActor.assumeIsolated { level = getLevel?() ?? 0 }
        }
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
    }
}

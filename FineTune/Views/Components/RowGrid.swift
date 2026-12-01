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

/// A "^" with a right-angle apex, stroked (no fill).
struct BoostChevronShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.midX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        return path
    }
}

/// macOS-style boost badge on an app icon: an accent circle at the bottom-right corner with
/// white chevrons (one for 2x, two for 3x, three for 4x). The icon is cut out around the
/// circle, so it reads on any row background (hover, expanded panel, glass).
struct BoostBadgeModifier: ViewModifier {
    let level: BoostLevel

    static let diameter: CGFloat = 15
    static let ring: CGFloat = 2
    /// The circle's centre sits this far inside the icon's bottom-right corner.
    static let inset: CGFloat = 4

    private var count: Int {
        switch level {
        case .x1: 0
        case .x2: 1
        case .x3: 2
        case .x4: 3
        }
    }

    func body(content: Content) -> some View {
        if count == 0 {
            content
        } else {
            content
                .mask {
                    GeometryReader { proxy in
                        let hole = Self.diameter + Self.ring * 2
                        Rectangle()
                            .overlay {
                                Circle()
                                    .frame(width: hole, height: hole)
                                    .position(x: proxy.size.width - Self.inset, y: proxy.size.height - Self.inset)
                                    .blendMode(.destinationOut)
                            }
                            .compositingGroup()
                    }
                }
                .overlay {
                    GeometryReader { proxy in
                        badge.position(x: proxy.size.width - Self.inset, y: proxy.size.height - Self.inset)
                    }
                }
                .accessibilityLabel("Volume boost \(level.label)")
        }
    }

    private var badge: some View {
        let chevronWidth: CGFloat = 6.5
        let gap: CGFloat = 2.6
        return ZStack {
            Circle().fill(DesignTokens.Colors.accentPrimary)
            VStack(spacing: gap - chevronWidth / 2) {
                ForEach(0..<count, id: \.self) { _ in
                    BoostChevronShape()
                        .stroke(Color.white, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                        .frame(width: chevronWidth, height: chevronWidth / 2)
                }
            }
        }
        .frame(width: Self.diameter, height: Self.diameter)
    }
}

extension View {
    /// Boost badge on an app icon (nothing at 1x).
    func boostBadge(_ level: BoostLevel) -> some View {
        modifier(BoostBadgeModifier(level: level))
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

// MARK: - Edit-mode columns
// Every edit-mode row (devices, groups, paired devices, sounds, direct) uses the same columns:
// [handle 16][number 16][icon 22][name flex][slot 28][slot 28], so icons, names and the
// right-hand controls (eye, info, pencil, pin, Connect) line up from section to section.

extension DesignTokens.Dimensions {
    static let editHandleWidth: CGFloat = 16
    static let editNumberWidth: CGFloat = 16
    static let editSlot: CGFloat = 28
}

/// Empty stand-ins for the drag handle and the priority number of rows that have neither.
struct EditRowLeadSpacer: View {
    var handle = true
    var number = true

    var body: some View {
        if handle { Color.clear.frame(width: DesignTokens.Dimensions.editHandleWidth, height: 1) }
        if number { Color.clear.frame(width: DesignTokens.Dimensions.editNumberWidth, height: 1) }
    }
}

/// One of the two trailing slots of an edit-mode row (empty when `content` is `EmptyView`).
struct EditRowSlot<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        content.frame(width: DesignTokens.Dimensions.editSlot, height: DesignTokens.Dimensions.editSlot)
    }
}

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

/// macOS-style badges on an app icon: an accent circle at the bottom-right corner. The boost
/// badge has white chevrons (one for 2x, two for 3x, three for 4x); the pin badge a white pin.
/// With both, the pin sits left of the boost. The icon is cut out around each circle, so they
/// read on any row background (hover, expanded panel, glass).
struct BoostBadgeModifier: ViewModifier {
    let level: BoostLevel
    var pinned: Bool = false

    static let diameter: CGFloat = 15
    static let ring: CGFloat = 2
    /// The circle's centre sits this far inside the icon's bottom-right corner.
    static let inset: CGFloat = 4
    /// Distance between the centres of two badges.
    static let pitch: CGFloat = diameter + 1

    private var count: Int {
        switch level {
        case .x1: 0
        case .x2: 1
        case .x3: 2
        case .x4: 3
        }
    }

    /// Centre offsets from the bottom-right anchor (0 = the corner position), right to left.
    private var slots: [(offset: CGFloat, isPin: Bool)] {
        var result: [(CGFloat, Bool)] = []
        var next: CGFloat = 0
        if count > 0 { result.append((next, false)); next += Self.pitch }
        if pinned { result.append((next, true)) }
        return result
    }

    func body(content: Content) -> some View {
        if slots.isEmpty {
            content
        } else {
            content
                .mask {
                    GeometryReader { proxy in
                        let hole = Self.diameter + Self.ring * 2
                        Rectangle()
                            .overlay {
                                ForEach(Array(slots.enumerated()), id: \.offset) { _, slot in
                                    Circle()
                                        .frame(width: hole, height: hole)
                                        .position(x: proxy.size.width - Self.inset - slot.offset, y: proxy.size.height - Self.inset)
                                        .blendMode(.destinationOut)
                                }
                            }
                            .compositingGroup()
                    }
                }
                .overlay {
                    GeometryReader { proxy in
                        ForEach(Array(slots.enumerated()), id: \.offset) { _, slot in
                            (slot.isPin ? AnyView(pinBadge) : AnyView(badge))
                                .position(x: proxy.size.width - Self.inset - slot.offset, y: proxy.size.height - Self.inset)
                        }
                    }
                }
                .accessibilityLabel(count > 0 ? "Volume boost \(level.label)" : "Pinned")
        }
    }

    private var pinBadge: some View {
        ZStack {
            Circle().fill(DesignTokens.Colors.accentPrimary)
            Image(systemName: "pin.fill")
                .font(.system(size: 7, weight: .bold))
                .foregroundStyle(Color.white)
        }
        .frame(width: Self.diameter, height: Self.diameter)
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
    /// Boost badge on an app icon (nothing at 1x), plus a pin badge for pinned apps.
    func boostBadge(_ level: BoostLevel, pinned: Bool = false) -> some View {
        modifier(BoostBadgeModifier(level: level, pinned: pinned))
    }
}

private struct AppIsPinnedKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Set by the popup around an app row so its icon shows the pin badge.
    var appIsPinned: Bool {
        get { self[AppIsPinnedKey.self] }
        set { self[AppIsPinnedKey.self] = newValue }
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
// [handle 16][icon 28][name flex][slot 28][slot 28], so icons, names and the
// right-hand controls (eye, info, pencil, pin, Connect) line up from section to section.

extension DesignTokens.Dimensions {
    static let editHandleWidth: CGFloat = 16
    static let editSlot: CGFloat = 28
}

/// Empty stand-ins for the drag handle and the priority number of rows that have neither.
struct EditRowLeadSpacer: View {
    var handle = true

    var body: some View {
        if handle { Color.clear.frame(width: DesignTokens.Dimensions.editHandleWidth, height: 1) }
    }
}

/// One of the two trailing slots of an edit-mode row (empty when `content` is `EmptyView`).
struct EditRowSlot<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        // The clear base keeps an empty slot (EmptyView) as wide as a full one.
        ZStack { Color.clear; content }
            .frame(width: DesignTokens.Dimensions.editSlot, height: DesignTokens.Dimensions.editSlot)
    }
}

import SwiftUI
import AppKit
// App-drawn glyphs copied from PopupTabBar.swift (MetronomeGlyph), MetronomeStrip.swift (DrumsticksGlyph)
// and RowGrid.swift (BoostChevronShape / boost badge), rebuilt as pure paths (no blend modes) and rendered
// with ImageRenderer into PDF so they stay vector.

struct Chevron: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.midX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        return p
    }
}

struct MetronomeShape: Shape {
    var degrees: Double = -42
    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        var body = Path()
        let apex = CGPoint(x: w * 0.5, y: h * 0.04)
        let left = CGPoint(x: w * 0.06, y: h * 0.70)
        let right = CGPoint(x: w * 0.94, y: h * 0.70)
        body.move(to: CGPoint(x: (apex.x + left.x) / 2, y: (apex.y + left.y) / 2))
        body.addArc(tangent1End: apex, tangent2End: right, radius: w * 0.12)
        body.addLine(to: right)
        body.addLine(to: left)
        body.closeSubpath()
        body.addPath(Path(roundedRect: CGRect(x: 0, y: h * 0.78, width: w, height: h * 0.17), cornerRadius: h * 0.07))
        let angle = degrees * .pi / 180
        let pivot = CGPoint(x: w * 0.5, y: h * 0.66)
        let length = h * 0.62
        var arm = Path()
        arm.move(to: pivot)
        arm.addLine(to: CGPoint(x: pivot.x + sin(angle) * length, y: pivot.y - cos(angle) * length))
        let cut = arm.strokedPath(StrokeStyle(lineWidth: w * 0.26, lineCap: .round))
        let armShape = arm.strokedPath(StrokeStyle(lineWidth: w * 0.11, lineCap: .round))
        return body.subtracting(cut).union(armShape)
    }
}

struct DrumsticksShape: Shape {
    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height)
        let width = s * 0.12
        func stick(_ butt: CGPoint, _ tip: CGPoint) -> Path { var p = Path(); p.move(to: butt); p.addLine(to: tip); return p }
        func bead(_ tip: CGPoint) -> Path { Path(ellipseIn: CGRect(x: tip.x - s * 0.1, y: tip.y - s * 0.1, width: s * 0.2, height: s * 0.2)) }
        let underTip = CGPoint(x: s * 0.66, y: s * 0.1)
        let under = stick(CGPoint(x: s * 0.14, y: s * 0.92), underTip)
        let overTip = CGPoint(x: s * 0.34, y: s * 0.1)
        let over = stick(CGPoint(x: s * 0.86, y: s * 0.92), overTip)
        let underShape = under.strokedPath(StrokeStyle(lineWidth: width, lineCap: .round)).union(bead(underTip))
        let cut = over.strokedPath(StrokeStyle(lineWidth: width + s * 0.14, lineCap: .butt))
        let overShape = over.strokedPath(StrokeStyle(lineWidth: width, lineCap: .round)).union(bead(overTip))
        return underShape.subtracting(cut).union(overShape)
    }
}

struct BoostBadge: View {
    let count: Int
    var body: some View {
        let cw: CGFloat = 6.5, gap: CGFloat = 2.6
        ZStack {
            Circle().fill(Color(red: 0x34/255, green: 0x78/255, blue: 0xF6/255))
            VStack(spacing: gap - cw / 2) {
                ForEach(0..<count, id: \.self) { _ in
                    Chevron().stroke(Color.white, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                        .frame(width: cw, height: cw / 2)
                }
            }
        }
        .frame(width: 15, height: 15)
    }
}

@MainActor func render<V: View>(_ name: String, _ dir: String, _ view: V) {
    let renderer = ImageRenderer(content: view)
    let url = URL(fileURLWithPath: "\(dir)/\(name).pdf")
    renderer.render { size, draw in
        var box = CGRect(origin: .zero, size: size)
        guard let ctx = CGContext(url as CFURL, mediaBox: &box, nil) else { return }
        ctx.beginPDFPage(nil); draw(ctx); ctx.endPDFPage(); ctx.closePDF()
    }
}

@MainActor func run() {
    let dir = CommandLine.arguments[1]
    render("glyph-metronome", dir, MetronomeShape().fill(Color.black).frame(width: 13 * 4, height: 15 * 4))
    render("glyph-metronome-running", dir, MetronomeShape(degrees: 28).fill(Color.black).frame(width: 13 * 4, height: 15 * 4))
    render("glyph-drumsticks", dir, DrumsticksShape().fill(Color.black).frame(width: 60, height: 60))
    render("glyph-boost-chevron", dir, Chevron().stroke(Color.black, style: StrokeStyle(lineWidth: 6.4, lineCap: .round, lineJoin: .round)).frame(width: 32, height: 16).padding(4))
    for n in 1...3 { render("glyph-boost-badge-\(n)", dir, BoostBadge(count: n).scaleEffect(4).frame(width: 60, height: 60)) }
}
MainActor.assumeIsolated { run() }

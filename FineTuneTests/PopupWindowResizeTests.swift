// FineTuneTests/PopupWindowResizeTests.swift
import AppKit
import Combine
import SwiftUI
import Testing
@testable import FineTune

@MainActor
private final class PopupProbeModel: ObservableObject {
    @Published var tall = true
    var contentFrame: CGRect = .null
}

private struct PopupProbeContent: View {
    @ObservedObject var model: PopupProbeModel

    var body: some View {
        VStack(spacing: 0) {
            Button("Toggle") { withAnimation(.spring(response: 0.3, dampingFraction: 0.75)) { model.tall.toggle() } }
                .buttonStyle(.plain)
                .frame(width: 300, height: 44, alignment: .leading)
                .background(Color.blue)
            ScrollView {
                Color.green.frame(height: 900)
            }
            .frame(maxHeight: model.tall ? 454 : 211)
        }
        .frame(width: 300)
        .darkGlassBackground()
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { model.contentFrame = $0 }
    }
}

/// The menu bar popup showed a blank band, or an almost empty window, after it shrank (leaving
/// the device reorder mode: 498 -> 255 pt). This builds the same window offscreen, drives the
/// resize through the real size-report path and checks that the content sits at the top of a
/// hosting view that fills the window and sees no safe area.
@Suite("Popup window resize", .serialized)
@MainActor
struct PopupWindowResizeTests {
    private func settle() async {
        for _ in 0..<8 { try? await Task.sleep(for: .milliseconds(60)) }
    }

    private func make(_ model: PopupProbeModel) -> (FluidMenuBarExtraWindow<PopupProbeContent>, FluidMenuBarExtraStatusItem) {
        let window = FluidMenuBarExtraWindow(title: "ProbePopup", content: { PopupProbeContent(model: model) })
        let item = FluidMenuBarExtraStatusItem(title: "Probe", window: window)
        item.setWindowFrame()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        return (window, item)
    }

    private func check(_ window: NSWindow, _ model: PopupProbeModel, height: CGFloat, _ label: String) {
        let content = window.contentView!
        let hosting = content.subviews.first!
        #expect(abs(content.bounds.height - height) < 1, "\(label): window content height \(content.bounds.height)")
        #expect(abs(hosting.frame.minY) < 0.5 && abs(hosting.frame.height - content.bounds.height) < 0.5,
                "\(label): hosting \(NSStringFromRect(hosting.frame)) in \(NSStringFromRect(content.bounds))")
        #expect(abs(model.contentFrame.minY) < 0.5 && abs(model.contentFrame.height - height) < 1,
                "\(label): content \(NSStringFromRect(model.contentFrame)) expected height \(height)")
        #expect(hosting.safeAreaInsets.top == 0, "\(label): hosting safe area \(hosting.safeAreaInsets)")
    }

    @Test("hosting view follows a window resize at once, pinned to the top")
    func hostingFollowsWindowImmediately() async {
        let model = PopupProbeModel()
        let (window, item) = make(model)
        defer { window.orderOut(nil); _ = item }
        await settle()
        let content = window.contentView!
        let hosting = content.subviews.first!
        let old = window.frame
        window.setFrame(NSRect(x: old.minX, y: old.maxY - 255, width: old.width, height: 255), display: false, animate: false)
        #expect(hosting.frame == content.bounds, "hosting \(NSStringFromRect(hosting.frame)) in \(NSStringFromRect(content.bounds))")
        #expect(content.isFlipped, "the container must be flipped so the hosting view stays pinned to the top")
    }

    @Test("content stays at the top after shrinking and growing")
    func shrinkAndGrow() async {
        let model = PopupProbeModel()
        let (window, item) = make(model)
        defer { window.orderOut(nil); _ = item }
        await settle()
        check(window, model, height: 498, "initial")

        for round in 1...3 {
            model.tall = false
            await settle()
            check(window, model, height: 255, "shrink \(round)")
            model.tall = true
            await settle()
            check(window, model, height: 498, "grow \(round)")
        }
    }
}

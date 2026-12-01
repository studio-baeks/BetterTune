import AppKit
import SwiftUI

/// Reference box for the window that hosts a view; scroll monitors compare it with the
/// window an event landed in.
@MainActor
final class OwnerWindowBox {
    weak var window: NSWindow?
}

/// Zero-size background that records the hosting window of the view it is attached to.
private struct OwnerWindowReader: NSViewRepresentable {
    let box: OwnerWindowBox

    final class TrackingView: NSView {
        var box: OwnerWindowBox?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            box?.window = window
        }
    }

    func makeNSView(context: Context) -> TrackingView {
        let view = TrackingView()
        view.box = box
        return view
    }

    func updateNSView(_ view: TrackingView, context: Context) {
        view.box = box
        box.window = view.window
    }
}

extension View {
    func captureOwnerWindow(_ box: OwnerWindowBox) -> some View {
        background(OwnerWindowReader(box: box).allowsHitTesting(false))
    }
}

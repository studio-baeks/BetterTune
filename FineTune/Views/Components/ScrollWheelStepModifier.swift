import AppKit
import SwiftUI

struct ScrollWheelStepModifier<V: BinaryFloatingPoint>: ViewModifier {
    @Binding var value: V
    let range: ClosedRange<V>
    let sensitivity: V

    @State private var handle = ScrollMonitorHandle()
    @State private var owner = OwnerWindowBox()

    func body(content: Content) -> some View {
        content
            .onHover { hovering in
                if hovering {
                    install()
                } else {
                    handle.uninstall()
                }
            }
            .onDisappear { handle.uninstall() }
            .captureOwnerWindow(owner)
    }

    private func install() {
        let owner = owner
        handle.install { event in
            // A hidden popup or closed window keeps its hover state; never swallow its scrolls.
            guard ScrollMonitorHandle.shouldConsume(eventWindow: event.window, ownerWindow: owner.window) else {
                return event
            }
            ScrollWheelStep.apply(
                event: event,
                value: &value,
                sensitivity: sensitivity,
                in: range
            )
            return nil
        }
    }
}

extension View {
    /// Smooth scroll-wheel adjustment with a default tuning of "200-pt trackpad swipe ≈ full range."
    func scrollWheelStep<V: BinaryFloatingPoint>(
        _ value: Binding<V>,
        in range: ClosedRange<V>
    ) -> some View {
        let span = range.upperBound - range.lowerBound
        return modifier(ScrollWheelStepModifier(value: value, range: range, sensitivity: span / 200))
    }
}

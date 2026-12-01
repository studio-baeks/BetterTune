import AppKit

/// Keeps `NSCursor.push()` / `pop()` balanced for a hover target: one push per hover, a pop
/// only for a push this tracker made, and a pop when the view goes away while hovered.
struct PointingHandCursorTracker {
    private(set) var pushed = false

    mutating func hoverChanged(
        _ hovering: Bool,
        push: () -> Void = { NSCursor.pointingHand.push() },
        pop: () -> Void = { NSCursor.pop() }
    ) {
        if hovering {
            guard !pushed else { return }
            pushed = true
            push()
        } else {
            guard pushed else { return }
            pushed = false
            pop()
        }
    }

    mutating func disappeared(pop: () -> Void = { NSCursor.pop() }) {
        hoverChanged(false, pop: pop)
    }
}

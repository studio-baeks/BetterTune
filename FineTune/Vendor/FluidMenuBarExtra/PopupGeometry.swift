// BetterTune: pure helpers of the menu bar popup window, kept apart from AppKit so tests can
// reach them: where the window goes, and which dismissal is still the current one.
import CoreGraphics

enum PopupPlacement {
    /// The popup frame under the status item, kept inside `visibleFrame`. `alignment` is
    /// -1 (left), 0 (centre) or 1 (right) and `reverse` flips a left or right popup at the edge.
    /// A popup taller than the room below the item is shortened, so its bottom is never cut off.
    static func frame(statusItemFrame: CGRect, size: CGSize, alignment: Int, reverse: Bool,
                      visibleFrame: CGRect?, border: CGFloat) -> CGRect {
        var frame = CGRect(origin: statusItemFrame.origin, size: size)
        frame.origin.y -= frame.height
        switch alignment {
        case -1: frame.origin.x -= border
        case 0: frame.origin.x += (statusItemFrame.width / 2) - (frame.width / 2)
        default: frame.origin.x += statusItemFrame.width - frame.width + border
        }
        guard let visible = visibleFrame else { return frame }
        if frame.maxX > visible.maxX {
            if alignment == -1 && reverse {
                frame.origin.x = statusItemFrame.maxX - frame.width + border
            } else {
                frame.origin.x = visible.maxX - frame.width - border
            }
        }
        if frame.minX < visible.minX {
            if alignment == 1 && reverse {
                frame.origin.x = statusItemFrame.minX - border
                if frame.maxX > visible.maxX { frame.origin.x = visible.minX + border }
            } else {
                frame.origin.x = visible.minX + border
            }
        }
        // Only when the item really sits above the bottom edge of this screen.
        if frame.minY < visible.minY, statusItemFrame.minY > visible.minY {
            let bottom = visible.minY
            frame.size.height = max(0, frame.maxY - bottom)
            frame.origin.y = bottom
        }
        return frame
    }
}

/// Makes dismissing idempotent and lets a later show cancel a fade that is still running.
struct PopupDismissGate {
    private(set) var generation = 0
    private(set) var isDismissing = false

    /// Starts a dismissal. Nil when one is already running.
    mutating func begin() -> Int? {
        guard !isDismissing else { return nil }
        isDismissing = true
        generation += 1
        return generation
    }

    /// True when `token` is still the current dismissal, so its completion may hide the window.
    mutating func finish(_ token: Int) -> Bool {
        guard token == generation, isDismissing else { return false }
        isDismissing = false
        return true
    }

    /// The window is being shown again: a pending completion must not hide it.
    mutating func cancel() {
        isDismissing = false
        generation += 1
    }
}

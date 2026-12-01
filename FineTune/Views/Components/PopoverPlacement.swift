import AppKit

/// Where a dropdown panel goes relative to its trigger (screen coordinates, origin bottom-left).
enum PopoverPlacement {
    /// Below the trigger; flipped above it when there is no room below, and clamped inside
    /// the visible frame when it fits on neither side.
    static func panelOrigin(trigger: NSRect, size: NSSize, visible: NSRect, gap: CGFloat = 4) -> NSPoint {
        var y = trigger.minY - size.height - gap
        if y < visible.minY {
            let above = trigger.maxY + gap
            y = above + size.height <= visible.maxY ? above : visible.minY
        }
        let maxX = visible.maxX - size.width
        let x = max(visible.minX, min(trigger.minX, maxX))
        return NSPoint(x: x, y: y)
    }
}

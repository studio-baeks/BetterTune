// FineTune/Views/MenuBar/PopupWindowResize.swift
// BetterTune: the popup resizes without AppKit's window resize animation.
import AppKit
import ObjectiveC

extension NSWindow {
    /// FluidMenuBarExtra resizes its popup with `setFrame(_:display:animate: true)`. While that
    /// animation runs AppKit draws the content bottom-aligned, so a popup that shrank (leaving
    /// edit mode, the last app stopping) showed a blank band at the top, and one that grew
    /// showed its content cut off. Only that window's resizes lose the animation; every
    /// other window is untouched. Installed once at launch.
    static let installPopupResizeWithoutAnimation: Void = {
        guard let original = class_getInstanceMethod(NSWindow.self, #selector(NSWindow.setFrame(_:display:animate:))),
              let replacement = class_getInstanceMethod(NSWindow.self, #selector(NSWindow.betterTune_setFrame(_:display:animate:)))
        else { return }
        method_exchangeImplementations(original, replacement)
    }()

    @objc fileprivate func betterTune_setFrame(_ frame: NSRect, display: Bool, animate: Bool) {
        let isPopup = String(describing: type(of: self)).contains("FluidMenuBarExtra")
        // After the exchange this name runs AppKit's original implementation.
        betterTune_setFrame(frame, display: display, animate: isPopup ? false : animate)
        guard isPopup, let content = contentView else { return }
        // The hosting view does not always re-lay out SwiftUI for the new size on its own: after
        // leaving edit mode the popup kept the old height anchored at the bottom (a blank band on
        // top, the list cut off below) until something else invalidated the layout.
        content.needsLayout = true
        for view in content.subviews { view.needsLayout = true }
        content.layoutSubtreeIfNeeded()
        content.display()
    }
}

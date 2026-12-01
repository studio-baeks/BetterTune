//
//  FluidMenuBarExtraWindow.swift
//  FluidMenuBarExtra
//
//  Created by Lukas Romsicki on 2022-12-16.
//  Copyright © 2022 Lukas Romsicki.
//

import AppKit
import SwiftUI

/// A custom window configured to behave as closely to an `NSMenu` as possible.
///
/// `FluidMenuBarExtraWindow` listens for changes to the size of its content and
/// automatically adjusts its frame to match.
final class FluidMenuBarExtraWindow<Content: View>: NSPanel {
    private let content: () -> Content
    weak var statusItem: FluidMenuBarExtraStatusItem? = nil

    private lazy var visualEffectView: PopupContainerView = {
        let view = PopupContainerView()
        view.blendingMode = .behindWindow
        view.state = .active
        view.material = .popover
        view.translatesAutoresizingMaskIntoConstraints = true
        return view
    }()

    private var rootView: some View {
        content()
            .modifier(RootViewModifier(windowTitle: title))
            .onSizeUpdate { [weak self] size in
                self?.contentSizeDidUpdate(to: size)
            }
    }

    private lazy var hostingView: PopupHostingView<some View> = {
        let view = PopupHostingView(rootView: rootView)
        // Disable NSHostingView's default automatic sizing behavior.
        view.sizingOptions = []
        view.isVerticalContentSizeConstraintActive = false
        view.isHorizontalContentSizeConstraintActive = false
        view.translatesAutoresizingMaskIntoConstraints = true
        view.autoresizingMask = []
        return view
    }()

    init(title: String,
         animation: NSWindow.AnimationBehavior = .none,
         content: @escaping () -> Content) {
        self.content = content

        super.init(
            contentRect: CGRect(x: 0, y: 0, width: 100, height: 100),
            styleMask: [.titled, .nonactivatingPanel, .utilityWindow, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        self.title = title

        isMovable = false
        isMovableByWindowBackground = false
        isFloatingPanel = true
        level = .statusBar
        isOpaque = false
        titleVisibility = .hidden
        titlebarAppearsTransparent = true

        animationBehavior = animation
        collectionBehavior = [.stationary, .moveToActiveSpace, .fullScreenAuxiliary]
        isReleasedWhenClosed = false
        hidesOnDeactivate = false

        standardWindowButton(.closeButton)?.isHidden = true
        standardWindowButton(.miniaturizeButton)?.isHidden = true
        standardWindowButton(.zoomButton)?.isHidden = true

        contentView = visualEffectView
        visualEffectView.hostedView = hostingView
        setContentSize(hostingView.intrinsicContentSize)
    }

    private func contentSizeDidUpdate(to size: CGSize) {
        guard frame.size != size else {
            return
        }

        DispatchQueue.main.async { [weak self] in
            self?.statusItem?.setWindowFrame(size: size)
        }
    }
}

/// BetterTune: the popup's container. Flipped so the hosted SwiftUI view is pinned to the top-left
/// corner, which is the edge that stays fixed under the status item while the window resizes, and
/// it re-fits the hosted view inside `setFrameSize` so the two never disagree, not even for a
/// moment (Auto Layout and autoresizing both update the hosted view a layout pass later).
final class PopupContainerView: NSVisualEffectView {
    var hostedView: NSView? {
        didSet {
            oldValue?.removeFromSuperview()
            if let hostedView {
                addSubview(hostedView)
                hostedView.frame = bounds
            }
        }
    }

    override var isFlipped: Bool { true }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        hostedView?.frame = bounds
    }

    override func layout() {
        super.layout()
        hostedView?.frame = bounds
    }
}

/// BetterTune: the popup draws under its (hidden) title bar. The title bar's safe area is measured
/// against the window, so it follows window resizes late and SwiftUI kept laying the content out
/// with a stale inset after the popup shrank. The popup never wants a safe area.
final class PopupHostingView<Content: View>: NSHostingView<Content> {
    override var safeAreaInsets: NSEdgeInsets { NSEdgeInsets() }
    override var safeAreaRect: NSRect { bounds }

    required init(rootView: Content) {
        super.init(rootView: rootView)
        safeAreaRegions = []
    }

    @MainActor @preconcurrency required dynamic init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }
}

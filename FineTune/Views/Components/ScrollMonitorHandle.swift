import AppKit

/// Owns at most one local scroll-wheel monitor. Installing again replaces nothing (the live
/// monitor stays), so a hover-enter without a matching exit can never orphan a token.
@MainActor
final class ScrollMonitorHandle {
    typealias Add = (@escaping (NSEvent) -> NSEvent?) -> Any?
    typealias Remove = (Any) -> Void

    private let add: Add
    private let remove: Remove
    private var token: Any?

    init(
        add: @escaping Add = { NSEvent.addLocalMonitorForEvents(matching: .scrollWheel, handler: $0) },
        remove: @escaping Remove = { NSEvent.removeMonitor($0) }
    ) {
        self.add = add
        self.remove = remove
    }

    var isInstalled: Bool { token != nil }

    func install(_ handler: @escaping (NSEvent) -> NSEvent?) {
        guard token == nil else { return }
        token = add(handler)
    }

    func uninstall() {
        if let token { remove(token) }
        token = nil
    }

    /// Only the visible window that owns the hovered view may have its scrolls swallowed.
    /// A hidden popup keeps its hover state, and its stale monitor must let a scroll in any
    /// other window (Settings) through.
    static func shouldConsume(eventWindow: NSWindow?, ownerWindow: NSWindow?) -> Bool {
        guard let eventWindow, let ownerWindow else { return false }
        return eventWindow === ownerWindow && ownerWindow.isVisible
    }
}

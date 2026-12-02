import AppKit

/// Decides whether a hovered slider takes a scroll event or lets it through to the list
/// underneath. A slider only takes scroll gestures that start while the pointer is over it.
struct ScrollClaimGate {
    enum Decision: Equatable { case consume, pass }

    /// A mouse wheel idle for this long counts as a fresh, deliberate scroll.
    static let wheelPause: TimeInterval = 0.3

    /// A trackpad / Magic Mouse gesture that began while hovered (kept through its momentum).
    private(set) var claimedGesture = false
    /// A wheel scroll the slider has taken; stays taken while notches keep coming.
    private(set) var claimedWheel = false
    /// Time of the latest wheel notch seen, seeded with the last scroll before hover began.
    private(set) var lastWheelTime: TimeInterval?

    init(priorScrollTime: TimeInterval?) {
        lastWheelTime = priorScrollTime
    }

    mutating func decide(
        phase: NSEvent.Phase,
        momentumPhase: NSEvent.Phase,
        timestamp: TimeInterval
    ) -> Decision {
        if phase == [] && momentumPhase == [] {
            return decideWheel(timestamp: timestamp)
        }
        // Momentum tail of a gesture.
        if phase == [] {
            guard claimedGesture else { return .pass }
            if momentumPhase.contains(.ended) || momentumPhase.contains(.cancelled) {
                claimedGesture = false
            }
            return .consume
        }
        if phase.contains(.began) || phase.contains(.mayBegin) {
            claimedGesture = true
            return .consume
        }
        guard claimedGesture else { return .pass }
        if phase.contains(.cancelled) { claimedGesture = false }
        return .consume
    }

    private mutating func decideWheel(timestamp: TimeInterval) -> Decision {
        defer { lastWheelTime = timestamp }
        if claimedWheel { return .consume }
        if let last = lastWheelTime, timestamp - last < Self.wheelPause {
            return .pass
        }
        claimedWheel = true
        return .consume
    }
}

/// Reference box so a monitor closure sees the gate state that `install` reset.
final class ScrollClaimGateBox {
    var gate = ScrollClaimGate(priorScrollTime: nil)
}

/// Never consumes anything. Remembers when the latest scroll event happened anywhere, so a
/// slider that arrives under the pointer can tell whether the list was already scrolling.
@MainActor
final class ScrollActivityTracker {
    static let shared = ScrollActivityTracker()

    private(set) var lastEventTime: TimeInterval?
    private var token: Any?

    func start() {
        guard token == nil else { return }
        token = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            let time = event.timestamp
            MainActor.assumeIsolated { self?.record(time) }
            return event
        }
    }

    /// Sliders call this too: a monitor that consumes an event hides it from later ones.
    func record(_ time: TimeInterval) {
        lastEventTime = time
    }
}

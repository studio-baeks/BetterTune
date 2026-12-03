// FineTune/Views/HUD/HUDLevelAnimation.swift
import AppKit
import Foundation
import Observation

/// The level bar's motion, measured from BetterDisplay's macOS volume HUD (30 fps recording,
/// 20 isolated one-step moves): the fill sweeps continuously and settles in 155 ms on an
/// ease-out cubic (least-squares fit over frame phase; quart 190 ms fits as well, exp does not).
/// A new target mid-flight restarts from the value on screen, so the bar never jumps and never
/// queues steps behind a held key.
struct HUDLevelAnimation: Equatable {
    static let duration: TimeInterval = 0.155

    private(set) var from: Double
    private(set) var to: Double
    private(set) var start: TimeInterval

    init(value: Double) {
        from = value
        to = value
        start = 0
    }

    static func ease(_ x: Double) -> Double {
        let c = min(1, max(0, x))
        let inv = 1 - c
        return 1 - inv * inv * inv
    }

    func value(at time: TimeInterval) -> Double {
        if to == from { return to }
        return from + (to - from) * Self.ease((time - start) / Self.duration)
    }

    func isSettled(at time: TimeInterval) -> Bool {
        time - start >= Self.duration || from == to
    }

    /// Starts moving to `target` from whatever `value(at: time)` is now.
    mutating func retarget(to target: Double, at time: TimeInterval) {
        guard target != to else { return }
        from = value(at: time)
        to = target
        start = time
    }

    /// Jumps to `target` without motion.
    mutating func snap(to target: Double) {
        from = target
        to = target
    }
}

/// What the HUD draws between key presses: the animated level and the output's icon. The
/// controller feeds it synchronously from `show`, the views read it once per display frame.
@MainActor
@Observable
final class HUDLevelModel {
    private(set) var animation: HUDLevelAnimation
    /// True while the bar is still moving: the views only tick a display-link timeline then.
    private(set) var isAnimating = false
    /// The current output's icon (device image, override symbol or the group's symbol).
    var icon: NSImage?

    @ObservationIgnored private let clock: () -> TimeInterval
    @ObservationIgnored private var settleTask: Task<Void, Never>?
    /// False until the first value arrives: that one is placed directly, so the first key after
    /// launch does not sweep the bar up from zero.
    @ObservationIgnored private var hasTarget = false

    /// `value` nil = nothing shown yet (the app's HUD): the first target is placed directly.
    init(value: Double? = nil, clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        animation = HUDLevelAnimation(value: value ?? 0)
        hasTarget = value != nil
        self.clock = clock
    }

    func now() -> TimeInterval { clock() }

    func displayValue() -> Double { animation.value(at: clock()) }

    /// A new target from a key press (animated) or a fresh presentation (`animated: false`).
    func setTarget(_ target: Double, animated: Bool = true) {
        let t = clock()
        if !animated || !hasTarget {
            hasTarget = true
            animation.snap(to: target)
            settle()
            return
        }
        animation.retarget(to: target, at: t)
        guard !animation.isSettled(at: t) else { return }
        isAnimating = true
        settleTask?.cancel()
        settleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(HUDLevelAnimation.duration + 0.03))
            guard !Task.isCancelled else { return }
            self?.settle()
        }
    }

    private func settle() {
        settleTask?.cancel()
        settleTask = nil
        isAnimating = false
    }
}

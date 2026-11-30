// FineTune/Audio/Engine/EngineScheduler.swift
// BetterTune: delayed main-actor work behind a seam so tests can drive time
// deterministically instead of sleeping (wall-clock waits flake under parallel load).
import Foundation

@MainActor
final class EngineScheduledWork {
    private var cancelHandler: (() -> Void)?

    init(cancel: @escaping () -> Void) {
        cancelHandler = cancel
    }

    func cancel() {
        cancelHandler?()
        cancelHandler = nil
    }
}

@MainActor
protocol EngineScheduling: AnyObject {
    /// Runs `work` on the main actor after `seconds`, unless cancelled first.
    func schedule(after seconds: TimeInterval, _ work: @escaping @MainActor () -> Void) -> EngineScheduledWork
}

/// Production scheduler: a main-actor Task that sleeps.
@MainActor
final class TaskEngineScheduler: EngineScheduling {
    func schedule(after seconds: TimeInterval, _ work: @escaping @MainActor () -> Void) -> EngineScheduledWork {
        let task = Task { @MainActor in
            try? await Task.sleep(for: .seconds(max(0, seconds)))
            guard !Task.isCancelled else { return }
            work()
        }
        return EngineScheduledWork { task.cancel() }
    }
}

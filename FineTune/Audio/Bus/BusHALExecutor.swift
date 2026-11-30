// FineTune/Audio/Bus/BusHALExecutor.swift
// BetterTune: where the bus controller's HAL work runs (design 5: the `bus-hal` queue).
import Foundation
import os

/// Runs blocking HAL work off the main actor and hands the result back to it.
///
/// `run` executes `work` on the executor's context and then `completion` on the main actor.
/// Jobs of one executor run in submission order, so a teardown submitted after a build always
/// sees everything the build created. Production uses `QueueBusHALExecutor`; tests use
/// `InlineBusHALExecutor` (everything happens inside `run`, so the controller stays a
/// deterministic state machine) or a manual executor that releases jobs one at a time.
nonisolated protocol BusHALExecutor: AnyObject, Sendable {
    func run<T: Sendable>(_ work: @escaping @Sendable () -> T, completion: @escaping @MainActor (T) -> Void)
    /// Blocks until every job submitted so far has run (app quit); a no-op for inline executors.
    func drain()
}

extension BusHALExecutor {
    func drain() {}
}

/// Runs the work and the completion immediately, on the caller (main actor).
nonisolated final class InlineBusHALExecutor: BusHALExecutor {
    init() {}
    func run<T: Sendable>(_ work: @escaping @Sendable () -> T, completion: @escaping @MainActor (T) -> Void) {
        let result = work()
        MainActor.assumeIsolated { completion(result) }
    }
}

/// One serial utility queue (`bus-hal`) for every bus, so HAL ordering across buses is total.
nonisolated final class QueueBusHALExecutor: BusHALExecutor {
    let queue: DispatchQueue

    init(label: String = "bus-hal") {
        queue = DispatchQueue(label: label, qos: .utility)
    }

    func drain() { queue.sync {} }

    func run<T: Sendable>(_ work: @escaping @Sendable () -> T, completion: @escaping @MainActor (T) -> Void) {
        queue.async {
            let result = work()
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(result) } }
        }
    }
}

/// The HAL objects of one generation, shared between the main actor (which decides) and the
/// HAL queue (which creates and destroys). `takeAll` empties the box, so a teardown that
/// runs after an in-flight job still destroys what that job created.
nonisolated final class BusResourceBox: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: BusGenerationResources())

    func update(_ body: @Sendable (inout BusGenerationResources) -> Void) {
        lock.withLock { body(&$0) }
    }

    var snapshot: BusGenerationResources { lock.withLock { $0 } }

    func takeAll() -> BusGenerationResources {
        lock.withLock { value in
            let taken = value
            value = BusGenerationResources()
            return taken
        }
    }
}

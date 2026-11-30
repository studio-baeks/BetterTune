// FineTuneTests/RT/RTTestSupport.swift
// BetterTune: helpers shared by the real-time primitive tests (threads, malloc counting).
import Foundation
import Synchronization
import Darwin

/// Runs every body on its own thread and waits for all of them.
nonisolated func runConcurrently(_ bodies: [@Sendable () -> Void]) {
    let group = DispatchGroup()
    for body in bodies {
        group.enter()
        let thread = Thread {
            body()
            group.leave()
        }
        thread.stackSize = 1 << 20
        thread.start()
    }
    group.wait()
}

/// Shared counter / flag for cross-thread test bookkeeping.
nonisolated final class AtomicBox: @unchecked Sendable {
    let value = Atomic<Int>(0)
    func add(_ n: Int) { value.add(n, ordering: .relaxed) }
    func set(_ n: Int) { value.store(n, ordering: .sequentiallyConsistent) }
    var current: Int { value.load(ordering: .sequentiallyConsistent) }
}

// MARK: malloc counting

private typealias MallocLoggerFn = @convention(c) (UInt32, UInt, UInt, UInt, UInt, UInt32) -> Void

nonisolated private let probeCount = Atomic<Int>(0)
nonisolated private let probeThread = Atomic<UInt32>(0)

nonisolated private func probeCallback(
    _ type: UInt32, _ a1: UInt, _ a2: UInt, _ a3: UInt, _ result: UInt, _ skip: UInt32
) {
    // Only count allocations made by the thread under test; the test runner allocates elsewhere.
    if pthread_mach_thread_np(pthread_self()) == probeThread.load(ordering: .relaxed) {
        probeCount.add(1, ordering: .relaxed)
    }
}

/// Counts malloc-family calls (`malloc`, `calloc`, `realloc`, `free`, `posix_memalign`, ...) made
/// by the calling thread while `body` runs, through libmalloc's `malloc_logger` hook.
/// Returns nil when the hook cannot be installed. Under AddressSanitizer the hook is bypassed and
/// the count stays 0 even for real allocations; callers detect that with a control allocation.
nonisolated func countMallocCalls(on thread: Void = (), _ body: () -> Void) -> Int? {
    guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "malloc_logger") else { return nil }
    let slot = sym.assumingMemoryBound(to: MallocLoggerFn?.self)
    let previous = slot.pointee
    probeCount.store(0, ordering: .sequentiallyConsistent)
    probeThread.store(pthread_mach_thread_np(pthread_self()), ordering: .sequentiallyConsistent)
    slot.pointee = probeCallback
    body()
    slot.pointee = previous
    probeThread.store(0, ordering: .sequentiallyConsistent)
    return probeCount.load(ordering: .sequentiallyConsistent)
}

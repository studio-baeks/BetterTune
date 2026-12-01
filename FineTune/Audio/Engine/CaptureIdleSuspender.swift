// FineTune/Audio/Engine/CaptureIdleSuspender.swift
// BetterTune: idle suspension of one capture path (a bus generation or a legacy per-app tap).
//
// Why: coreaudiod takes a PreventUserIdleSystemSleep power assertion for every running IO
// context, and a tap aggregate runs IO (it carries input) for as long as it is started. So a
// started aggregate keeps the Mac from idle-sleeping even when everything it captures is
// silent. `kAudioHardwarePropertySleepingIsAllowed` does not lift that for tap aggregates
// (tried, reverted). The only lever is to stop the aggregate's IO proc while nothing plays.
//
// What this does:
// - `evaluate` (main actor, called about once a second by the owner) says when the path may
//   pause: every captured process has had `kAudioProcessPropertyIsRunningOutput == 0` for
//   `idleAfter` seconds and the owner reports nothing that must keep IO alive (`blocked`).
// - `pause` stops the IO proc and nothing else: aggregate, taps and DSP state stay alive.
// - A property listener on every captured process (and on the process list, for the bus's rest
//   tap, which captures every process that is not excluded) wakes the path as soon as one of
//   them starts running output. The wake runs on the listener queue and starts the IO proc
//   right there, without a main-actor hop.
//
// Trade-off (unavoidable): while IO is stopped, a `mutedWhenTapped` tap is not read, so the
// first moments of the next sound (listener to AudioDeviceStart, tens of milliseconds, plus the
// aggregate's own start-up) can play raw on the app's original device before the tap takes over.
// Apps that open their IO well before the first note (most players) are not affected; an app
// that starts IO and plays in the same instant may lose or double its first transient.
import AudioToolbox
import Foundation
import os

nonisolated final class CaptureIdleSuspender: @unchecked Sendable {
    /// Seconds of silence (no captured process running output) before the path pauses.
    static let defaultIdleAfter: TimeInterval = 10

    /// System daemons that keep an output stream open while silent (CoreSpeech holds one for
    /// voice trigger for hours). Watching them would keep the path awake forever; if one does
    /// play while the path is paused, that sound plays unprocessed, like any first sample.
    static let alwaysOnDaemonBundleIDs: Set<String> = ["com.apple.CoreSpeech"]

    private struct State {
        var paused = false
        var disposed = false
        var resumeFailed = false
        var epoch: UInt64 = 0
    }

    private struct Listening {
        var tokens: [AudioObjectID: HALListenerToken] = [:]
        var listToken: HALListenerToken?
    }

    private let hal: any AudioHAL
    private let captures: @Sendable (pid_t) -> Bool
    private let startIO: @Sendable () throws -> Void
    private let stopIO: @Sendable () throws -> Void
    private let onPausedChange: @Sendable (Bool) -> Void
    let idleAfter: TimeInterval

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let listening = OSAllocatedUnfairLock(initialState: Listening())
    /// Serialises IO transitions (start, stop, dispose). Never held by the audio thread.
    private let ioLock = NSLock()
    private let resyncLock = NSLock()
    private let queue = DispatchQueue(label: "capture-idle-wake", qos: .userInteractive)
    /// Main actor only (`evaluate`).
    nonisolated(unsafe) private var idleSince: TimeInterval?
    /// Epoch seen at the last tick (main actor only). A newer one means a listener woke the path.
    nonisolated(unsafe) private var lastEpoch: UInt64?

    /// - Parameters:
    ///   - captures: whether a process with this pid is read by the capture path.
    ///   - startIO / stopIO: start and stop the path's IO proc. Called under `ioLock`.
    ///   - onPausedChange: bookkeeping hook (resource box, sentinel heartbeat), called under
    ///     `ioLock` after each transition.
    init(
        hal: any AudioHAL, idleAfter: TimeInterval = CaptureIdleSuspender.defaultIdleAfter,
        captures: @escaping @Sendable (pid_t) -> Bool,
        startIO: @escaping @Sendable () throws -> Void, stopIO: @escaping @Sendable () throws -> Void,
        onPausedChange: @escaping @Sendable (Bool) -> Void = { _ in }
    ) {
        self.hal = hal
        self.idleAfter = idleAfter
        self.captures = captures
        self.startIO = startIO
        self.stopIO = stopIO
        self.onPausedChange = onPausedChange
        let address = Self.address(kAudioHardwarePropertyProcessObjectList)
        if let token = try? hal.addPropertyListener(object: .system, address: address, queue: queue, handler: { [weak self] _, _ in
            self?.resync()
        }) {
            listening.withLock { $0.listToken = token }
        }
        resync()
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    // MARK: State

    var isPaused: Bool { state.withLock { $0.paused } }
    /// A resume failed: the aggregate is stopped and the owner must rebuild the path.
    var resumeFailed: Bool { state.withLock { $0.resumeFailed } }
    var epoch: UInt64 { state.withLock { $0.epoch } }
    /// Number of processes with a listener (tests).
    var watchedProcessCount: Int { listening.withLock { $0.tokens.count } }

    // MARK: Decision (main actor)

    /// One idle check. `blocked` is the owner's reason to keep IO alive (switch in progress,
    /// internal source streaming, rebuild pending). Returns the epoch to pass to `pause` when
    /// the path should pause now.
    func evaluate(now: TimeInterval, blocked: Bool) -> UInt64? {
        if blocked || anyRunning() {
            idleSince = nil
            if isPaused { wake() }
            lastEpoch = epoch
            return nil
        }
        // A listener woke the path since the last tick: idle time counts from here.
        let e = epoch
        if let last = lastEpoch, last != e {
            lastEpoch = e
            idleSince = now
            return nil
        }
        lastEpoch = e
        let since = idleSince ?? now
        idleSince = since
        guard !isPaused, now - since >= idleAfter else { return nil }
        return epoch
    }

    /// Forgets the idle clock (the owner just rebuilt or switched the path).
    func resetIdleClock() { idleSince = nil; lastEpoch = epoch }

    /// True when some captured process runs output now.
    func anyRunning() -> Bool {
        let objects = listening.withLock { Array($0.tokens.keys) }
        return objects.contains { hal.processIsRunningOutput($0) }
    }

    // MARK: Transitions (any thread)

    /// Stops the IO proc when nothing woke the path since `epoch` was read. Blocks until the
    /// IO callback has returned, so call it off the main actor in production.
    @discardableResult
    func pause(epoch expected: UInt64) -> Bool {
        ioLock.lock()
        defer { ioLock.unlock() }
        let ok = state.withLock { !$0.disposed && !$0.paused && $0.epoch == expected }
        guard ok else { return false }
        do { try stopIO() } catch { return false }
        // A wake during stopIO saw paused == false and returned early: undo the stop here.
        let woken = state.withLock { $0.epoch != expected }
        if woken {
            do { try startIO() } catch {
                state.withLock { $0.paused = true; $0.resumeFailed = true }
                onPausedChange(true)
            }
            return false
        }
        state.withLock { $0.paused = true }
        onPausedChange(true)
        return true
    }

    /// Activity: starts the IO proc when paused. Safe from any thread, including the property
    /// listener queue. Always counts as activity, so a pause that was decided earlier loses.
    func wake() {
        let needsStart: Bool = state.withLock { s in
            s.epoch &+= 1
            return s.paused && !s.disposed
        }
        guard needsStart else { return }
        ioLock.lock()
        defer { ioLock.unlock() }
        guard state.withLock({ $0.paused && !$0.disposed }) else { return }
        do {
            try startIO()
            state.withLock { $0.paused = false }
            onPausedChange(false)
        } catch {
            state.withLock { $0.resumeFailed = true }
        }
    }

    /// Runs `body` while the path is paused and no wake can start the IO proc (a wake waits for
    /// `ioLock`), so state the audio thread owns can be read safely. False when not paused.
    func withPausedStable(_ body: () -> Void) -> Bool {
        ioLock.lock()
        defer { ioLock.unlock() }
        guard state.withLock({ $0.paused && !$0.disposed }) else { return false }
        body()
        return true
    }

    /// Ends the suspender: listeners go away and no later wake can start the IO proc (so a
    /// teardown that follows never races a resume). Does not change the IO state; when paused,
    /// `onPausedChange(true)` already told the owner the aggregate is not started.
    func dispose() {
        ioLock.lock()
        state.withLock { $0.disposed = true }
        ioLock.unlock()
        let (tokens, listToken) = listening.withLock { l -> ([HALListenerToken], HALListenerToken?) in
            defer { l = Listening() }
            return (Array(l.tokens.values), l.listToken)
        }
        for t in tokens { try? hal.removePropertyListener(t) }
        if let listToken { try? hal.removePropertyListener(listToken) }
    }

    // MARK: Listening

    /// Re-reads the process list: adds a listener on every captured process that has none,
    /// drops the ones that went away, and wakes the path when a new process already plays.
    func resync() {
        resyncLock.lock()
        defer { resyncLock.unlock() }
        guard !state.withLock({ $0.disposed }) else { return }
        var found: Set<AudioObjectID> = []
        for object in (try? hal.processIDs()) ?? [] {
            if let bundleID = hal.processBundleID(of: object), Self.alwaysOnDaemonBundleIDs.contains(bundleID) { continue }
            if let pid = try? hal.processPID(of: object), captures(pid) { found.insert(object) }
        }
        let want = found
        let (add, remove) = listening.withLock { l -> ([AudioObjectID], [HALListenerToken]) in
            let current = Set(l.tokens.keys)
            let gone = current.subtracting(want).compactMap { l.tokens.removeValue(forKey: $0) }
            return (want.subtracting(current).sorted(), gone)
        }
        for t in remove { try? hal.removePropertyListener(t) }
        var wakeNeeded = false
        for object in add {
            let address = Self.address(kAudioProcessPropertyIsRunningOutput)
            guard let token = try? hal.addPropertyListener(object: object, address: address, queue: queue, handler: { [weak self] _, _ in
                self?.processChanged(object)
            }) else { continue }
            let kept = listening.withLock { l -> Bool in
                if state.withLock({ $0.disposed }) { return false }
                l.tokens[object] = token
                return true
            }
            if !kept { try? hal.removePropertyListener(token); continue }
            if hal.processIsRunningOutput(object) { wakeNeeded = true }
        }
        if wakeNeeded { wake() }
    }

    private func processChanged(_ object: AudioObjectID) {
        if hal.processIsRunningOutput(object) { wake() }
    }
}

/// Wakes every registered suspender; BusInternalSource calls it when a producer starts streaming.
nonisolated final class CaptureIdleRegistry: @unchecked Sendable {
    private let items = OSAllocatedUnfairLock(initialState: [ObjectIdentifier: CaptureIdleSuspender]())

    func add(_ s: CaptureIdleSuspender) { items.withLock { $0[ObjectIdentifier(s)] = s } }
    func remove(_ s: CaptureIdleSuspender) { items.withLock { _ = $0.removeValue(forKey: ObjectIdentifier(s)) } }
    func wakeAll() {
        let all = items.withLock { Array($0.values) }
        for s in all { s.wake() }
    }
}

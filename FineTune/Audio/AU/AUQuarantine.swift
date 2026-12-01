// FineTune/Audio/AU/AUQuarantine.swift
// BetterTune: crash quarantine for Audio Unit plugins (design 9.6 item 2).
import Foundation
import Synchronization
import os

/// Marks a plugin as crashed when the app dies while the plugin is being instantiated or
/// rendered.
///
/// Before a third-party plugin is instantiated or first rendered, `begin` records
/// `{component, mode, phase, pid}` in `au-inflight.json`. `end` removes the record once the
/// plugin has rendered cleanly for a while (callers use `endAfterCleanRendering`, default
/// 3 s). At the next launch `recoverAtLaunch` finds records whose process is gone, which
/// means the app died inside the plugin, and moves those components to the quarantine
/// list (`au-quarantine.json`). A quarantined component is refused by `AUHost` until the
/// user releases it.
///
/// Apple built-in units are not tracked (`isTracked`). Records of a still-running second
/// BetterTune instance are left alone. Files are written atomically on the calling thread,
/// so call from a control thread, never from the audio thread.
final class AUQuarantine: @unchecked Sendable {
    enum Phase: String, Codable, Sendable { case instantiate, render }

    struct InflightEntry: Codable, Equatable, Sendable {
        var token: UUID
        var component: AUComponentID
        var mode: AUHostMode
        var phase: Phase
        var pid: Int32
        var startedAt: Date
    }

    struct QuarantineRecord: Codable, Equatable, Sendable {
        var component: AUComponentID
        var reason: String
        var date: Date
    }

    /// Handle returned by `begin`, passed back to `end`.
    struct Token: Hashable, Sendable {
        let id: UUID
    }

    static let inflightFileName = "au-inflight.json"
    static let quarantineFileName = "au-quarantine.json"

    /// `~/Library/Application Support/BetterTune`.
    static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("BetterTune", isDirectory: true)
    }

    private struct State {
        var inflight: [InflightEntry] = []
        var quarantined: [QuarantineRecord] = []
        var lastIOError: String?
    }

    private final class TimerBox: @unchecked Sendable {
        let item: DispatchWorkItem
        init(_ item: DispatchWorkItem) { self.item = item }
    }

    private struct InflightFile: Codable { var version = 1; var entries: [InflightEntry] }
    private struct QuarantineFile: Codable { var version = 1; var records: [QuarantineRecord] }

    private let directory: URL
    private let processID: Int32
    private let isProcessAlive: @Sendable (Int32) -> Bool
    private let state = Mutex(State())
    private let timers = Mutex([UUID: TimerBox]())
    /// Serialises snapshot + write so an older snapshot never overwrites a newer file.
    private let ioLock = Mutex(())
    private let logger = Logger(subsystem: "com.studiobaeks.BetterTune", category: "AUQuarantine")

    var inflightURL: URL { directory.appendingPathComponent(Self.inflightFileName) }
    var quarantineURL: URL { directory.appendingPathComponent(Self.quarantineFileName) }

    init(directory: URL = AUQuarantine.defaultDirectory,
         processID: Int32 = getpid(),
         isProcessAlive: @escaping @Sendable (Int32) -> Bool = { pid in
             pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
         }) {
        self.directory = directory
        self.processID = processID
        self.isProcessAlive = isProcessAlive
        let loadedInflight = Self.readInflight(from: directory.appendingPathComponent(Self.inflightFileName))
        let loadedQuarantine = Self.readQuarantine(from: directory.appendingPathComponent(Self.quarantineFileName))
        state.withLock {
            $0.inflight = loadedInflight
            $0.quarantined = loadedQuarantine
        }
    }

    /// Apple built-in units are trusted and never recorded.
    static func isTracked(_ component: AUComponentID) -> Bool { !component.isAppleBuiltIn }

    // MARK: Launch recovery

    /// Moves the components of stale in-flight records (owner process gone, not this
    /// process) to the quarantine list and drops those records. Returns the components that
    /// were newly quarantined, for the notification.
    @discardableResult
    func recoverAtLaunch() -> [AUComponentID] {
        let me = processID
        let alive = isProcessAlive
        let result: (newly: [AUComponentID], inflightChanged: Bool) = state.withLock { state in
            var newly: [AUComponentID] = []
            var kept: [InflightEntry] = []
            for entry in state.inflight {
                if entry.pid == me || alive(entry.pid) {
                    kept.append(entry)
                    continue
                }
                let alreadyListed = state.quarantined.contains { $0.component == entry.component }
                if !alreadyListed {
                    let what = entry.phase == .instantiate ? "instantiating" : "rendering"
                    state.quarantined.append(QuarantineRecord(component: entry.component,
                                                              reason: "BetterTune quit while \(what) this plugin (\(entry.mode.rawValue))",
                                                              date: Date()))
                    newly.append(entry.component)
                }
            }
            let changed = kept.count != state.inflight.count
            state.inflight = kept
            return (newly, changed)
        }
        if result.inflightChanged { persistInflight(); persistQuarantine() }
        if !result.newly.isEmpty {
            logger.error("quarantined after unclean exit: \(result.newly.map(\.fourCCString).joined(separator: ", "), privacy: .public)")
        }
        return result.newly
    }

    // MARK: Queries and manual control

    func isQuarantined(_ component: AUComponentID) -> Bool {
        state.withLock { $0.quarantined.contains { $0.component == component } }
    }

    var quarantinedRecords: [QuarantineRecord] { state.withLock { $0.quarantined } }
    var quarantinedComponents: [AUComponentID] { state.withLock { $0.quarantined.map(\.component) } }
    var inflightEntries: [InflightEntry] { state.withLock { $0.inflight } }
    var lastIOError: String? { state.withLock { $0.lastIOError } }

    /// Quarantines a component directly (for example after repeated auto-bypass).
    func quarantine(_ component: AUComponentID, reason: String) {
        guard Self.isTracked(component) else { return }
        let added = state.withLock { state -> Bool in
            guard !state.quarantined.contains(where: { $0.component == component }) else { return false }
            state.quarantined.append(QuarantineRecord(component: component, reason: reason, date: Date()))
            return true
        }
        if added { persistQuarantine() }
    }

    /// Re-enables a component. Returns whether it was quarantined.
    @discardableResult
    func release(_ component: AUComponentID) -> Bool {
        let removed = state.withLock { state -> Bool in
            let before = state.quarantined.count
            state.quarantined.removeAll { $0.component == component }
            return state.quarantined.count != before
        }
        if removed { persistQuarantine() }
        return removed
    }

    // MARK: In-flight records

    /// Records that `component` is about to be instantiated or rendered. Returns nil for
    /// untracked (Apple) components. The record is on disk before this returns.
    func begin(component: AUComponentID, mode: AUHostMode, phase: Phase) -> Token? {
        guard Self.isTracked(component) else { return nil }
        let entry = InflightEntry(token: UUID(), component: component, mode: mode, phase: phase,
                                  pid: processID, startedAt: Date())
        state.withLock { $0.inflight.append(entry) }
        persistInflight()
        return Token(id: entry.token)
    }

    /// Removes the record. Safe to call twice and with a token from `begin` that returned.
    func end(_ token: Token) {
        cancelTimer(for: token.id)
        let removed = state.withLock { state -> Bool in
            let before = state.inflight.count
            state.inflight.removeAll { $0.token == token.id }
            return state.inflight.count != before
        }
        if removed { persistInflight() }
    }

    /// Removes the record after `delay` (design: 3 s of clean rendering). `end` or a second
    /// call cancels the earlier timer.
    func endAfterCleanRendering(_ token: Token, delay: TimeInterval = 3) {
        let item = DispatchWorkItem { [weak self] in self?.end(token) }
        timers.withLock { timers in
            timers[token.id]?.item.cancel()
            timers[token.id] = TimerBox(item)
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0, delay), execute: item)
    }

    /// Drops every record this process owns and cancels the pending clean-render timers. Only for
    /// an orderly shutdown: a timer that never fires because the process exits would otherwise
    /// leave a stale record, and the next launch would quarantine a healthy plugin. A real crash
    /// never reaches this, so its records stay.
    func endAllOwned() {
        let me = processID
        timers.withLock { timers in
            for box in timers.values { box.item.cancel() }
            timers.removeAll()
        }
        let removed = state.withLock { state -> Bool in
            let before = state.inflight.count
            state.inflight.removeAll { $0.pid == me }
            return state.inflight.count != before
        }
        if removed { persistInflight() }
    }

    private func cancelTimer(for id: UUID) {
        timers.withLock { timers in
            timers[id]?.item.cancel()
            timers[id] = nil
        }
    }

    // MARK: Persistence

    private func persistInflight() {
        ioLock.withLock { _ in
            let entries = state.withLock { $0.inflight }
            write(InflightFile(entries: entries), to: inflightURL, removeIfEmpty: entries.isEmpty)
        }
    }

    private func persistQuarantine() {
        ioLock.withLock { _ in
            let records = state.withLock { $0.quarantined }
            write(QuarantineFile(records: records), to: quarantineURL, removeIfEmpty: records.isEmpty)
        }
    }

    private func write<T: Encodable>(_ value: T, to url: URL, removeIfEmpty: Bool) {
        do {
            if removeIfEmpty {
                if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
            } else {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                encoder.dateEncodingStrategy = .iso8601
                try encoder.encode(value).write(to: url, options: .atomic)
            }
            state.withLock { $0.lastIOError = nil }
        } catch {
            state.withLock { $0.lastIOError = String(describing: error) }
            logger.error("could not write \(url.lastPathComponent, privacy: .public): \(String(describing: error), privacy: .public)")
        }
    }

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    /// A corrupt or unreadable file reads as empty.
    private static func readInflight(from url: URL) -> [InflightEntry] {
        guard let data = try? Data(contentsOf: url),
              let file = try? decoder().decode(InflightFile.self, from: data) else { return [] }
        return file.entries
    }

    private static func readQuarantine(from url: URL) -> [QuarantineRecord] {
        guard let data = try? Data(contentsOf: url),
              let file = try? decoder().decode(QuarantineFile.self, from: data) else { return [] }
        return file.records
    }
}

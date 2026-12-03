// FineTune/Audio/HAL/BusAggregateName.swift
// pid-aware aggregate naming and the orphan-sweep decision (design §10.3). Pure functions.
import Foundation

/// Names of aggregates created by the bus engine: `BetterTune-bus-<pid>-<bus>-g<gen>`.
nonisolated enum BusAggregateName {
    static let legacyPrefix = "BetterTune-"
    static let busPrefix = "BetterTune-bus-"
    /// Direct-app meter aggregates: `BetterTune-meter-<owner pid>-<metered pid>`.
    static let meterPrefix = "BetterTune-meter-"

    /// What an aggregate's name says about who owns it.
    enum Kind: Equatable, Sendable {
        /// Created by the bus engine of process `pid`.
        case bus(pid: Int32, bus: String, generation: Int)
        /// Created by the Direct meter of process `ownerPID` (listen-only, unmuted).
        case meter(ownerPID: Int32, target: Int32)
        /// `BetterTune-` prefixed but not a well-formed bus name: legacy per-app aggregates
        /// (`BetterTune-<appid>`, `...-secondary`), test-signal aggregates, or a malformed
        /// bus name. Carries no owner information.
        case legacy
        /// Not ours.
        case foreign
    }

    /// Builds a bus aggregate name. The bus id is sanitised to `[A-Za-z0-9_]` (anything else
    /// becomes `_`; empty becomes `bus`) so parsing is unambiguous. Negative generations
    /// clamp to 0.
    static func make(pid: Int32, bus: BusID, generation: Int) -> String {
        "\(busPrefix)\(pid)-\(sanitize(bus.rawValue))-g\(max(0, generation))"
    }

    static func makeMeter(ownerPID: Int32, target: Int32) -> String {
        "\(meterPrefix)\(ownerPID)-\(target)"
    }

    static func sanitize(_ id: String) -> String {
        let cleaned = String(id.unicodeScalars.map { s -> Character in
            let isAlnum = (s.value >= 48 && s.value <= 57) || (s.value >= 65 && s.value <= 90) || (s.value >= 97 && s.value <= 122)
            return (isAlnum || s == "_") ? Character(s) : "_"
        })
        return cleaned.isEmpty ? "bus" : cleaned
    }

    /// Classifies an aggregate by name. Anything that starts with `BetterTune-bus-` but does
    /// not parse as `<pid>-<bus>-g<gen>` (pid > 0, non-empty bus, numeric generation) is
    /// `.legacy`, never a bus name with a guessed owner.
    static func classify(_ name: String) -> Kind {
        guard name.hasPrefix(legacyPrefix) else { return .foreign }
        if name.hasPrefix(meterPrefix) {
            let parts = name.dropFirst(meterPrefix.count).split(separator: "-", omittingEmptySubsequences: false)
            guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } }),
                  let owner = Int32(parts[0]), owner > 0, let target = Int32(parts[1]) else { return .legacy }
            return .meter(ownerPID: owner, target: target)
        }
        guard name.hasPrefix(busPrefix) else { return .legacy }

        let rest = name.dropFirst(busPrefix.count)
        guard let firstDash = rest.firstIndex(of: "-") else { return .legacy }
        let pidText = rest[rest.startIndex..<firstDash]
        guard !pidText.isEmpty, pidText.allSatisfy({ $0.isASCII && $0.isNumber }),
              let pid = Int32(pidText), pid > 0 else { return .legacy }

        let tail = rest[rest.index(after: firstDash)...]
        guard let genMarker = tail.range(of: "-g", options: .backwards) else { return .legacy }
        let bus = tail[tail.startIndex..<genMarker.lowerBound]
        let genText = tail[genMarker.upperBound...]
        guard !bus.isEmpty, !genText.isEmpty, genText.allSatisfy({ $0.isASCII && $0.isNumber }),
              let gen = Int(genText) else { return .legacy }
        return .bus(pid: pid, bus: String(bus), generation: gen)
    }
}

/// Decides which aggregates a launch-time sweep destroys.
nonisolated enum OrphanSweepPolicy {
    /// - Parameters:
    ///   - name: the aggregate's name.
    ///   - isPIDAlive: whether a process with that pid exists (see `ProcessLiveness`).
    ///   - otherInstanceRunning: whether another BetterTune instance (not this process) is
    ///     alive right now. Legacy names carry no pid, so this is the only way to avoid
    ///     destroying a live second instance's aggregates.
    ///   - ownPID: this process's pid. Its own bus aggregates are never orphans.
    static func shouldDestroy(
        name: String,
        ownPID: Int32,
        otherInstanceRunning: Bool,
        isPIDAlive: (Int32) -> Bool
    ) -> Bool {
        switch BusAggregateName.classify(name) {
        case .foreign:
            return false
        case .legacy:
            // Same behaviour as before (destroy leftovers), unless a second live instance
            // could own them.
            return !otherInstanceRunning
        case .bus(let pid, _, _):
            if pid == ownPID { return false }
            return !isPIDAlive(pid)
        case .meter(let owner, _):
            // An unmuted orphan is harmless, but it must not leak: same owner rule as a bus.
            if owner == ownPID { return false }
            return !isPIDAlive(owner)
        }
    }
}

/// Process liveness via `kill(pid, 0)`.
nonisolated enum ProcessLiveness {
    /// `kill(pid, 0) == 0` means alive; `EPERM` means it exists but belongs to someone else
    /// (alive); only `ESRCH` means gone. `pid <= 0` is never a valid owner (kill(0, ...)
    /// would address a whole process group), so it reports dead.
    static func isAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno != ESRCH
    }
}

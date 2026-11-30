// FineTune/Audio/Bus/PlannedTap.swift
// BetterTune: a planned device-stream tap (design section 3); the bus controller turns it into a HAL TapSpec. I5: every tap is
// scoped to a CaptureSourceUID; there is no initialiser without one.
import Foundation

nonisolated struct PlannedTap: Hashable, Sendable {
    nonisolated enum Scope: Hashable, Sendable {
        /// App tap: only these processes.
        case include([BusProcessID])
        /// Rest tap: everything except these processes (and optionally system daemons).
        case exclude([BusProcessID], excludesSystemDaemons: Bool)
    }

    let source: CaptureSourceUID
    let scope: Scope
    /// Source device clock differs from the bus clock.
    let driftCompensation: Bool
    /// Stream index on the source device (always the first output stream).
    let streamIndex: Int
    /// Every bus tap is `mutedWhenTapped`; there is deliberately no other value.
    var mutesWhenTapped: Bool { true }

    private init(source: CaptureSourceUID, scope: Scope, drift: Bool) {
        self.source = source
        self.scope = scope
        self.driftCompensation = drift
        self.streamIndex = 0
    }

    static func app(processes: [BusProcessID], source: CaptureSourceUID, drift: Bool) -> PlannedTap {
        PlannedTap(source: source, scope: .include(Array(Set(processes)).sorted()), drift: drift)
    }

    static func rest(
        excluding processes: [BusProcessID],
        excludesSystemDaemons: Bool,
        source: CaptureSourceUID
    ) -> PlannedTap {
        PlannedTap(
            source: source,
            scope: .exclude(Array(Set(processes)).sorted(), excludesSystemDaemons: excludesSystemDaemons),
            drift: false
        )
    }

    var isRest: Bool {
        if case .exclude = scope { return true }
        return false
    }

    var includedProcesses: [BusProcessID] {
        if case .include(let p) = scope { return p }
        return []
    }

    var excludedProcesses: [BusProcessID] {
        if case .exclude(let p, _) = scope { return p }
        return []
    }
}

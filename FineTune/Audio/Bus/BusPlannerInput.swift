// FineTune/Audio/Bus/BusPlannerInput.swift
// BetterTune: desired state handed to BusPlanner (design section 3).
import Foundation

typealias BusProcessID = Int32

/// Persistence identity of an app (not of a process).
nonisolated struct BusAppIdentity: Hashable, Comparable, Sendable, CustomStringConvertible {
    let rawValue: String
    init(_ rawValue: String) { self.rawValue = rawValue }
    static func < (l: Self, r: Self) -> Bool { l.rawValue < r.rawValue }
    var description: String { rawValue }
}

/// Transport class, ordered by how good a clock the device makes (best first).
nonisolated enum BusTransport: Int, Sendable, CaseIterable {
    case builtIn, wired, other, airPlay, bluetooth
}

nonisolated struct BusDeviceInfo: Hashable, Sendable {
    let uid: String
    var transport: BusTransport
    /// False for devices that must never be a capture source through the default-output rule.
    var isDefaultCandidate: Bool

    init(uid: String, transport: BusTransport = .other, isDefaultCandidate: Bool = true) {
        self.uid = uid
        self.transport = transport
        self.isDefaultCandidate = isDefaultCandidate
    }
}

nonisolated enum BusAppRoute: Hashable, Sendable {
    case followDefault
    case device(String)
    case deviceSet(Set<String>)

    /// The explicit device set, or nil for follow-default (an empty set also follows default).
    var explicitDevices: Set<String>? {
        switch self {
        case .followDefault: return nil
        case .device(let uid): return [uid]
        case .deviceSet(let set): return set.isEmpty ? nil : set
        }
    }
}

nonisolated struct BusGroupInput: Hashable, Sendable {
    var memberUIDs: [String]
    var clockUID: String?

    init(memberUIDs: [String], clockUID: String? = nil) {
        self.memberUIDs = memberUIDs
        self.clockUID = clockUID
    }
}

nonisolated struct BusAppInput: Hashable, Sendable {
    var identity: BusAppIdentity
    var processIDs: [BusProcessID]
    var route: BusAppRoute
    /// Device the app's processes currently play to; nil when unknown or silent.
    var playsToDeviceUID: String?
    /// Has persisted non-default settings (volume, EQ, AU chain, route).
    var isConfigured: Bool
    /// Produced audio recently (LRU).
    var hasRecentAudio: Bool
    /// User listed the app (used by listed-apps-only mode).
    var isListed: Bool

    init(
        identity: BusAppIdentity,
        processIDs: [BusProcessID],
        route: BusAppRoute = .followDefault,
        playsToDeviceUID: String? = nil,
        isConfigured: Bool = false,
        hasRecentAudio: Bool = false,
        isListed: Bool = false
    ) {
        self.identity = identity
        self.processIDs = processIDs
        self.route = route
        self.playsToDeviceUID = playsToDeviceUID
        self.isConfigured = isConfigured
        self.hasRecentAudio = hasRecentAudio
        self.isListed = isListed
    }
}

nonisolated struct BusPlannerInput: Hashable, Sendable {
    var devices: [BusDeviceInfo]
    var defaultOutputUID: String?
    var activeGroup: BusGroupInput?
    var apps: [BusAppInput]
    var directApps: Set<BusAppIdentity>
    var autoDirectApps: Set<BusAppIdentity>
    var performanceMode: Bool
    var listedAppsOnly: Bool
    var includeSystemSounds: Bool
    var protectedDevices: Set<String>

    init(
        devices: [BusDeviceInfo] = [],
        defaultOutputUID: String? = nil,
        activeGroup: BusGroupInput? = nil,
        apps: [BusAppInput] = [],
        directApps: Set<BusAppIdentity> = [],
        autoDirectApps: Set<BusAppIdentity> = [],
        performanceMode: Bool = false,
        listedAppsOnly: Bool = false,
        includeSystemSounds: Bool = true,
        protectedDevices: Set<String> = []
    ) {
        self.devices = devices
        self.defaultOutputUID = defaultOutputUID
        self.activeGroup = activeGroup
        self.apps = apps
        self.directApps = directApps
        self.autoDirectApps = autoDirectApps
        self.performanceMode = performanceMode
        self.listedAppsOnly = listedAppsOnly
        self.includeSystemSounds = includeSystemSounds
        self.protectedDevices = protectedDevices
    }
}

// FineTune/Models/OutputGroup.swift
// BetterTune: output groups play system audio on several devices at once, with
// per-member delay, trim and channel settings ("lanes").
import Foundation

/// How a lane maps the stereo source onto its device's stereo pair.
nonisolated enum LaneChannelMode: String, Codable, CaseIterable, Sendable {
    /// Left → left, right → right.
    case stereo
    /// Left and right swapped.
    case swapped
    /// (L + R) / 2 on both channels.
    case mono
    /// Source left on both channels (device placed as the left speaker).
    case leftOnly
    /// Source right on both channels (device placed as the right speaker).
    case rightOnly

    /// Raw value for lock-free storage on the audio thread.
    var index: UInt8 {
        switch self {
        case .stereo: 0
        case .swapped: 1
        case .mono: 2
        case .leftOnly: 3
        case .rightOnly: 4
        }
    }

    init(index: UInt8) {
        switch index {
        case 1: self = .swapped
        case 2: self = .mono
        case 3: self = .leftOnly
        case 4: self = .rightOnly
        default: self = .stereo
        }
    }
}

/// A balance checkpoint: the member's trim at one group volume.
nonisolated struct TrimPoint: Codable, Equatable, Hashable, Sendable {
    /// Group volume as a slider fraction (0…1).
    var level: Double
    var trimDB: Float

    /// Points closer than this are one checkpoint.
    static let mergeDistance: Double = 0.04
}

/// One device inside an output group and its lane settings.
nonisolated struct GroupMember: Codable, Equatable, Hashable, Identifiable, Sendable {
    static let maxDelayMs: Double = 1000
    static let minTrimDB: Float = -24
    static let maxTrimDB: Float = 6

    var deviceUID: String
    /// When false, the group stays available while this device is disconnected.
    var isRequired: Bool = true
    /// Extra delay added to this device, in milliseconds (0…1000).
    var delayMs: Double = 0
    /// Level trim in dB (−24…+6).
    var trimDB: Float = 0
    /// Balance checkpoints along the group volume, sorted by level. Empty = flat `trimDB`.
    var trimPoints: [TrimPoint] = []
    var channelMode: LaneChannelMode = .stereo
    var invertPolarity: Bool = false
    var isMuted: Bool = false
    /// Last known device name, shown while the device is disconnected.
    var deviceName: String?
    /// This member's EQ while the group plays; the device's own EQ applies outside the group.
    var eq: EQSettings = EQSettings(isEnabled: false)

    var id: String { deviceUID }

    init(
        deviceUID: String,
        isRequired: Bool = true,
        delayMs: Double = 0,
        trimDB: Float = 0,
        trimPoints: [TrimPoint] = [],
        channelMode: LaneChannelMode = .stereo,
        invertPolarity: Bool = false,
        isMuted: Bool = false,
        deviceName: String? = nil,
        eq: EQSettings = EQSettings(isEnabled: false)
    ) {
        self.deviceUID = deviceUID
        self.deviceName = deviceName
        self.isRequired = isRequired
        self.delayMs = Self.clampDelay(delayMs)
        self.trimDB = Self.clampTrim(trimDB)
        self.trimPoints = Self.normalized(trimPoints)
        self.channelMode = channelMode
        self.invertPolarity = invertPolarity
        self.isMuted = isMuted
        self.eq = eq
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deviceUID = try c.decode(String.self, forKey: .deviceUID)
        isRequired = try c.decodeIfPresent(Bool.self, forKey: .isRequired) ?? true
        delayMs = Self.clampDelay(try c.decodeIfPresent(Double.self, forKey: .delayMs) ?? 0)
        trimDB = Self.clampTrim(try c.decodeIfPresent(Float.self, forKey: .trimDB) ?? 0)
        trimPoints = Self.normalized((try? c.decodeIfPresent([TrimPoint].self, forKey: .trimPoints)) ?? [])
        channelMode = (try? c.decodeIfPresent(LaneChannelMode.self, forKey: .channelMode)) ?? .stereo
        invertPolarity = try c.decodeIfPresent(Bool.self, forKey: .invertPolarity) ?? false
        isMuted = try c.decodeIfPresent(Bool.self, forKey: .isMuted) ?? false
        deviceName = try c.decodeIfPresent(String.self, forKey: .deviceName)
        // Groups saved before member EQ existed carry none: off.
        eq = (try? c.decodeIfPresent(EQSettings.self, forKey: .eq)) ?? EQSettings(isEnabled: false)
    }

    static func clampDelay(_ ms: Double) -> Double {
        guard ms.isFinite else { return 0 }
        return min(max(ms, 0), maxDelayMs)
    }

    static func clampTrim(_ db: Float) -> Float {
        guard db.isFinite else { return 0 }
        return min(max(db, minTrimDB), maxTrimDB)
    }

    /// Sorted, finite, clamped points.
    static func normalized(_ points: [TrimPoint]) -> [TrimPoint] {
        points
            .filter { $0.level.isFinite && $0.trimDB.isFinite }
            .map { TrimPoint(level: min(max($0.level, 0), 1), trimDB: clampTrim($0.trimDB)) }
            .sorted { $0.level < $1.level }
    }

    /// Trim at a group volume: `trimDB` without points, the point's value with one, else
    /// linear between neighbours and linear beyond the two outermost points. Clamped.
    func effectiveTrimDB(atLevel level: Double) -> Float {
        guard !trimPoints.isEmpty else { return trimDB }
        guard trimPoints.count > 1, level.isFinite else { return Self.clampTrim(trimPoints[0].trimDB) }
        var lo = 0
        if level >= trimPoints[trimPoints.count - 1].level {
            lo = trimPoints.count - 2
        } else if level > trimPoints[0].level {
            lo = trimPoints.lastIndex { $0.level <= level } ?? 0
        }
        let a = trimPoints[lo], b = trimPoints[lo + 1]
        let span = b.level - a.level
        guard span > 1e-9 else { return Self.clampTrim(a.trimDB) }
        let t = Float((level - a.level) / span)
        return Self.clampTrim(a.trimDB + (b.trimDB - a.trimDB) * t)
    }

    /// Auto-key: stores `db` at `level`, replacing a point within the merge distance.
    /// Without points `trimDB` is the base value and also follows the edit.
    mutating func setTrim(_ db: Float, atLevel level: Double) {
        let db = Self.clampTrim(db)
        if trimPoints.isEmpty { trimDB = db }
        let level = min(max(level.isFinite ? level : 1, 0), 1)
        if let i = trimPoints.indices.min(by: { abs(trimPoints[$0].level - level) < abs(trimPoints[$1].level - level) }),
           abs(trimPoints[i].level - level) <= TrimPoint.mergeDistance {
            trimPoints[i].trimDB = db
        } else {
            trimPoints.append(TrimPoint(level: level, trimDB: db))
            trimPoints.sort { $0.level < $1.level }
        }
    }

    /// Drops the checkpoints and keeps the trim at `level` as the flat value.
    mutating func resetTrimPoints(keepingLevel level: Double) {
        trimDB = effectiveTrimDB(atLevel: level)
        trimPoints = []
    }

    /// Linear gain for `trimDB`.
    var trimGain: Float { powf(10, trimDB / 20) }

    /// Linear gain for the effective trim at a group volume.
    func trimGain(atLevel level: Double?) -> Float {
        guard let level else { return trimGain }
        return powf(10, effectiveTrimDB(atLevel: level) / 20)
    }
}

/// What happens when a member of the active group disconnects.
nonisolated enum MemberLossPolicy: String, Codable, CaseIterable, Sendable {
    /// Keep playing when an optional member leaves. A required member leaving always turns
    /// the group off, because the group is no longer available.
    case continueWithRemaining
    /// Turn the group off when any member leaves.
    case deactivate
}

/// A named set of output devices that plays system audio simultaneously.
nonisolated struct OutputGroup: Codable, Equatable, Hashable, Identifiable, Sendable {
    var id: UUID
    var name: String
    /// SF Symbol name; nil uses the default group icon.
    var iconSymbol: String?
    var members: [GroupMember]
    /// Clock (and macOS default output) device. nil picks one automatically.
    var clockDeviceUID: String?
    var onMemberLoss: MemberLossPolicy = .continueWithRemaining
    /// Route system sounds (alerts) to every member too.
    var includeSystemSounds: Bool = true
    /// Turn this group on by itself when all required members are connected.
    var autoActivate: Bool = true

    static let defaultIconSymbol = "hifispeaker.2.fill"

    /// How a group appears in the output priority order (next to device UIDs).
    static let priorityEntryPrefix = "group:"
    static func priorityEntry(for id: UUID) -> String { priorityEntryPrefix + id.uuidString }
    var priorityEntry: String { Self.priorityEntry(for: id) }
    /// The group id behind a priority entry, nil for a device UID.
    static func id(fromPriorityEntry entry: String) -> UUID? {
        guard entry.hasPrefix(priorityEntryPrefix) else { return nil }
        return UUID(uuidString: String(entry.dropFirst(priorityEntryPrefix.count)))
    }

    init(
        id: UUID = UUID(),
        name: String,
        iconSymbol: String? = nil,
        members: [GroupMember],
        clockDeviceUID: String? = nil,
        onMemberLoss: MemberLossPolicy = .continueWithRemaining,
        includeSystemSounds: Bool = true,
        autoActivate: Bool = true
    ) {
        self.id = id
        self.name = name
        self.iconSymbol = iconSymbol
        self.members = Self.uniqueMembers(members)
        self.clockDeviceUID = clockDeviceUID
        self.onMemberLoss = onMemberLoss
        self.includeSystemSounds = includeSystemSounds
        self.autoActivate = autoActivate
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        iconSymbol = try c.decodeIfPresent(String.self, forKey: .iconSymbol)
        members = Self.uniqueMembers((try? c.decodeIfPresent(LossyArray<GroupMember>.self, forKey: .members))?.elements ?? [])
        clockDeviceUID = try c.decodeIfPresent(String.self, forKey: .clockDeviceUID)
        onMemberLoss = (try? c.decodeIfPresent(MemberLossPolicy.self, forKey: .onMemberLoss)) ?? .continueWithRemaining
        includeSystemSounds = try c.decodeIfPresent(Bool.self, forKey: .includeSystemSounds) ?? true
        autoActivate = try c.decodeIfPresent(Bool.self, forKey: .autoActivate) ?? true
    }

    private static func uniqueMembers(_ members: [GroupMember]) -> [GroupMember] {
        var seen = Set<String>()
        return members.filter { seen.insert($0.deviceUID).inserted }
    }

    var memberUIDs: [String] { members.map(\.deviceUID) }

    func member(for deviceUID: String) -> GroupMember? {
        members.first { $0.deviceUID == deviceUID }
    }

    /// All required members are connected and at least one member is connected.
    func isAvailable(isConnected: (String) -> Bool) -> Bool {
        let connected = members.filter { isConnected($0.deviceUID) }
        guard !connected.isEmpty else { return false }
        return members.allSatisfy { !$0.isRequired || isConnected($0.deviceUID) }
    }

    /// Picks the clock device among connected members.
    ///
    /// Order: the explicit `clockDeviceUID` if connected, then a built-in device,
    /// then any non-Bluetooth device, then the first connected member. Bluetooth is
    /// last because a Bluetooth clock makes wired members drift-correct against a
    /// jittery clock (FineTune discussion #469).
    func resolvedClockUID(
        isConnected: (String) -> Bool,
        isBuiltIn: (String) -> Bool,
        isBluetooth: (String) -> Bool
    ) -> String? {
        let connected = memberUIDs.filter(isConnected)
        guard !connected.isEmpty else { return nil }
        if let explicit = clockDeviceUID, connected.contains(explicit) { return explicit }
        if let builtIn = connected.first(where: isBuiltIn) { return builtIn }
        if let wired = connected.first(where: { !isBluetooth($0) }) { return wired }
        return connected[0]
    }

    /// Delays that line every member up with the slowest one: each member waits for the
    /// difference between the largest reported latency and its own, rounded to 0.1 ms.
    static func alignmentDelays(reportedLatencyMs: [String: Double]) -> [String: Double] {
        let usable = reportedLatencyMs.filter { $0.value.isFinite && $0.value >= 0 }
        guard let slowest = usable.values.max() else { return [:] }
        return usable.mapValues { GroupMember.clampDelay(((slowest - $0) * 10).rounded() / 10) }
    }

    /// Connected member UIDs with the clock device first, then members in group order.
    func resolvedOutputUIDs(
        isConnected: (String) -> Bool,
        isBuiltIn: (String) -> Bool,
        isBluetooth: (String) -> Bool
    ) -> [String] {
        guard let clock = resolvedClockUID(isConnected: isConnected, isBuiltIn: isBuiltIn, isBluetooth: isBluetooth) else {
            return []
        }
        return [clock] + memberUIDs.filter { $0 != clock && isConnected($0) }
    }
}

/// Everything a lane needs to know about its device, resolved by the engine.
nonisolated struct LaneSettings: Equatable, Sendable {
    var delayMs: Double = 0
    /// Linear gain: trim × device software volume (if software tier) × mute.
    var gain: Float = 1
    var channelMode: LaneChannelMode = .stereo
    var invertPolarity: Bool = false
    var deviceEQ: EQSettings = EQSettings(isEnabled: false)
    var autoEQProfile: AutoEQProfile?
    var autoEQPreampEnabled: Bool = true
    var loudnessCompensationEnabled: Bool = false
    /// Listening-level estimate for loudness compensation (master × device volume).
    var loudnessVolume: Float = 1

    static let neutral = LaneSettings()
}

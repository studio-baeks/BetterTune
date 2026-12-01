// FineTune/Audio/AU/AUSlotState.swift
// BetterTune: persisted model of one Audio Unit chain slot (design 9.1 and 9.4).
import Foundation

/// What is stored for one slot of an AU chain. A missing plugin keeps its state as a
/// disabled placeholder and is never dropped silently.
///
/// Decoding is tolerant: every field except the component identity has a default, and
/// unknown keys are ignored, so older and newer builds can read each other's files.
struct AUSlotState: Codable, Equatable, Identifiable, Sendable {
    static let schemaVersion = 1

    var id: UUID
    var component: AUComponentID
    var name: String
    var manufacturerName: String
    var version: String
    /// Binary plist of `AUAudioUnit.fullState`, nil until the plugin has been configured.
    var fullState: Data?
    /// User bypass. A bypassed slot keeps its latency in the budget (design 6.4).
    var isBypassed: Bool
    /// Disabled slots (quarantined, faulted or missing plugin) pass audio through.
    var isEnabled: Bool
    var mode: AUHostMode
    /// Latency last reported by the plugin, kept so a placeholder or a bypassed slot that
    /// has not been instantiated yet holds its place in the latency budget.
    var latencyFrames: Int

    init(id: UUID = UUID(),
         component: AUComponentID,
         name: String = "",
         manufacturerName: String = "",
         version: String = "",
         fullState: Data? = nil,
         isBypassed: Bool = false,
         isEnabled: Bool = true,
         mode: AUHostMode = .automatic,
         latencyFrames: Int = 0) {
        self.id = id
        self.component = component
        self.name = name
        self.manufacturerName = manufacturerName
        self.version = version
        self.fullState = fullState
        self.isBypassed = isBypassed
        self.isEnabled = isEnabled
        self.mode = mode
        self.latencyFrames = max(0, latencyFrames)
    }

    init(info: AUPluginInfo, mode: AUHostMode = .automatic) {
        self.init(component: info.id,
                  name: info.name,
                  manufacturerName: info.manufacturerName,
                  version: info.versionString,
                  mode: mode)
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, id, component, name, manufacturerName, version, fullState
        case isBypassed, isEnabled, mode, latencyFrames
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        component = try c.decode(AUComponentID.self, forKey: .component)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        manufacturerName = try c.decodeIfPresent(String.self, forKey: .manufacturerName) ?? ""
        version = try c.decodeIfPresent(String.self, forKey: .version) ?? ""
        fullState = try c.decodeIfPresent(Data.self, forKey: .fullState)
        isBypassed = try c.decodeIfPresent(Bool.self, forKey: .isBypassed) ?? false
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        // An unknown mode string from a newer build falls back to automatic.
        let rawMode = try c.decodeIfPresent(String.self, forKey: .mode)
        mode = rawMode.flatMap(AUHostMode.init(rawValue:)) ?? .automatic
        latencyFrames = max(0, try c.decodeIfPresent(Int.self, forKey: .latencyFrames) ?? 0)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(Self.schemaVersion, forKey: .schemaVersion)
        try c.encode(id, forKey: .id)
        try c.encode(component, forKey: .component)
        try c.encode(name, forKey: .name)
        try c.encode(manufacturerName, forKey: .manufacturerName)
        try c.encode(version, forKey: .version)
        try c.encodeIfPresent(fullState, forKey: .fullState)
        try c.encode(isBypassed, forKey: .isBypassed)
        try c.encode(isEnabled, forKey: .isEnabled)
        try c.encode(mode, forKey: .mode)
        try c.encode(latencyFrames, forKey: .latencyFrames)
    }
}

/// An ordered chain of slots as stored in settings (one per app, device or bus master).
struct AUChainState: Codable, Equatable, Sendable {
    /// Same limit as `AUChain.maxSlots`.
    static let maxSlots = 8

    var slots: [AUSlotState]

    init(slots: [AUSlotState] = []) {
        self.slots = slots
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decoded = try c.decodeIfPresent([LossyBox].self, forKey: .slots)?.compactMap(\.value) ?? []
        slots = Self.normalized(decoded)
    }

    /// Caps to `maxSlots` and re-mints duplicate slot ids (hand-edited files would break lookup by id).
    static func normalized(_ slots: [AUSlotState]) -> [AUSlotState] {
        var decoded = slots
        if decoded.count > maxSlots { decoded.removeLast(decoded.count - maxSlots) }
        var seen = Set<UUID>()
        for index in decoded.indices where !seen.insert(decoded[index].id).inserted {
            decoded[index].id = UUID()
        }
        return decoded
    }

    /// A bare slot array as stored per location; undecodable slots are skipped, the rest is normalized.
    struct LossyChain: Decodable {
        /// nil when the value is not an array at all.
        let slots: [AUSlotState]?
        init(from decoder: Decoder) throws {
            let boxes = try? decoder.singleValueContainer().decode([LossyBox].self)
            slots = boxes.map { AUChainState.normalized($0.compactMap(\.value)) }
        }
    }

    private enum CodingKeys: String, CodingKey { case slots }

    /// Decodes one slot or yields nil, so a single corrupt entry does not drop the chain.
    private struct LossyBox: Decodable {
        let value: AUSlotState?
        init(from decoder: Decoder) throws {
            value = try? AUSlotState(from: decoder)
        }
    }
}

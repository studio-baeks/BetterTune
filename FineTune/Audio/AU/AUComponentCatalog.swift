// FineTune/Audio/AU/AUComponentCatalog.swift
// BetterTune: discovery of installed effect Audio Units (design section 9.1).
import AVFoundation
import AudioToolbox
import Foundation

/// Identity of an Audio Unit component: the (type, subtype, manufacturer) triple.
/// Persisted with the slot so a plugin can be found again after a relaunch.
struct AUComponentID: Hashable, Codable, Sendable {
    var type: UInt32
    var subType: UInt32
    var manufacturer: UInt32

    init(type: UInt32, subType: UInt32, manufacturer: UInt32) {
        self.type = type
        self.subType = subType
        self.manufacturer = manufacturer
    }

    init(_ description: AudioComponentDescription) {
        self.init(type: description.componentType,
                  subType: description.componentSubType,
                  manufacturer: description.componentManufacturer)
    }

    /// Four-character codes, `"appl"` style.
    init(type: String, subType: String, manufacturer: String) {
        self.init(type: Self.code(type), subType: Self.code(subType), manufacturer: Self.code(manufacturer))
    }

    var componentDescription: AudioComponentDescription {
        AudioComponentDescription(componentType: type,
                                  componentSubType: subType,
                                  componentManufacturer: manufacturer,
                                  componentFlags: 0,
                                  componentFlagsMask: 0)
    }

    /// `aufx/dely/appl`, for logs and the quarantine file.
    var fourCCString: String {
        "\(Self.string(type))/\(Self.string(subType))/\(Self.string(manufacturer))"
    }

    var isAppleBuiltIn: Bool { manufacturer == Self.appleManufacturer }
    var isEffect: Bool { type == kAudioUnitType_Effect || type == kAudioUnitType_MusicEffect }

    static let appleManufacturer = code("appl")

    static func code(_ s: String) -> UInt32 {
        var value: UInt32 = 0
        var count = 0
        for byte in s.utf8 where count < 4 {
            value = (value << 8) | UInt32(byte)
            count += 1
        }
        while count < 4 { value <<= 8; count += 1 }
        return value
    }

    static func string(_ code: UInt32) -> String {
        let bytes = [UInt8((code >> 24) & 0xFF), UInt8((code >> 16) & 0xFF),
                     UInt8((code >> 8) & 0xFF), UInt8(code & 0xFF)]
        let printable = bytes.map { $0 >= 0x20 && $0 < 0x7F ? Character(UnicodeScalar($0)) : "?" }
        return String(printable)
    }
}

/// Where a plugin is loaded. Design 9.1: Apple built-ins in process, AUv3 extensions out of
/// process, third-party AUv2 out of process unless the user opts in to in-process.
enum AUHostMode: String, Codable, Sendable, CaseIterable {
    case automatic
    case inProcess
    case outOfProcess
}

/// One installed effect plugin, as the plugin list shows it.
struct AUPluginInfo: Hashable, Identifiable, Sendable {
    var id: AUComponentID
    var name: String
    var manufacturerName: String
    var versionString: String
    var version: UInt32
    var isV3: Bool
    var isMusicEffect: Bool
    var isSandboxSafe: Bool
    /// The component can be instantiated in the host process (every AUv2, AUv3 only with
    /// `kAudioComponentFlag_CanLoadInProcess`).
    var canLoadInProcess: Bool
    /// The component can be instantiated in the system's AU host service. AUv3 extensions
    /// always run there; AUv2 is attempted by the system and may fail (design E9).
    var canLoadOutOfProcess: Bool

    var isAppleBuiltIn: Bool { id.isAppleBuiltIn }

    /// Mode `automatic` resolves to for this plugin (design 9.1 trust policy): Apple
    /// built-ins in process, everything else out of process. A third-party plugin that the
    /// system cannot run out of process fails to instantiate rather than silently loading
    /// into BetterTune; in-process is a per-plugin opt-in.
    var defaultMode: AUHostMode {
        isAppleBuiltIn && canLoadInProcess ? .inProcess : .outOfProcess
    }

    /// Resolves `automatic`; an explicit choice is kept as is.
    func resolvedMode(_ requested: AUHostMode) -> AUHostMode {
        requested == .automatic ? defaultMode : requested
    }
}

/// Raw data of one installed component. `AUComponentSource` produces these; tests feed fakes.
struct AUComponentRecord: Sendable {
    var description: AudioComponentDescription
    var name: String
    var manufacturerName: String
    var versionString: String
    var version: UInt32
    var isSandboxSafe: Bool
}

protocol AUComponentSource: Sendable {
    func components(matching description: AudioComponentDescription) -> [AUComponentRecord]
}

/// Reads the system's component list through `AVAudioUnitComponentManager`.
struct SystemAUComponentSource: AUComponentSource {
    func components(matching description: AudioComponentDescription) -> [AUComponentRecord] {
        AVAudioUnitComponentManager.shared().components(matching: description).map {
            AUComponentRecord(description: $0.audioComponentDescription,
                              name: $0.name,
                              manufacturerName: $0.manufacturerName,
                              versionString: $0.versionString,
                              version: UInt32(truncatingIfNeeded: $0.version),
                              isSandboxSafe: $0.isSandboxSafe)
        }
    }
}

/// Discovers installed effect (`aufx`) and music-effect (`aumf`) Audio Units.
///
/// Instruments, generators, MIDI processors and units flagged unsearchable never appear.
/// Scanning only reads component metadata; it never instantiates a plugin.
struct AUComponentCatalog: Sendable {
    let source: any AUComponentSource

    init(source: any AUComponentSource = SystemAUComponentSource()) {
        self.source = source
    }

    /// Plugins sorted by name (case-insensitive), then manufacturer. Duplicate identities
    /// collapse to the first record.
    func scan() -> [AUPluginInfo] {
        var seen = Set<AUComponentID>()
        var result: [AUPluginInfo] = []
        for type in [kAudioUnitType_Effect, kAudioUnitType_MusicEffect] {
            let wildcard = AudioComponentDescription(componentType: type, componentSubType: 0,
                                                     componentManufacturer: 0, componentFlags: 0,
                                                     componentFlagsMask: 0)
            for record in source.components(matching: wildcard) {
                let id = AUComponentID(record.description)
                guard id.isEffect,
                      record.description.componentFlags & AudioComponentFlags.unsearchable.rawValue == 0,
                      seen.insert(id).inserted else { continue }
                result.append(Self.makeInfo(id: id, record: record))
            }
        }
        return result.sorted {
            let order = $0.name.localizedCaseInsensitiveCompare($1.name)
            if order != .orderedSame { return order == .orderedAscending }
            return $0.manufacturerName.localizedCaseInsensitiveCompare($1.manufacturerName) == .orderedAscending
        }
    }

    func info(for id: AUComponentID) -> AUPluginInfo? {
        scan().first { $0.id == id }
    }

    static func makeInfo(id: AUComponentID, record: AUComponentRecord) -> AUPluginInfo {
        let flags = record.description.componentFlags
        let isV3 = flags & AudioComponentFlags.isV3AudioUnit.rawValue != 0
        let canInProcess = !isV3 || flags & AudioComponentFlags.canLoadInProcess.rawValue != 0
        return AUPluginInfo(id: id,
                            name: record.name,
                            manufacturerName: record.manufacturerName,
                            versionString: record.versionString,
                            version: record.version,
                            isV3: isV3,
                            isMusicEffect: id.type == kAudioUnitType_MusicEffect,
                            isSandboxSafe: record.isSandboxSafe,
                            canLoadInProcess: canInProcess,
                            canLoadOutOfProcess: isV3 || record.isSandboxSafe)
    }
}

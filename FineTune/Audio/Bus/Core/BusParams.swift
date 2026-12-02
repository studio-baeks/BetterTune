// FineTune/Audio/Bus/Core/BusParams.swift
// BetterTune: parameter model of the bus DSP core. `AppDSPState` and friends live on the main
// actor in `BusParamStore`; the audio thread only ever sees the POD blocks below.
import Foundation

/// Everything one strip needs per block, as a plain-old-data snapshot (TripleBuffer payload).
nonisolated struct StripParams: BitwiseCopyable, Sendable {
    /// Sanity ceilings; the UI limits are far lower.
    static let maxLinearGain: Float = 16

    var volume: Float
    var boost: Float
    /// 0...1, set by the generation (warm-up, quarantine); multiplies the strip gain.
    var gate: Float
    var isMuted: Bool
    /// -1 (left) ... +1 (right).
    var balance: Float
    var eq: BusEQBlock
    var leveler: LoudnessEqualizerSettings

    static let unity = StripParams(
        volume: 1, boost: 1, gate: 1, isMuted: false, balance: 0, eq: .off, leveler: LoudnessEqualizerSettings())

    /// Linear gain the strip ramps to: volume x boost x mute x gate.
    var targetGain: Float {
        guard !isMuted else { return 0 }
        return Self.clean(volume, default: 1) * Self.clean(boost, default: 1) * Self.clean(gate, default: 1)
    }

    private static func clean(_ x: Float, default fallback: Float) -> Float {
        guard x.isFinite else { return fallback }
        return min(max(x, 0), maxLinearGain)
    }
}

/// Master chain snapshot.
nonisolated struct MasterParams: BitwiseCopyable, Sendable {
    /// Master volume x group master volume, linear.
    var gain: Float
    var isMuted: Bool
    var eq: BusEQBlock
    var leveler: LoudnessEqualizerSettings

    static let unity = MasterParams(gain: 1, isMuted: false, eq: .off, leveler: LoudnessEqualizerSettings())

    var targetGain: Float {
        guard !isMuted, gain.isFinite else { return 0 }
        return min(max(gain, 0), StripParams.maxLinearGain)
    }
}

/// Persistent DSP state of one app (keyed by app identity, design 7.4). Survives rebuilds:
/// a new generation's core clones it from the store.
nonisolated struct AppDSPState: Equatable, Sendable {
    var volume: Float = 1
    var boost: Float = 1
    var isMuted = false
    /// -1 (left) ... +1 (right).
    var balance: Float = 0
    var eq = EQSettings(isEnabled: false)
    var leveler = LoudnessEqualizerSettings()
    /// Descriptors of the app's Audio Unit chain; the live chain is attached to the core.
    var auChain = AUChainState()

    func stripParams(sampleRate: Double, gate: Float = 1) -> StripParams {
        StripParams(
            volume: volume, boost: boost, gate: gate, isMuted: isMuted,
            balance: LaneProcessor.sanitizedBalance(balance),
            eq: BusEQBlock(settings: eq, sampleRate: sampleRate),
            leveler: leveler)
    }
}

/// Persistent DSP state of the bus master (design 4.3).
nonisolated struct MasterDSPState: Equatable, Sendable {
    var volume: Float = 1
    /// Group master volume (output groups), multiplied into the master gain.
    var groupVolume: Float = 1
    var isMuted = false
    var eq = EQSettings(isEnabled: false)
    var leveler = LoudnessEqualizerSettings()
    var auChain = AUChainState()

    func masterParams(sampleRate: Double) -> MasterParams {
        MasterParams(
            gain: (volume.isFinite ? volume : 1) * (groupVolume.isFinite ? groupVolume : 1),
            isMuted: isMuted,
            eq: BusEQBlock(settings: eq, sampleRate: sampleRate),
            leveler: leveler)
    }
}

/// Persistent DSP state of one output device lane.
nonisolated struct LaneDSPState: Equatable, Sendable {
    var settings = LaneSettings.neutral
    var balance: Float = 0
    var auChain = AUChainState()
}

/// Main-actor owner of the DSP parameters. Every live `BusCore` registers here and receives
/// each change as a lock-free snapshot; a core built for a new generation starts from the
/// current values (design 7.4: "a new core re-binds by identity").
@MainActor
final class BusParamStore {
    /// Identity of the rest strip (system sounds and unslotted apps).
    nonisolated static let restIdentity = BusAppIdentity("__rest__")

    private(set) var apps: [BusAppIdentity: AppDSPState] = [:]
    private(set) var master = MasterDSPState()
    private(set) var lanes: [String: LaneDSPState] = [:]

    private struct WeakCore { weak var core: BusCore? }
    private var cores: [WeakCore] = []

    init() {}

    // MARK: Reads

    func app(_ identity: BusAppIdentity) -> AppDSPState { apps[identity] ?? AppDSPState() }
    func lane(_ deviceUID: String) -> LaneDSPState { lanes[deviceUID] ?? LaneDSPState() }

    var attachedCoreCount: Int {
        cores.removeAll { $0.core == nil }
        return cores.count
    }

    // MARK: Writes (each publishes to every attached core)

    func updateApp(_ identity: BusAppIdentity, _ change: (inout AppDSPState) -> Void) {
        var state = app(identity)
        change(&state)
        apps[identity] = state
        forEachCore { $0.applyApp(identity, state) }
    }

    func updateMaster(_ change: (inout MasterDSPState) -> Void) {
        change(&master)
        let state = master
        forEachCore { $0.applyMaster(state) }
    }

    func updateLane(_ deviceUID: String, _ change: (inout LaneDSPState) -> Void) {
        var state = lane(deviceUID)
        change(&state)
        lanes[deviceUID] = state
        forEachCore { $0.applyLane(deviceUID, state) }
    }

    /// Drops an app's persisted state (the user removed the app).
    func forgetApp(_ identity: BusAppIdentity) {
        apps.removeValue(forKey: identity)
    }

    // MARK: Core registry

    func attach(_ core: BusCore) {
        cores.removeAll { $0.core == nil }
        if !cores.contains(where: { $0.core === core }) { cores.append(WeakCore(core: core)) }
    }

    func detach(_ core: BusCore) {
        cores.removeAll { $0.core == nil || $0.core === core }
    }

    private func forEachCore(_ body: (BusCore) -> Void) {
        cores.removeAll { $0.core == nil }
        for entry in cores { if let core = entry.core { body(core) } }
    }
}

// MARK: - Performance mode bypass

/// Performance mode keeps playback, volume, mute and alignment but drops tonal and heavy
/// processing. These only change what is handed to the bus; the stored settings stay intact, so
/// leaving performance mode restores everything exactly. Audio Unit chains are not touched here:
/// `BusEngineState.auBypass` turns their wet path off and the instances stay loaded.
extension AppDSPState {
    nonisolated mutating func bypassEQ() { eq = EQSettings(isEnabled: false) }
    nonisolated mutating func bypassLoudness() { leveler.enabled = false }
}

extension MasterDSPState {
    nonisolated mutating func bypassEQ() { eq = EQSettings(isEnabled: false) }
    nonisolated mutating func bypassLoudness() { leveler.enabled = false }
}

extension LaneSettings {
    nonisolated mutating func bypassEQ() {
        deviceEQ = EQSettings(isEnabled: false)
        autoEQProfile = nil
    }
    nonisolated mutating func bypassLoudness() { loudnessCompensationEnabled = false }
}

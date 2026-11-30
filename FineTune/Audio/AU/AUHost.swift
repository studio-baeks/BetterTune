// FineTune/Audio/AU/AUHost.swift
// BetterTune: hosts one Audio Unit instance (design 9.1, 9.2, 9.4, 9.5).
import AVFoundation
import AudioToolbox
import Foundation
import Synchronization

enum AUHostError: Error, Equatable, CustomStringConvertible {
    case quarantined(AUComponentID)
    case instantiationFailed(String)
    case instantiationTimeout
    case noBuses
    case unsupportedChannelLayout
    case invalidConfiguration(String)
    case formatRejected(String)
    case allocationFailed(String)
    case notAllocated
    case stateUnavailable
    case stateInvalid(String)
    case stateTimeout

    var description: String {
        switch self {
        case .quarantined(let id): "plugin \(id.fourCCString) is quarantined"
        case .instantiationFailed(let why): "instantiation failed: \(why)"
        case .instantiationTimeout: "instantiation timed out"
        case .noBuses: "plugin has no input or output bus"
        case .unsupportedChannelLayout: "plugin does not support stereo in and out"
        case .invalidConfiguration(let why): "invalid configuration: \(why)"
        case .formatRejected(let why): "stereo float format rejected: \(why)"
        case .allocationFailed(let why): "allocateRenderResources failed: \(why)"
        case .notAllocated: "render resources are not allocated"
        case .stateUnavailable: "plugin has no full state"
        case .stateInvalid(let why): "invalid plugin state: \(why)"
        case .stateTimeout: "plugin state call timed out"
        }
    }
}

/// One instantiated effect Audio Unit configured for stereo Float32 non-interleaved audio.
///
/// Lifecycle (all on a control thread, design: the `bus-hal` queue, never main or the IO
/// thread): `instantiate` -> optional `restoreState` -> `allocate` -> hand `renderBlock` to
/// an `AUChainSlot` -> `deallocate`. The class itself never renders; the audio thread only
/// ever sees the render block through the C shim.
final class AUHost: @unchecked Sendable {
    /// Plugins whose `tailTime` is longer (or infinite) are capped here (design 9.3).
    static let maxTailSeconds: Double = 10
    /// Design 9.1: an instantiate call that has not returned after this long fails the slot.
    static let defaultInstantiateTimeout: TimeInterval = 10

    let componentID: AUComponentID
    let audioUnit: AUAudioUnit
    /// The mode the plugin was actually loaded in.
    let loadedMode: AUHostMode

    private(set) var sampleRate: Double = 0
    private(set) var maxFrames: Int = 0
    private(set) var isAllocated = false

    private var quarantineToken: AUQuarantine.Token?
    private let quarantine: AUQuarantine?

    private init(componentID: AUComponentID, audioUnit: AUAudioUnit, loadedMode: AUHostMode,
                 quarantine: AUQuarantine?) {
        self.componentID = componentID
        self.audioUnit = audioUnit
        self.loadedMode = loadedMode
        self.quarantine = quarantine
    }

    deinit {
        if isAllocated { audioUnit.deallocateRenderResources() }
    }

    // MARK: Instantiation

    /// Instantiates `component` asynchronously.
    ///
    /// - Parameters:
    ///   - mode: `.automatic` follows the trust policy (Apple in process, others out of
    ///     process). An explicit `.inProcess` for third-party code is the per-plugin opt-in.
    ///   - info: Catalog entry, used to resolve `.automatic`.
    ///   - timeout: Seconds before the call is abandoned with `.instantiationTimeout`.
    ///   - quarantine: When given, a quarantined component is refused and the instantiate
    ///     phase of third-party components is recorded in `au-inflight.json`.
    static func instantiate(component: AUComponentID,
                            mode: AUHostMode = .automatic,
                            info: AUPluginInfo? = nil,
                            timeout: TimeInterval = AUHost.defaultInstantiateTimeout,
                            quarantine: AUQuarantine? = nil) async throws -> AUHost {
        guard component.isEffect else {
            throw AUHostError.invalidConfiguration("\(component.fourCCString) is not an effect")
        }
        if let quarantine, quarantine.isQuarantined(component) {
            throw AUHostError.quarantined(component)
        }
        let requested: AUHostMode
        if mode == .automatic {
            requested = info?.defaultMode ?? (component.isAppleBuiltIn ? .inProcess : .outOfProcess)
        } else {
            requested = mode
        }
        let options: AudioComponentInstantiationOptions =
            requested == .inProcess ? .loadInProcess : .loadOutOfProcess

        let token = quarantine?.begin(component: component, mode: requested, phase: .instantiate)
        defer { if let token { quarantine?.end(token) } }

        let unit = try await instantiateUnit(description: component.componentDescription,
                                             options: options, timeout: timeout)
        let actual: AUHostMode = unit.isLoadedInProcess ? .inProcess : .outOfProcess
        return AUHost(componentID: component, audioUnit: unit, loadedMode: actual, quarantine: quarantine)
    }

    private final class UnitBox: @unchecked Sendable {
        let unit: AUAudioUnit
        init(_ unit: AUAudioUnit) { self.unit = unit }
    }

    private static func instantiateUnit(description: AudioComponentDescription,
                                        options: AudioComponentInstantiationOptions,
                                        timeout: TimeInterval) async throws -> AUAudioUnit {
        let once = Once<Result<UnitBox, AUHostError>>()
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<AUAudioUnit, Error>) in
            once.onFire { result in
                switch result {
                case .success(let box): continuation.resume(returning: box.unit)
                case .failure(let error): continuation.resume(throwing: error)
                }
            }
            AUAudioUnit.instantiate(with: description, options: options) { unit, error in
                if let unit {
                    once.fire(.success(UnitBox(unit)))
                } else {
                    once.fire(.failure(.instantiationFailed(error.map { String(describing: $0) } ?? "unknown error")))
                }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0.01, timeout)) {
                once.fire(.failure(.instantiationTimeout))
            }
        }
    }

    // MARK: Format and resources

    /// True when channel capabilities allow 2 in / 2 out. `nil` means the plugin accepts any
    /// layout. Pairs are (input, output); -1 means any count with in == out, -2 any count.
    static func supportsStereo(_ capabilities: [NSNumber]?) -> Bool {
        guard let capabilities, !capabilities.isEmpty else { return true }
        func accepts(_ value: Int) -> Bool { value == 2 || value < 0 }
        var index = 0
        while index + 1 < capabilities.count {
            let input = capabilities[index].intValue
            let output = capabilities[index + 1].intValue
            if accepts(input) && accepts(output) { return true }
            index += 2
        }
        return false
    }

    /// Sets stereo Float32 non-interleaved on bus 0, `maximumFramesToRender`, and allocates
    /// render resources. Reallocates when already allocated (format or rate change).
    func allocate(sampleRate: Double, maxFrames: Int) throws {
        guard sampleRate.isFinite, sampleRate >= 8_000, sampleRate <= 384_000 else {
            throw AUHostError.invalidConfiguration("sample rate \(sampleRate)")
        }
        guard maxFrames > 0, maxFrames <= 16_384 else {
            throw AUHostError.invalidConfiguration("maximum frames \(maxFrames)")
        }
        guard Self.supportsStereo(audioUnit.channelCapabilities) else {
            throw AUHostError.unsupportedChannelLayout
        }
        guard audioUnit.inputBusses.count > 0, audioUnit.outputBusses.count > 0 else {
            throw AUHostError.noBuses
        }
        if isAllocated { deallocate() }
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                         channels: 2, interleaved: false) else {
            throw AUHostError.formatRejected("cannot build format")
        }
        do {
            try audioUnit.inputBusses[0].setFormat(format)
            try audioUnit.outputBusses[0].setFormat(format)
            // Without this an AUv2 effect reports no input connection (-10876) on render.
            audioUnit.inputBusses[0].isEnabled = true
            audioUnit.outputBusses[0].isEnabled = true
        } catch {
            throw AUHostError.formatRejected(String(describing: error))
        }
        // maximumFramesToRender must be set before allocation (design 9.2).
        audioUnit.maximumFramesToRender = AUAudioFrameCount(maxFrames)
        audioUnit.isRenderingOffline = false
        audioUnit.musicalContextBlock = Self.fixedMusicalContext
        do {
            try audioUnit.allocateRenderResources()
        } catch {
            throw AUHostError.allocationFailed(String(describing: error))
        }
        self.sampleRate = sampleRate
        self.maxFrames = maxFrames
        isAllocated = true
    }

    func deallocate() {
        guard isAllocated else { return }
        audioUnit.deallocateRenderResources()
        isAllocated = false
    }

    /// Deallocates, reformats and allocates again (rate change). Chain slots built from the
    /// previous render block must be rebuilt afterwards.
    func reallocate(sampleRate: Double, maxFrames: Int) throws {
        deallocate()
        try allocate(sampleRate: sampleRate, maxFrames: maxFrames)
    }

    /// 120 bpm, 4/4, playing, host-defined position: a fixed context (design 9.3).
    private static var fixedMusicalContext: AUHostMusicalContextBlock {
        { tempo, numerator, denominator, beatPosition, sampleOffsetToNextBeat, downbeatPosition in
        tempo?.pointee = 120
        numerator?.pointee = 4
        denominator?.pointee = 4
        beatPosition?.pointee = 0
        sampleOffsetToNextBeat?.pointee = 0
        downbeatPosition?.pointee = 0
        return true
        }
    }

    /// The render block. Valid between `allocate` and `deallocate`.
    func renderBlock() throws -> AURenderBlock {
        guard isAllocated else { throw AUHostError.notAllocated }
        return audioUnit.renderBlock
    }

    // MARK: Latency and tail (design 9.5)

    /// Reported latency in whole frames, rounded up. Some plugins change it after
    /// allocation (AUDynamicsProcessor 5.8 ms -> 5.3 ms at 48 kHz): read it after `allocate`.
    var latencyFrames: Int {
        Self.frames(seconds: audioUnit.latency, sampleRate: sampleRate, capSeconds: nil)
    }

    /// Tail in frames, capped at `maxTailSeconds` (infinite and NaN tails get the cap).
    var tailFrames: Int {
        let tail = audioUnit.tailTime
        let seconds = tail.isFinite ? tail : Self.maxTailSeconds
        return Self.frames(seconds: seconds, sampleRate: sampleRate, capSeconds: Self.maxTailSeconds)
    }

    static func frames(seconds: Double, sampleRate: Double, capSeconds: Double?) -> Int {
        guard seconds.isFinite, seconds > 0, sampleRate > 0 else { return 0 }
        let capped = capSeconds.map { min(seconds, $0) } ?? min(seconds, 60)
        // Plugins report latency as Float32 seconds, so 2 ms at 48 kHz arrives as 96.000005
        // frames: a small epsilon keeps that from becoming 97.
        return max(0, Int((capped * sampleRate - 0.001).rounded(.up)))
    }

    // MARK: State (design 9.4)

    /// `fullState` as a binary property list.
    func saveState() throws -> Data {
        guard let state = audioUnit.fullState else { throw AUHostError.stateUnavailable }
        do {
            return try PropertyListSerialization.data(fromPropertyList: state, format: .binary, options: 0)
        } catch {
            throw AUHostError.stateInvalid(String(describing: error))
        }
    }

    /// Applies a saved state. Apple units accept it before or after `allocate`; the design
    /// order is state first, then allocate, because some units need the stored format.
    func restoreState(_ data: Data) throws {
        let object: Any
        do {
            object = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        } catch {
            throw AUHostError.stateInvalid(String(describing: error))
        }
        guard let dictionary = object as? [String: Any] else {
            throw AUHostError.stateInvalid("not a dictionary")
        }
        audioUnit.fullState = dictionary
    }

    /// `saveState` with a deadline, for out-of-process plugins where `fullState` is a
    /// synchronous XPC call (design 9.4: 2 s timeout). The blocked call is abandoned, not
    /// cancelled.
    func saveState(timeout: TimeInterval) async throws -> Data {
        let once = Once<Result<Data, AUHostError>>()
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            once.onFire { result in
                switch result {
                case .success(let data): continuation.resume(returning: data)
                case .failure(let error): continuation.resume(throwing: error)
                }
            }
            DispatchQueue.global(qos: .utility).async {
                do { once.fire(.success(try self.saveState())) }
                catch let error as AUHostError { once.fire(.failure(error)) }
                catch { once.fire(.failure(.stateInvalid(String(describing: error)))) }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0.01, timeout)) {
                once.fire(.failure(.stateTimeout))
            }
        }
    }

    // MARK: Bypass

    /// The plugin's own bypass. The chain does not use it (design 9.3: bypass is done by
    /// the host with a latency-matched dry path), it is here for plugins queried directly.
    var pluginBypass: Bool {
        get { audioUnit.shouldBypassEffect }
        set { audioUnit.shouldBypassEffect = newValue }
    }

    // MARK: Quarantine render tracking

    /// Records the render phase in `au-inflight.json` before the first render. Returns the
    /// token for `AUQuarantine.end` / `endAfterCleanRendering`, nil for untracked units.
    func beginRenderTracking() -> AUQuarantine.Token? {
        if let quarantineToken { return quarantineToken }
        quarantineToken = quarantine?.begin(component: componentID, mode: loadedMode, phase: .render)
        return quarantineToken
    }

    func endRenderTracking(after delay: TimeInterval? = nil) {
        guard let token = quarantineToken else { return }
        quarantineToken = nil
        if let delay { quarantine?.endAfterCleanRendering(token, delay: delay) }
        else { quarantine?.end(token) }
    }
}

/// Fires its handler exactly once with the first value, whichever thread gets there first.
/// Used to race a completion handler against a timeout.
private final class Once<Value: Sendable>: Sendable {
    private struct State {
        var handler: (@Sendable (Value) -> Void)?
        var pending: Value?
        var fired = false
    }
    private let state = Mutex(State())

    func onFire(_ handler: @escaping @Sendable (Value) -> Void) {
        let pending = state.withLock { state -> Value? in
            if let value = state.pending { return value }
            state.handler = handler
            return nil
        }
        if let pending { handler(pending) }
    }

    func fire(_ value: Value) {
        let handler = state.withLock { state -> (@Sendable (Value) -> Void)? in
            guard !state.fired else { return nil }
            state.fired = true
            if let handler = state.handler { return handler }
            state.pending = value
            return nil
        }
        handler?(value)
    }
}

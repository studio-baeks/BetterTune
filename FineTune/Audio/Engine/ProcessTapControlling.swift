/// Abstraction over process tap controllers for testability.
///
/// **Threading:** The protocol surface is `@MainActor` — AudioEngine and tests
/// interact with controllers from main. The concrete class straddles main and the
/// CoreAudio HAL I/O thread, but the audio callback never goes through this
/// protocol; it reads `nonisolated(unsafe)` atomic fields directly on the concrete
/// type via a `void *` userdata pointer.
@MainActor
protocol ProcessTapControlling: AnyObject, Sendable {
    var app: AudioApp { get }
    var volume: Float { get set }
    var isMuted: Bool { get set }
    var currentDeviceVolume: Float { get set }
    var isDeviceMuted: Bool { get set }
    var audioLevel: Float { get }
    var currentDeviceUID: String? { get }
    var currentDeviceUIDs: [String] { get }

    func activate(initial: TapInitialState) throws
    func invalidate()
    func invalidateAsync() async
    /// Tears everything down before returning (bounded by `timeout`); used when the app quits.
    func invalidateBlocking(timeout: TimeInterval)
    func updateEQSettings(_ settings: EQSettings)
    func updateAutoEQProfile(_ profile: AutoEQProfile?)
    func setAutoEQPreampEnabled(_ enabled: Bool)
    func updateLoudnessCompensation(volume: Float, enabled: Bool)
    func updateLoudnessEqualization(_ settings: LoudnessEqualizerSettings)
    func switchDevice(to newDeviceUID: String, preferredTapSourceDeviceUID: String?, sourceDeviceDead: Bool) async throws
    func updateDevices(to newDeviceUIDs: [String], preferredTapSourceDeviceUID: String?, sourceDeviceDead: Bool) async throws
    func hasRecentAudioCallback(within seconds: Double) -> Bool
    func isHealthCheckEligible(minActiveSeconds: Double) -> Bool

    var tapSourceDeviceUID: String? { get }
    func refreshTapSource(_ preferredDeviceUID: String?) async throws
    func recreateForOutputRateChange() async throws

    /// Target of a device switch that is still running (it is not yet in `currentDeviceUIDs`).
    var inFlightDeviceUIDs: [String]? { get }

    // BetterTune
    var isLaneMode: Bool { get }
    func updateMasterEQ(_ settings: EQSettings)
    func updateDeviceEQ(_ settings: EQSettings)
    func updateLaneSettings(_ settings: [String: LaneSettings])
    func setIOBufferFrames(_ frames: Int)

    // BetterTune: idle suspension
    /// The aggregate's IO is stopped because nothing the app captures plays.
    var isIdleSuspended: Bool { get }
    /// Resuming failed; the tap must be recreated.
    var idleNeedsRebuild: Bool { get }
    func idleTick(enabled: Bool, now: TimeInterval)
}

extension ProcessTapControlling {
    var inFlightDeviceUIDs: [String]? { nil }

    func invalidateBlocking(timeout: TimeInterval) { invalidate() }

    /// Where the tap plays, or will play once a running switch lands.
    var plannedDeviceUIDs: [String] { inFlightDeviceUIDs ?? currentDeviceUIDs }

    /// Convenience activation with default state. Production callers must pass an
    /// `initial:` populated from persisted settings — defaults leave the first audio
    /// callbacks running with no EQ/AutoEQ/Loudness and unity volume ramp.
    func activate() throws {
        try activate(initial: TapInitialState())
    }

    /// Convenience: defaults sourceDeviceDead to false.
    func switchDevice(to newDeviceUID: String, preferredTapSourceDeviceUID: String?) async throws {
        try await switchDevice(to: newDeviceUID, preferredTapSourceDeviceUID: preferredTapSourceDeviceUID, sourceDeviceDead: false)
    }

    /// Convenience: defaults sourceDeviceDead to false.
    func updateDevices(to newDeviceUIDs: [String], preferredTapSourceDeviceUID: String?) async throws {
        try await updateDevices(to: newDeviceUIDs, preferredTapSourceDeviceUID: preferredTapSourceDeviceUID, sourceDeviceDead: false)
    }

    func invalidateAsync() async {
        invalidate()
    }

    func refreshTapSource(_ preferredDeviceUID: String?) async throws {
        // Default no-op for mocks that don't override
    }

    func recreateForOutputRateChange() async throws {
        // Default no-op for mocks that don't override
    }

    var isLaneMode: Bool { false }
    func updateMasterEQ(_ settings: EQSettings) {}
    func updateDeviceEQ(_ settings: EQSettings) {}
    func updateLaneSettings(_ settings: [String: LaneSettings]) {}
    func setIOBufferFrames(_ frames: Int) {}
    var isIdleSuspended: Bool { false }
    var idleNeedsRebuild: Bool { false }
    func idleTick(enabled: Bool, now: TimeInterval) {}
}

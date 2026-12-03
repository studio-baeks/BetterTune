// FineTune/Audio/Engine/ProcessTapController.swift
import Accelerate
import AudioToolbox
import Foundation
import os

// MARK: - Threading Model
//
// ProcessTapController bridges two execution domains:
//
// 1. **Main thread / @MainActor**: All setup, teardown, and state management.
//    - activate(), invalidate(), updateDevices(), performCrossfadeSwitch()
//    - Property writes to nonisolated(unsafe) vars (_volume, _isMuted, etc.)
//    - The class is @MainActor; the HAL callback is explicitly nonisolated.
//
// 2. **HAL I/O thread (real-time)**: Audio processing callback.
//    - processAudioCallback() — unified callback with runtime role via callbackID
//    - Reads nonisolated(unsafe) vars; writes _peakLevel/_secondaryPeakLevel,
//      _primaryCurrentVolume/_secondaryCurrentVolume, _lastRenderHostTime, _hasRenderedAudio
//    - MUST NOT allocate, lock, log, or call ObjC. See .claude/rules/rt-safety.md
//
// The nonisolated(unsafe) annotation marks variables that cross the thread boundary.
// Aligned Float32/Bool/Int reads/writes are atomic on Apple ARM64/x86-64.

@MainActor
final class ProcessTapController: ProcessTapControlling {
    let app: AudioApp
    private let logger: Logger
    // BetterTune: IO procs are created with a NULL dispatch queue. Per AudioHardware.h, a
    // non-NULL queue makes the HAL dispatch the IOBlock synchronously onto that queue, so the
    // real-time thread would wait on a GCD worker every cycle. NULL invokes it directly.

    /// Weak reference to device monitor for O(1) device lookups during crossfade
    private weak var deviceMonitor: AudioDeviceMonitor?
    /// Optional device UID to use for stream-specific tap capture.
    /// When nil, tap creation always uses stereo mixdown capture.
    private var preferredTapSourceDeviceUID: String?

    /// Exposes the current tap source device UID for diagnostics and tap source refresh logic.
    /// Non-nil means stream-specific tap; nil means stereo mixdown.
    var tapSourceDeviceUID: String? { preferredTapSourceDeviceUID }

    // MARK: - RT-Safe State (nonisolated(unsafe) for lock-free audio thread access)
    //
    // These variables are accessed from CoreAudio's real-time thread without locks.
    // SAFETY: Aligned Float32/Bool reads/writes are atomic on Apple ARM/Intel platforms.
    // The audio callback reads these values; the main thread writes them.
    // No lock is needed because single-word aligned loads/stores are atomic.

    /// Target gain set by AudioEngine (volume × boost). Range 0.0-4.0 (1.0 = unity, 4.0 = +12dB).
    private nonisolated(unsafe) var _volume: Float = 1.0
    /// Current ramped volume for primary tap (smoothly approaches _volume)
    private nonisolated(unsafe) var _primaryCurrentVolume: Float = 1.0
    /// Current ramped volume for secondary tap during crossfade
    private nonisolated(unsafe) var _secondaryCurrentVolume: Float = 1.0
    /// Emergency silence flag - zeroes output immediately (used during destructive device switch)
    /// Unlike _isMuted, this bypasses all processing including VU metering
    private nonisolated(unsafe) var _forceSilence: Bool = false
    /// Gain dip of a destructive device switch. Kept apart from `_volume` so a volume change made
    /// during the switch is not overwritten by the ramp, and overlapping switches cannot leave the
    /// user volume at zero.
    private nonisolated(unsafe) var _switchGain: Float = 1.0
    /// User-controlled mute - still tracks VU levels but outputs silence
    private nonisolated(unsafe) var _isMuted: Bool = false
    // Device volume compensation removed — was dead code (always 1.0).
    // If implementing, ensure both primary and secondary callbacks disable
    // compensation during crossfade to avoid gain jumps (RT-013).
    /// Smoothed peak level for VU meter display (exponential moving average)
    private nonisolated(unsafe) var _peakLevel: Float = 0.0
    /// Separate peak level for secondary tap during crossfade (avoids torn RMW from concurrent callbacks)
    private nonisolated(unsafe) var _secondaryPeakLevel: Float = 0.0
    private nonisolated(unsafe) var _currentDeviceVolume: Float = 1.0
    private nonisolated(unsafe) var _isDeviceMuted: Bool = false
    private nonisolated(unsafe) var _primaryPreferredStereoLeftChannel: Int = 0
    private nonisolated(unsafe) var _primaryPreferredStereoRightChannel: Int = 1
    private nonisolated(unsafe) var _secondaryPreferredStereoLeftChannel: Int = 0
    private nonisolated(unsafe) var _secondaryPreferredStereoRightChannel: Int = 1
    /// Monotonic host tick of the last audio callback execution.
    private nonisolated(unsafe) var _lastRenderHostTime: UInt64 = 0
    /// Monotonic host tick of successful activation.
    private nonisolated(unsafe) var _activationHostTime: UInt64 = 0
    /// Set once any audio callback has rendered at least one buffer.
    private nonisolated(unsafe) var _hasRenderedAudio: Bool = false

    /// Callback role identification — RT-safe via atomic UInt32 reads.
    /// Each IO proc closure captures an immutable callbackID at creation.
    /// The callback compares against these to determine primary/secondary role.
    /// After promotion, _primaryCallbackID is reassigned so the promoted callback
    /// seamlessly switches to primary-role behavior on its next invocation.
    private nonisolated(unsafe) var _primaryCallbackID: UInt32 = 0
    private nonisolated(unsafe) var _secondaryCallbackID: UInt32 = 0
    /// Monotonic counter for unique callback IDs. Only written from main thread.
    private var nextCallbackID: UInt32 = 0

    /// Crossfade state machine (RT-safe).
    /// During device switch, we run two taps simultaneously with complementary gain curves:
    /// - Primary uses cos(progress * π/2) → fades from 1.0 to 0.0
    /// - Secondary uses sin(progress * π/2) → fades from 0.0 to 1.0
    /// This "equal power" crossfade maintains perceived loudness throughout the transition.
    /// See CrossfadeState for phase machine details.
    private nonisolated(unsafe) var crossfadeState = CrossfadeState()

    /// Output-gate state machine for silent→non-silent soft-start. Phases:
    ///   0 = armed (output muted, waiting for first non-silent input)
    ///   1 = ramping (half-cosine fade-in over `_outputGateRampSamples`)
    ///   2 = open   (passthrough)
    /// After sustained input silence ≥ `_outputGateSilenceHoldSamples`, re-arms to 0.
    /// UInt8 / Float / Int32 reads/writes are atomic on Apple ARM64/x86-64. Only the
    /// primary callback advances this state; the secondary callback uses crossfadeState.
    private nonisolated(unsafe) var _outputGateRawPhase: UInt8 = 0
    private nonisolated(unsafe) var _outputGateProgress: Float = 0
    /// Crossfade multiplier at the end of the previous callback while crossfading (-1 = none).
    /// Each callback owns its own; the next buffer ramps from it. Audio thread only.
    private nonisolated(unsafe) var _primaryCrossfadeLast: Float = -1
    private nonisolated(unsafe) var _secondaryCrossfadeLast: Float = -1
    private nonisolated(unsafe) var _outputGateSilentSamples: Int32 = 0
    /// Sample count for the 40 ms half-cosine ramp (recomputed in activate from device rate).
    private nonisolated(unsafe) var _outputGateRampSamples: Float = 1920
    /// Sample count for the 200 ms silence-hold before re-arming (recomputed in activate).
    private nonisolated(unsafe) var _outputGateSilenceHoldSamples: Int32 = 9600
    /// Input below this peak magnitude is treated as silence (≈ -80 dBFS).
    nonisolated private static let outputGateSilenceThreshold: Float = 0.0001

    // MARK: - Non-RT State (modified only from main thread)

    /// VU meter smoothing factor. 0.3 gives ~30ms attack/decay at typical 30fps UI refresh.
    /// Lower = smoother but slower response; higher = jittery but more responsive.
    private let levelSmoothingFactor: Float = VULevel.smoothing
    /// Volume ramp coefficient computed as: 1 - exp(-1 / (sampleRate * rampTime))
    /// Default 0.0007 corresponds to ~30ms ramp at 48kHz. Prevents clicks on volume changes.
    private nonisolated(unsafe) var rampCoefficient: Float = 0.0007
    private nonisolated(unsafe) var secondaryRampCoefficient: Float = 0.0007
    private nonisolated(unsafe) var eqProcessor: EQProcessor?
    private nonisolated(unsafe) var autoEQProcessor: AutoEQProcessor?
    private nonisolated(unsafe) var loudnessCompensator: LoudnessCompensator?
    private nonisolated(unsafe) var loudnessEqualizerProcessor: LoudnessEqualizer?
    /// Last effective loudness volume (device × app) passed to updateLoudnessCompensation.
    /// Used by createSecondaryTap to initialize secondary compensator with the correct volume.
    private var _lastLoudnessVolume: Float = 1.0
    /// Independent EQ processors for secondary tap during crossfade.
    /// Each tap needs its own biquad delay buffers — sharing would corrupt filter state
    /// because both callbacks write concurrently from different HAL I/O threads.
    private nonisolated(unsafe) var secondaryEQProcessor: EQProcessor?
    private nonisolated(unsafe) var secondaryAutoEQProcessor: AutoEQProcessor?
    private nonisolated(unsafe) var secondaryLoudnessCompensator: LoudnessCompensator?
    private nonisolated(unsafe) var secondaryLoudnessEqualizerProcessor: LoudnessEqualizer?

    // MARK: BetterTune — master/device EQ and multi-device lanes
    /// System-wide EQ applied to every tap (after the per-app EQ).
    private nonisolated(unsafe) var masterEQProcessor: EQProcessor?
    private nonisolated(unsafe) var secondaryMasterEQProcessor: EQProcessor?
    /// Device EQ for single-device routes. Multi-device routes use per-lane device EQ instead.
    private nonisolated(unsafe) var deviceEQProcessor: EQProcessor?
    private nonisolated(unsafe) var secondaryDeviceEQProcessor: EQProcessor?
    private var masterEQSettings = EQSettings(isEnabled: false)
    private var deviceEQSettings = EQSettings(isEnabled: false)
    /// Per-device lanes for multi-device (non-stacked) aggregates. nil in single-device mode.
    private nonisolated(unsafe) var primaryLanes: LaneSet?
    private nonisolated(unsafe) var secondaryLanes: LaneSet?
    /// Latest lane settings from the engine, keyed by device UID. Main thread only.
    private var laneSettingsByUID: [String: LaneSettings] = [:]
    /// Requested IO buffer for lane aggregates (0 = leave the HAL default).
    private var ioBufferFrames = 0

    // Target device UIDs for synchronized multi-output (first is clock source)
    private var targetDeviceUIDs: [String]
    // Current active device UIDs
    private(set) var currentDeviceUIDs: [String] = []

    /// Primary device UID (clock source, first in array) - for backward compatibility
    var currentDeviceUID: String? { currentDeviceUIDs.first }

    // Core Audio resources (primary tap) — TapResources enforces correct teardown order
    private var primaryResources = TapResources()
    private var activated = false

    // Secondary tap for crossfade
    private var secondaryResources = TapResources()

    // MARK: BetterTune: idle suspension (see CaptureIdleSuspender)
    private let idleHAL: any AudioHAL = CoreAudioHAL()
    private var idle: CaptureIdleSuspender?
    private var idleAggregateID: AudioObjectID = .unknown
    /// Device switches and rate changes run with IO started (the suspender is held awake).
    private var idleHold = 0

    /// Staging blocks for stereo taps on wide (more than 2 channel) devices, one per IO role
    /// because primary and secondary callbacks can run at the same time during a crossfade.
    private nonisolated static let stereoScratchFrames = 8192
    private nonisolated static func makeStereoScratch() -> UnsafeMutablePointer<Float> {
        .allocate(capacity: stereoScratchFrames * 2)
    }
    private nonisolated(unsafe) let primaryStereoScratch = ProcessTapController.makeStereoScratch()
    private nonisolated(unsafe) let secondaryStereoScratch = ProcessTapController.makeStereoScratch()

    /// Guard against re-entrant crossfade (ORCH-001)
    private var isSwitching = false

    /// Target of the device switch that is running right now (it lands in `currentDeviceUIDs`
    /// only when it completes). Lets callers compare a new request against what is coming.
    private(set) var inFlightDeviceUIDs: [String]?
    /// Cancellable crossfade task — cancelled when a new switch starts
    private var crossfadeTask: Task<Void, Error>?
    /// True while a destructive switch (no crossfade to cancel) is running inside `updateDevices`.
    private var destructiveInFlight = false
    /// Latest target requested while a destructive switch was running; applied once it lands.
    private var pendingTargetUIDs: [String]?
    private var didLogEQBypassForMultichannel = false

    // MARK: - Public Properties

    var audioLevel: Float { crossfadeState.isActive ? max(_peakLevel, _secondaryPeakLevel) : _peakLevel }

    private static let hostTimeNanosScale: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        guard info.denom != 0 else { return 1.0 }
        return Double(info.numer) / Double(info.denom)
    }()

    /// Returns true when the audio callback has run within the requested interval.
    func hasRecentAudioCallback(within seconds: Double) -> Bool {
        let last = _lastRenderHostTime
        guard last != 0 else { return false }
        let now = mach_absolute_time()
        let deltaNanos = Double(now &- last) * Self.hostTimeNanosScale
        return deltaNanos <= (seconds * 1_000_000_000.0)
    }

    /// Health checks should only run after activation has settled and at least one callback occurred.
    func isHealthCheckEligible(minActiveSeconds: Double) -> Bool {
        guard _hasRenderedAudio else { return false }
        let started = _activationHostTime
        guard started != 0 else { return false }
        let deltaNanos = Double(mach_absolute_time() &- started) * Self.hostTimeNanosScale
        return deltaNanos >= (minActiveSeconds * 1_000_000_000.0)
    }

    var currentDeviceVolume: Float {
        get { _currentDeviceVolume }
        set { _currentDeviceVolume = newValue }
    }

    var isDeviceMuted: Bool {
        get { _isDeviceMuted }
        set { _isDeviceMuted = newValue }
    }

    var volume: Float {
        get { _volume }
        set { _volume = newValue }
    }

    var isMuted: Bool {
        get { _isMuted }
        set { _isMuted = newValue }
    }

    // MARK: - Initialization

    /// Initialize with multiple output devices for synchronized multi-device output.
    /// First device in array is the clock source, others have drift compensation enabled.
    init(
        app: AudioApp,
        targetDeviceUIDs: [String],
        deviceMonitor: AudioDeviceMonitor? = nil,
        preferredTapSourceDeviceUID: String? = nil
    ) {
        precondition(!targetDeviceUIDs.isEmpty, "Must have at least one target device")
        self.app = app
        self.targetDeviceUIDs = targetDeviceUIDs
        self.deviceMonitor = deviceMonitor
        self.preferredTapSourceDeviceUID = preferredTapSourceDeviceUID
        self.logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "BetterTune", category: "ProcessTapController(\(app.name))")
    }

    /// Convenience initializer for single device output.
    convenience init(
        app: AudioApp,
        targetDeviceUID: String,
        deviceMonitor: AudioDeviceMonitor? = nil,
        preferredTapSourceDeviceUID: String? = nil
    ) {
        self.init(
            app: app,
            targetDeviceUIDs: [targetDeviceUID],
            deviceMonitor: deviceMonitor,
            preferredTapSourceDeviceUID: preferredTapSourceDeviceUID
        )
    }

    // MARK: - Public Methods

    func updateEQSettings(_ settings: EQSettings) {
        eqProcessor?.updateSettings(settings)
        secondaryEQProcessor?.updateSettings(settings)
    }

    func updateAutoEQProfile(_ profile: AutoEQProfile?) {
        autoEQProcessor?.updateProfile(profile)
        secondaryAutoEQProcessor?.updateProfile(profile)
    }

    func setAutoEQPreampEnabled(_ enabled: Bool) {
        autoEQProcessor?.setPreampEnabled(enabled)
        secondaryAutoEQProcessor?.setPreampEnabled(enabled)
    }

    func updateLoudnessCompensation(volume: Float, enabled: Bool) {
        _lastLoudnessVolume = volume
        if enabled {
            loudnessCompensator?.updateForVolume(volume)
            secondaryLoudnessCompensator?.updateForVolume(volume)
        } else {
            loudnessCompensator?.setEnabled(false)
            secondaryLoudnessCompensator?.setEnabled(false)
        }
    }

    func updateLoudnessEqualization(_ settings: LoudnessEqualizerSettings) {
        // Atomic swap pattern: create new instance, swap pointer, defer-destroy old.
        // LoudnessEqualizer is immutable after init — no runtime mutation methods.
        // This eliminates the data race between main-thread settings changes and
        // RT-thread process() calls.
        if let sampleRate = try? primaryResources.aggregateDeviceID.readNominalSampleRate() {
            let newProcessor = LoudnessEqualizer(settings: settings, sampleRate: Float(sampleRate))
            let old = loudnessEqualizerProcessor
            loudnessEqualizerProcessor = newProcessor
            if let old {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) { _ = old }
            }
        }
        if let secondary = secondaryLoudnessEqualizerProcessor,
           let sampleRate = try? secondaryResources.aggregateDeviceID.readNominalSampleRate() {
            let newSecondary = LoudnessEqualizer(settings: settings, sampleRate: Float(sampleRate))
            secondaryLoudnessEqualizerProcessor = newSecondary
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) { _ = secondary }
        }
    }

    // MARK: - BetterTune: Master EQ, Device EQ, Lanes

    /// True while the tap renders through per-device lanes (multi-device output).
    var isLaneMode: Bool { primaryLanes != nil }

    func updateMasterEQ(_ settings: EQSettings) {
        masterEQSettings = settings
        masterEQProcessor?.updateSettings(settings)
        secondaryMasterEQProcessor?.updateSettings(settings)
    }

    func updateDeviceEQ(_ settings: EQSettings) {
        deviceEQSettings = settings
        deviceEQProcessor?.updateSettings(settings)
        secondaryDeviceEQProcessor?.updateSettings(settings)
    }

    func setIOBufferFrames(_ frames: Int) {
        ioBufferFrames = max(0, frames)
    }

    /// Stores lane settings and pushes them to live lanes. A lane whose ring buffer is too
    /// short for the requested delay gets a freshly sized lane set (brief gap, rare).
    func updateLaneSettings(_ settings: [String: LaneSettings]) {
        laneSettingsByUID.merge(settings) { _, new in new }
        primaryLanes = refreshedLaneSet(primaryLanes)
        secondaryLanes = refreshedLaneSet(secondaryLanes)
    }

    private func laneSettings(for uid: String) -> LaneSettings {
        laneSettingsByUID[uid] ?? .neutral
    }

    private func refreshedLaneSet(_ set: LaneSet?) -> LaneSet? {
        guard let set else { return nil }
        let lookup: (String) -> LaneSettings = { [laneSettingsByUID] in laneSettingsByUID[$0] ?? .neutral }
        guard set.needsLargerCapacity(lookup), let rate = set.lanes.first?.sampleRate else {
            set.apply(lookup)
            return set
        }
        let capacity = LaneSet.capacityMs(for: set.layout.lanes.map { lookup($0.deviceUID) })
        logger.info("Growing lane delay capacity to \(capacity, format: .fixed(precision: 0)) ms")
        let grown = LaneSet(layout: set.layout, sampleRate: rate, settings: lookup, maxDelayMs: capacity, maxFrames: set.maxFrames)
        grown.transplantState(from: set)
        // Keep the old set alive until any in-flight callback that already read it finishes.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) { _ = set }
        return grown
    }

    /// Builds the lanes for a freshly created non-stacked aggregate.
    private func makeLaneSet(subDeviceUIDs: [String], aggregateID: AudioObjectID, sampleRate: Double) -> LaneSet {
        let layout = LaneLayout.make(
            deviceUIDs: subDeviceUIDs,
            streamChannelCounts: { audioDeviceID(for: $0)?.outputStreamChannelCounts() ?? [] },
            preferredStereo: { preferredStereoChannels(for: $0) }
        )
        let aggregateStreams = aggregateID.outputStreamChannelCounts()
        if !layout.matches(bufferChannelCounts: aggregateStreams) {
            logger.warning("Lane layout \(layout.lanes.map(\.bufferIndex)) does not match aggregate streams \(aggregateStreams); lanes outside the buffer list stay silent")
        }
        let frameSize = (try? aggregateID.read(kAudioDevicePropertyBufferFrameSize, defaultValue: UInt32(512))) ?? 512
        let maxFrames = min(16_384, max(4_096, Int(frameSize) * 2))
        let capacity = LaneSet.capacityMs(for: subDeviceUIDs.map { laneSettings(for: $0) })
        return LaneSet(layout: layout, sampleRate: sampleRate, settings: { laneSettings(for: $0) }, maxDelayMs: capacity, maxFrames: maxFrames)
    }

    /// Reads a device's clock domain (0 = unknown / not shared).
    private func clockDomain(for uid: String) -> UInt32 {
        guard let id = audioDeviceID(for: uid) else { return 0 }
        return (try? id.read(kAudioDevicePropertyClockDomain, defaultValue: UInt32(0))) ?? 0
    }

    /// Applies the requested IO buffer to a lane aggregate before it starts. Skipped when a
    /// member is an audio interface (USB, Thunderbolt, …): the HAL runs a device at the
    /// smallest buffer any client asks for, so a request here would change the latency and
    /// CPU load of a DAW or amp simulator using the same interface.
    private func applyIOBufferIfSafe(aggregateID: AudioObjectID, subDeviceUIDs: [String]) {
        guard ioBufferFrames > 0, subDeviceUIDs.count > 1 else { return }
        let touchesInterface = subDeviceUIDs.contains { uid in
            guard let id = audioDeviceID(for: uid) else { return true }
            switch id.readTransportType() {
            case .builtIn, .bluetooth, .bluetoothLE, .airPlay, .hdmi, .displayPort, .virtual: return false
            default: return true
            }
        }
        guard !touchesInterface else {
            logger.info("IO buffer request skipped: group includes an audio interface")
            return
        }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var frames = UInt32(ioBufferFrames)
        let err = AudioObjectSetPropertyData(aggregateID, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &frames)
        if err != noErr {
            logger.warning("Could not set IO buffer to \(self.ioBufferFrames) frames (\(err))")
        }
    }

    // MARK: - Multi-Device Aggregate Configuration

    /// Resolved plan for FineTune's private wrapping aggregate: which hardware sub-devices
    /// to include, whether to stack them, and which one is the clock/main device.
    nonisolated struct AggregatePlan: Equatable {
        var subDeviceUIDs: [String]
        var isStacked: Bool
        var clockDeviceUID: String

        /// BetterTune: several hardware outputs render through per-device lanes.
        var isLaneMode: Bool { subDeviceUIDs.count > 1 }
    }

    /// Pure planning step for `buildAggregateDescription`.
    ///
    /// Three CoreAudio constraints drive this:
    ///   1. An aggregate device cannot be nested as a sub-device of another aggregate (the
    ///      wrapping aggregate would report 0 output channels). User-created aggregates are
    ///      therefore *flattened* into their hardware sub-devices via `expand`.
    ///   2. A *stacked* aggregate collapses a multichannel sub-device's output to a single
    ///      stereo pair, which discards the device's preferred (e.g. 3/4) stereo channel
    ///      assignment. A flattened single output is therefore kept *non-stacked*, exposing
    ///      every channel so the IO callback can place audio on the preferred channels.
    ///   3. The IO callback can only honour that placement when the wrapper exposes exactly
    ///      ONE output stream: preferred-channel indices are device-global, and the callback
    ///      locates the tap as the trailing input buffer(s). A flatten that yields several
    ///      sub-devices (or one device with several output streams) produces a multi-stream
    ///      wrapper where neither holds, so those stay stacked — which also makes
    ///      Multi-Output Device targets mirror correctly instead of playing one sub-device.
    ///
    /// - Parameters:
    ///   - outputUIDs: The user-selected output device UIDs (1 = single, >1 = mirroring).
    ///   - expand: Returns an aggregate's hardware sub-device UIDs, or `nil` for non-aggregates.
    ///   - outputStreamCount: Returns a device's output-stream count (0 if unknown).
    nonisolated static func planAggregate(
        outputUIDs: [String],
        expand: (String) -> [String]?,
        outputStreamCount: (String) -> Int
    ) -> AggregatePlan {
        precondition(!outputUIDs.isEmpty, "Must have at least one output device")

        var flatUIDs: [String] = []
        var didFlatten = false
        for uid in outputUIDs {
            if let subDevices = expand(uid), !subDevices.isEmpty {
                flatUIDs.append(contentsOf: subDevices)
                didFlatten = true
            } else {
                flatUIDs.append(uid)
            }
        }

        // De-duplicate while preserving order (a device could appear in more than one aggregate).
        var seen = Set<String>()
        flatUIDs = flatUIDs.filter { seen.insert($0).inserted }

        let isMirroring = outputUIDs.count > 1
        let isSingleFlatten = didFlatten && !isMirroring && flatUIDs.count == 1
        // BetterTune: several hardware outputs are never stacked. Each device keeps its own
        // buffers so the IO proc can delay, trim and correct it independently (lanes).
        let isStacked = flatUIDs.count > 1 ? false : !(isSingleFlatten && outputStreamCount(flatUIDs[0]) == 1)

        return AggregatePlan(
            subDeviceUIDs: flatUIDs,
            isStacked: isStacked,
            clockDeviceUID: flatUIDs[0]
        )
    }

    /// Builds aggregate device description for synchronized multi-device output.
    /// First device is clock source (no drift compensation), others sync to it via drift compensation.
    private func buildAggregateDescription(outputUIDs: [String], tapUUID: UUID, name: String) -> (description: [String: Any], plan: AggregatePlan) {
        precondition(!outputUIDs.isEmpty, "Must have at least one output device")

        let plan = Self.planAggregate(
            outputUIDs: outputUIDs,
            expand: { uid in
                // If this output is a user aggregate, return its hardware sub-devices so they can
                // be flattened into FineTune's aggregate (nested aggregates aren't supported).
                audioDeviceID(for: uid)?.aggregateSubDeviceUIDs()
            },
            outputStreamCount: { uid in
                audioDeviceID(for: uid)?.streamCount(scope: kAudioObjectPropertyScopeOutput) ?? 0
            }
        )

        if plan.subDeviceUIDs != outputUIDs {
            logger.info("Flattened output \(outputUIDs, privacy: .public) → sub-devices \(plan.subDeviceUIDs, privacy: .public) (stacked=\(plan.isStacked))")
        }

        // Build sub-device list - first device is clock source.
        // BetterTune: followers that share the clock's hardware clock domain need no
        // resampling; the rest are drift-compensated at the highest quality.
        let clockDomain = clockDomain(for: plan.clockDeviceUID)
        var subDevices: [[String: Any]] = []
        for (index, deviceUID) in plan.subDeviceUIDs.enumerated() {
            let sharesClock = index == 0 || (clockDomain != 0 && clockDomain == self.clockDomain(for: deviceUID))
            var entry: [String: Any] = [
                kAudioSubDeviceUIDKey: deviceUID,
                kAudioSubDeviceDriftCompensationKey: !sharesClock
            ]
            if !sharesClock {
                entry[kAudioSubDeviceDriftCompensationQualityKey] = kAudioAggregateDriftCompensationMaxQuality
            }
            subDevices.append(entry)
        }

        // Sub-tap drift comp must be OFF when the tap source and output share a clock domain:
        // Bluetooth (tap and output both follow the BT clock — enabling it makes the HAL insert/
        // delete a sample on the ~50ppm BT-vs-crystal offset every ~0.7s, the rhythmic call crackle)
        // and virtual sources (burst delivery looks like drift). ON for wired/USB where the crystal
        // domains genuinely differ. Defaults OFF on an unresolvable device (less wrong on unknown BT).
        let isPrimaryBTOutput = audioDeviceID(for: plan.clockDeviceUID)?.isBluetoothDevice() ?? true
        let tapDriftCompensation = !isTapSourceVirtual() && !isPrimaryBTOutput

        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: name,
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: plan.clockDeviceUID,
            kAudioAggregateDeviceClockDeviceKey: plan.clockDeviceUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            // Stacked mirrors the same audio to every sub-device (needed for multi-device output);
            // a single flattened aggregate stays non-stacked so all its channels stay addressable.
            kAudioAggregateDeviceIsStackedKey: plan.isStacked,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: subDevices,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapDriftCompensationKey: tapDriftCompensation,
                    kAudioSubTapUIDKey: tapUUID.uuidString
                ]
            ]
        ]
        return (description, plan)
    }

    private func isTapSourceVirtual() -> Bool {
        guard let uid = preferredTapSourceDeviceUID,
              let deviceID = audioDeviceID(for: uid) else { return false }
        return deviceID.isVirtualDevice()
    }

    /// Recreates the aggregate at the device's new rate on a Bluetooth A2DP↔SCO change. Recreation is
    /// the only reliable way to re-rate the IOProc — in-place nominal-rate or buffer-size writes
    /// silence a running aggregate's IOProc, which can't be reconfigured live. Routed through the
    /// destructive switch with `sourceAlreadySilent: true` so the old aggregate is force-silenced
    /// first (cutting the rate-mismatched garbage) before the rebuild, then volume ramps back up — a
    /// brief clean dip rather than a crackle. The switch can't be fully gapless: the BT link itself
    /// renegotiates across the profile change.
    func recreateForOutputRateChange() async throws {
        guard activated, let primaryUID = currentDeviceUIDs.first else { return }
        guard primaryResources.tapDescription != nil else { throw CrossfadeError.noTapDescription }
        beginIdleHold()
        defer { idleHold -= 1 }
        logger.info("[RATE] \(self.app.name): recreating aggregate at new rate")
        try await performDestructiveDeviceSwitch(to: primaryUID, allDeviceUIDs: currentDeviceUIDs, sourceAlreadySilent: true)
    }

    private func preferredStereoChannels(for deviceUID: String?) -> (left: Int, right: Int) {
        guard let deviceUID, let deviceID = audioDeviceID(for: deviceUID) else {
            return (0, 1)
        }
        return deviceID.preferredStereoChannelIndices()
    }

    /// Per-input-stream "is used" flags for `kAudioDevicePropertyIOProcStreamUsage`, or `nil`
    /// when there is nothing to disable. Only the trailing `outputCount` input streams (the
    /// process tap — the only input the audio callback reads) are marked used.
    static func inputStreamUsageFlags(inputCount: Int, outputCount: Int, isLaneMode: Bool = false) -> [UInt32]? {
        // outputCount == 0 also covers a failed stream-count read; an all-unused map would
        // disable the tap stream itself (the HAL delivers NULL buffers for unused streams).
        guard inputCount > 0, outputCount > 0 else { return nil }
        // BetterTune: a lane aggregate has one output stream per device but still only ONE tap
        // stream. Keeping `outputCount` inputs on would power up a member's hardware inputs
        // (e.g. an audio interface's preamps) and trigger the microphone prompt.
        let usedInputStreams = isLaneMode ? 1 : min(outputCount, inputCount)
        guard inputCount > usedInputStreams else { return nil }  // nothing extra to disable
        return (0..<inputCount).map { $0 >= inputCount - usedInputStreams ? 1 : 0 }
    }

    /// Tells the HAL that this IO proc does not use the wrapped device's *hardware input*
    /// streams, so they are never powered on — otherwise macOS treats a duplex output
    /// (e.g. a USB audio interface) as microphone use and prompts for permission.
    /// The audio callback only reads the trailing tap stream(s), so the map cannot change
    /// the audio it produces. No-op for plain output devices and the stacked path;
    /// failures are non-fatal — audio still works, the prompt may appear.
    private func disableHardwareInputStreams(aggregateID: AudioObjectID, procID: AudioDeviceIOProcID?, isLaneMode: Bool = false) {
        guard let procID else { return }

        let inputCount = aggregateID.streamCount(scope: kAudioObjectPropertyScopeInput)
        let outputCount = aggregateID.streamCount(scope: kAudioObjectPropertyScopeOutput)
        guard let flagsArray = Self.inputStreamUsageFlags(inputCount: inputCount, outputCount: outputCount, isLaneMode: isLaneMode) else { return }
        let usedInputStreams = flagsArray.reduce(0) { $0 + Int($1) }

        // AudioHardwareIOProcStreamUsage is a variable-length C struct:
        //   { void* mIOProc; UInt32 mNumberStreams; UInt32 mStreamIsOn[mNumberStreams]; }
        let headerSize = MemoryLayout<UnsafeMutableRawPointer>.size + MemoryLayout<UInt32>.size
        let totalSize = headerSize + inputCount * MemoryLayout<UInt32>.size
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: totalSize,
            alignment: MemoryLayout<UnsafeMutableRawPointer>.alignment
        )
        defer { raw.deallocate() }

        raw.storeBytes(of: unsafeBitCast(procID, to: UnsafeMutableRawPointer.self), as: UnsafeMutableRawPointer.self)
        raw.storeBytes(of: UInt32(inputCount), toByteOffset: MemoryLayout<UnsafeMutableRawPointer>.size, as: UInt32.self)
        let flags = raw.advanced(by: headerSize)
        for (i, isUsed) in flagsArray.enumerated() {
            flags.advanced(by: i * MemoryLayout<UInt32>.size).storeBytes(of: isUsed, as: UInt32.self)
        }

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyIOProcStreamUsage,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        let err = AudioObjectSetPropertyData(aggregateID, &address, 0, nil, UInt32(totalSize), raw)
        if err == noErr {
            logger.info("Disabled \(inputCount - usedInputStreams) hardware input stream(s); kept \(usedInputStreams) tap stream(s)")
        } else {
            logger.warning("Could not disable hardware input streams (\(err)); microphone permission may be requested")
        }
    }

    private func outputStreamIndex(for deviceUID: String?) -> UInt? {
        guard let deviceUID, let deviceID = audioDeviceID(for: deviceUID) else {
            return nil
        }
        return try? deviceID.firstOutputStreamIndex()
    }

    private func audioDeviceID(for deviceUID: String) -> AudioDeviceID? {
        if let monitored = deviceMonitor?.device(for: deviceUID)?.id {
            return monitored
        }

        guard let deviceIDs = try? AudioObjectID.readDeviceList() else { return nil }
        for id in deviceIDs {
            if (try? id.readDeviceUID()) == deviceUID {
                return id
            }
        }
        return nil
    }

    private func maybeLogEQBypass(for tapID: AudioObjectID) {
        guard !didLogEQBypassForMultichannel else { return }
        guard let asbd = try? tapID.readAudioTapStreamBasicDescription() else { return }
        guard asbd.mChannelsPerFrame != 2 else { return }

        didLogEQBypassForMultichannel = true
        logger.info("EQ processing is stereo-only and will be bypassed for tap format with \(asbd.mChannelsPerFrame) channels.")
    }

    /// Creates a process tap, preferring a device-stream tap to preserve multichannel routing.
    /// Falls back to stereo mixdown if stream-specific tap creation fails.
    private func createProcessTap(preferredDeviceUID: String?) throws -> (description: CATapDescription, tapID: AudioObjectID) {
        var lastError: OSStatus = noErr

        if let deviceUID = preferredDeviceUID {
            if let outputStream = outputStreamIndex(for: deviceUID) {
                let streamTap = CATapDescription(processes: app.processObjectIDs, deviceUID: deviceUID, stream: outputStream)
                streamTap.uuid = UUID()
                streamTap.muteBehavior = .mutedWhenTapped
                streamTap.isPrivate = true

                var tapID: AudioObjectID = .unknown
                let err = AudioHardwareCreateProcessTap(streamTap, &tapID)
                if err == noErr {
                    logger.info("Created stream-specific tap for device \(deviceUID, privacy: .public) (stream \(outputStream))")
                    maybeLogEQBypass(for: tapID)
                    return (streamTap, tapID)
                }

                lastError = err
                logger.warning("Stream-specific tap creation failed for device \(deviceUID, privacy: .public) stream \(outputStream): \(err). Falling back to stereo mixdown.")
            } else {
                logger.warning("Could not resolve an output stream index for device \(deviceUID, privacy: .public). Falling back to stereo mixdown.")
            }
        }

        let mixdownTap = CATapDescription(stereoMixdownOfProcesses: app.processObjectIDs)
        mixdownTap.uuid = UUID()
        mixdownTap.muteBehavior = .mutedWhenTapped
        mixdownTap.isPrivate = true

        var mixdownTapID: AudioObjectID = .unknown
        let mixdownErr = AudioHardwareCreateProcessTap(mixdownTap, &mixdownTapID)
        guard mixdownErr == noErr else {
            throw NSError(
                domain: NSOSStatusErrorDomain,
                code: Int(mixdownErr),
                userInfo: [
                    NSLocalizedDescriptionKey: "Failed to create process tap (stream-specific err: \(lastError), mixdown err: \(mixdownErr))"
                ]
            )
        }

        if preferredDeviceUID != nil {
            logger.info("Using stereo mixdown tap fallback")
        }
        maybeLogEQBypass(for: mixdownTapID)
        return (mixdownTap, mixdownTapID)
    }

    // MARK: - Idle suspension

    var isIdleSuspended: Bool { idle?.isPaused == true }
    /// A resume failed: the aggregate stays stopped and the engine must recreate this tap.
    var idleNeedsRebuild: Bool { idle?.resumeFailed == true }

    /// About once a second from the engine. Pauses the aggregate's IO after 10 s of silence from
    /// the app's processes; the property listeners in the suspender resume it.
    func idleTick(enabled: Bool, now: TimeInterval) {
        guard activated, !_invalidating else { return }
        guard enabled else { releaseIdle(wake: true); return }
        let aggID = primaryResources.aggregateDeviceID
        guard aggID.isValid, let proc = primaryResources.deviceProcID else { return }
        if idleAggregateID != aggID { releaseIdle(wake: false) }
        if idle == nil {
            let hal = idleHAL
            let pids = Set(app.processObjectIDs.compactMap { try? hal.processPID(of: $0) } + [app.id])
            let handle = AggregateHandle(id: aggID)
            let ioProc = IOProcHandle(token: 0, proc: proc)
            idle = CaptureIdleSuspender(
                hal: hal, captures: { pids.contains($0) },
                startIO: { try hal.start(handle, ioProc: ioProc) },
                stopIO: { try hal.stop(handle, ioProc: ioProc) })
            idleAggregateID = aggID
        }
        guard let suspender = idle else { return }
        let blocked = idleHold > 0 || isSwitching || crossfadeTask != nil || crossfadeState.isActive
            || secondaryResources.isActive || _forceSilence
        if let epoch = suspender.evaluate(now: now, blocked: blocked) {
            // AudioDeviceStop waits for the IO callback: not on the main actor.
            DispatchQueue.global(qos: .userInitiated).async { suspender.pause(epoch: epoch) }
        }
    }

    private func releaseIdle(wake: Bool) {
        guard let s = idle else { return }
        if wake, s.isPaused {
            s.wake()
            // Keep the suspender: idleNeedsRebuild stays true until the tap is recreated.
            if s.resumeFailed { return }
        }
        s.dispose()
        idle = nil
        idleAggregateID = .unknown
    }

    /// Switches and rate changes need the aggregate running, and nothing may pause it meanwhile.
    private func beginIdleHold() {
        idleHold += 1
        idle?.wake()
    }

    func activate(initial: TapInitialState) throws {
        guard !activated else { return }

        logger.debug("Activating tap for \(self.app.name)")

        // Reset health tracking for fresh activation
        _lastRenderHostTime = 0
        _activationHostTime = mach_absolute_time()
        _hasRenderedAudio = false

        // Create process tap. Prefer stream-specific tap for multichannel devices to avoid
        // stereo matrix attenuation on interfaces with many output channels.
        let (tapDesc, tapID) = try createProcessTap(preferredDeviceUID: preferredTapSourceDeviceUID)
        primaryResources.tapDescription = tapDesc
        let preferred = preferredStereoChannels(for: targetDeviceUIDs.first)
        _primaryPreferredStereoLeftChannel = preferred.left
        _primaryPreferredStereoRightChannel = preferred.right

        primaryResources.tapID = tapID
        logger.debug("Created process tap #\(tapID)")

        // Build multi-device aggregate description
        // First device is clock source, others have drift compensation for sync
        let (description, plan) = buildAggregateDescription(
            outputUIDs: targetDeviceUIDs,
            tapUUID: tapDesc.uuid,
            name: "BetterTune-\(app.id)"
        )

        var err: OSStatus
        var aggID: AudioObjectID = .unknown
        err = AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggID)
        guard err == noErr else {
            cleanupPartialActivation()
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(err), userInfo: [NSLocalizedDescriptionKey: "Failed to create aggregate device: \(err)"])
        }
        primaryResources.aggregateDeviceID = aggID
        CrashGuard.trackDevice(aggID)

        guard primaryResources.aggregateDeviceID.waitUntilReady(timeout: 2.0) else {
            cleanupPartialActivation()
            throw NSError(domain: "ProcessTapController", code: -1, userInfo: [NSLocalizedDescriptionKey: "Aggregate device not ready within timeout"])
        }

        logger.debug("Created aggregate device #\(self.primaryResources.aggregateDeviceID)")

        // Compute ramp coefficient from actual device sample rate.
        // Formula: coeff = 1 - exp(-1 / (sampleRate * rampTime))
        // This gives exponential smoothing where the signal reaches ~63% of target in rampTime.
        // 30ms ramp prevents audible clicks when volume changes abruptly.
        let sampleRate: Float64
        if let deviceSampleRate = try? primaryResources.aggregateDeviceID.readNominalSampleRate() {
            sampleRate = deviceSampleRate
            logger.info("Device sample rate: \(sampleRate) Hz")
        } else {
            sampleRate = 48000
            logger.warning("Failed to read sample rate, using default: \(sampleRate) Hz")
        }
        let rampTimeSeconds: Float = 0.030  // 30ms - fast enough to feel responsive, slow enough to avoid clicks
        rampCoefficient = 1 - exp(-1 / (Float(sampleRate) * rampTimeSeconds))
        logger.debug("Ramp coefficient: \(self.rampCoefficient)")

        eqProcessor = EQProcessor(sampleRate: sampleRate)
        autoEQProcessor = AutoEQProcessor(sampleRate: sampleRate)
        loudnessEqualizerProcessor = LoudnessEqualizer(settings: initial.loudnessEqualizerSettings, sampleRate: Float(sampleRate))
        loudnessCompensator = LoudnessCompensator(sampleRate: sampleRate)

        // BetterTune: master/device EQ and per-device lanes
        masterEQSettings = initial.masterEQ
        deviceEQSettings = initial.deviceEQ
        laneSettingsByUID.merge(initial.laneSettings) { _, new in new }
        ioBufferFrames = initial.ioBufferFrames
        let masterEQ = EQProcessor(sampleRate: sampleRate)
        masterEQ.updateSettings(initial.masterEQ)
        masterEQProcessor = masterEQ
        let deviceEQ = EQProcessor(sampleRate: sampleRate)
        deviceEQ.updateSettings(initial.deviceEQ)
        deviceEQProcessor = deviceEQ
        primaryLanes = plan.isLaneMode
            ? makeLaneSet(subDeviceUIDs: plan.subDeviceUIDs, aggregateID: primaryResources.aggregateDeviceID, sampleRate: sampleRate)
            : nil

        // Apply persisted state to fresh processors before AudioDeviceStart so the
        // first IOProc callback sees correct EQ/AutoEQ/Loudness coefficients.
        eqProcessor?.updateSettings(initial.eqSettings)
        autoEQProcessor?.setPreampEnabled(initial.autoEQPreampEnabled)
        if let profile = initial.autoEQProfile {
            autoEQProcessor?.updateProfile(profile)
        }
        loudnessCompensator?.setEnabled(initial.loudnessCompensationEnabled)
        if initial.loudnessCompensationEnabled {
            loudnessCompensator?.updateForVolume(initial.loudnessVolume)
        }
        _lastLoudnessVolume = initial.loudnessVolume

        // Create IO proc with gain processing
        nextCallbackID += 1
        _primaryCallbackID = nextCallbackID
        let activateCallbackID = nextCallbackID
        err = AudioDeviceCreateIOProcIDWithBlock(&primaryResources.deviceProcID, primaryResources.aggregateDeviceID, nil) { @Sendable [weak self] _, inInputData, _, outOutputData, _ in
            guard let self else {
                // Zero output to prevent garbage audio if controller is deallocated
                let outputs = UnsafeMutableAudioBufferListPointer(outOutputData)
                for buf in outputs {
                    if let data = buf.mData { memset(data, 0, Int(buf.mDataByteSize)) }
                }
                return
            }
            self.processAudioCallback(inInputData, to: outOutputData, callbackID: activateCallbackID)
        }
        guard err == noErr else {
            cleanupPartialActivation()
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(err), userInfo: [NSLocalizedDescriptionKey: "Failed to create IO proc: \(err)"])
        }

        disableHardwareInputStreams(aggregateID: primaryResources.aggregateDeviceID, procID: primaryResources.deviceProcID, isLaneMode: plan.isLaneMode)
        applyIOBufferIfSafe(aggregateID: primaryResources.aggregateDeviceID, subDeviceUIDs: plan.subDeviceUIDs)

        // Seed the ramp target before AudioDeviceStart so the first IOProc callback
        // ramps from userVolume→userVolume (no-op) instead of 1.0→userVolume.
        _primaryCurrentVolume = _volume

        // Reset output gate to armed; size the ramp/hold windows from device sample rate.
        _outputGateRawPhase = 0
        _outputGateProgress = 0
        _outputGateSilentSamples = 0
        _outputGateRampSamples = Float(sampleRate) * 0.040
        // BetterTune: the gate only softens the very first buffer after (re)activation. FineTune
        // re-armed it after 200 ms of silence, which muted the first buffer of every note played
        // after a pause and faded it in over 40 ms (cut attacks, FineTune PR #388).
        _outputGateSilenceHoldSamples = Int32.max

        err = AudioDeviceStart(primaryResources.aggregateDeviceID, primaryResources.deviceProcID)
        guard err == noErr else {
            cleanupPartialActivation()
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(err), userInfo: [NSLocalizedDescriptionKey: "Failed to start device: \(err)"])
        }

        // Track current devices for external queries
        currentDeviceUIDs = targetDeviceUIDs

        activated = true
        logger.info("Tap activated for \(self.app.name) on \(self.targetDeviceUIDs.count) device(s)")
    }

    /// Switch to a single device (convenience for backward compatibility).
    /// - Parameter sourceDeviceDead: If true, skips crossfade (source has no audio to blend from).
    func switchDevice(to newDeviceUID: String, preferredTapSourceDeviceUID: String? = nil, sourceDeviceDead: Bool = false) async throws {
        try await updateDevices(to: [newDeviceUID], preferredTapSourceDeviceUID: preferredTapSourceDeviceUID, sourceDeviceDead: sourceDeviceDead)
    }

    /// Updates output devices using crossfade for seamless transition.
    /// Creates a second tap+aggregate for the new device set, crossfades, then destroys the old one.
    /// - Parameter sourceDeviceDead: If true, skips crossfade and uses destructive switch
    ///   (the source device is disconnected, so there's no audio to blend from).
    func updateDevices(to newDeviceUIDs: [String], preferredTapSourceDeviceUID: String? = nil, sourceDeviceDead: Bool = false) async throws {
        precondition(!newDeviceUIDs.isEmpty, "Must have at least one target device")
        self.preferredTapSourceDeviceUID = preferredTapSourceDeviceUID

        guard activated else {
            targetDeviceUIDs = newDeviceUIDs
            return
        }

        // The same switch is already running: nothing to add.
        if newDeviceUIDs == inFlightDeviceUIDs { return }
        // A destructive switch cannot be interrupted: remember the latest request and apply it
        // right after the running switch lands, instead of silently dropping it.
        if destructiveInFlight {
            pendingTargetUIDs = newDeviceUIDs
            inFlightDeviceUIDs = newDeviceUIDs
            return
        }
        // A request back to the set the tap still plays while a crossfade to another set is under
        // way: abandon that crossfade instead of letting it land on the stale target.
        if newDeviceUIDs == currentDeviceUIDs, inFlightDeviceUIDs != nil, let pending = crossfadeTask {
            logger.info("[UPDATE] Reverting an in-flight switch for \(self.app.name)")
            inFlightDeviceUIDs = nil
            pending.cancel()
            return
        }
        guard newDeviceUIDs != currentDeviceUIDs else { return }
        inFlightDeviceUIDs = newDeviceUIDs
        defer { if inFlightDeviceUIDs == newDeviceUIDs { inFlightDeviceUIDs = nil } }
        beginIdleHold()
        defer { idleHold -= 1 }

        let startTime = CFAbsoluteTimeGetCurrent()
        logger.info("[UPDATE] Switching \(self.app.name) to \(newDeviceUIDs.count) device(s)\(sourceDeviceDead ? " (source dead)" : "")")

        // For now, crossfade uses the first (primary) device
        // All devices in the aggregate will be included
        let primaryDeviceUID = newDeviceUIDs[0]
        var landedUIDs = newDeviceUIDs

        if sourceDeviceDead {
            // Source device is disconnected — no audio to crossfade from.
            // Go straight to destructive switch with shortened settle time.
            guard primaryResources.tapDescription != nil else {
                throw CrossfadeError.noTapDescription
            }
            landedUIDs = try await runDestructiveSwitch(to: newDeviceUIDs, sourceAlreadySilent: true)
        } else {
            crossfadeTask?.cancel()
            let task = Task {
                try await performCrossfadeSwitch(to: primaryDeviceUID, allDeviceUIDs: newDeviceUIDs)
            }
            crossfadeTask = task
            // A cancelled or failed switch must not leave a finished task blocking idle suspension.
            defer { if crossfadeTask == task { crossfadeTask = nil } }
            do {
                try await task.value
            } catch is CancellationError {
                logger.info("[UPDATE] Crossfade cancelled by invalidate()")
                return
            } catch {
                logger.warning("[UPDATE] Crossfade failed: \(error.localizedDescription), using fallback")
                guard primaryResources.tapDescription != nil else {
                    throw CrossfadeError.noTapDescription
                }
                // The crossfade is over; a revert must not try to cancel it any more.
                if crossfadeTask == task { crossfadeTask = nil }
                landedUIDs = try await runDestructiveSwitch(to: newDeviceUIDs)
            }
        }

        targetDeviceUIDs = landedUIDs
        currentDeviceUIDs = landedUIDs

        let endTime = CFAbsoluteTimeGetCurrent()
        logger.info("[UPDATE] === END === Total time: \((endTime - startTime) * 1000)ms")
    }

    /// Runs a destructive switch and then any target requested while it was running.
    /// Returns the set the tap ended on. Owns `inFlightDeviceUIDs` until it returns.
    private func runDestructiveSwitch(to uids: [String], sourceAlreadySilent: Bool = false) async throws -> [String] {
        destructiveInFlight = true
        pendingTargetUIDs = nil
        defer { destructiveInFlight = false; pendingTargetUIDs = nil; inFlightDeviceUIDs = nil }
        var landed = uids
        try await performDestructiveDeviceSwitch(to: uids[0], allDeviceUIDs: uids, sourceAlreadySilent: sourceAlreadySilent)
        while let next = pendingTargetUIDs {
            pendingTargetUIDs = nil
            if next == landed { break }
            logger.info("[UPDATE] Applying target requested during the switch")
            inFlightDeviceUIDs = next
            try await performDestructiveDeviceSwitch(to: next[0], allDeviceUIDs: next)
            landed = next
        }
        return landed
    }

    /// Refreshes the process tap source (stream-specific ↔ stereo mixdown) without changing
    /// the output device. Used when the system default changes and an explicitly-routed app's
    /// stream-specific tap becomes stale (captures silence on the old default's stream).
    func refreshTapSource(_ preferredDeviceUID: String?) async throws {
        let oldPreferred = self.preferredTapSourceDeviceUID
        self.preferredTapSourceDeviceUID = preferredDeviceUID
        guard activated, let primaryUID = currentDeviceUIDs.first else { return }
        guard oldPreferred != preferredDeviceUID else { return }
        beginIdleHold()
        defer { idleHold -= 1 }

        let allUIDs = currentDeviceUIDs
        logger.info("[REFRESH] Tap source changing for \(self.app.name): \(oldPreferred ?? "mixdown") → \(preferredDeviceUID ?? "mixdown")")

        crossfadeTask?.cancel()
        let task = Task {
            try await performCrossfadeSwitch(to: primaryUID, allDeviceUIDs: allUIDs)
        }
        crossfadeTask = task
        defer { if crossfadeTask == task { crossfadeTask = nil } }
        do {
            try await task.value
        } catch is CancellationError {
            logger.info("[REFRESH] Tap source refresh cancelled")
            return
        } catch {
            logger.warning("[REFRESH] Crossfade failed, using destructive switch: \(error.localizedDescription)")
            guard primaryResources.tapDescription != nil else {
                throw CrossfadeError.noTapDescription
            }
            try await performDestructiveDeviceSwitch(to: primaryUID, allDeviceUIDs: allUIDs)
        }

        logger.info("[REFRESH] Tap source refresh complete for \(self.app.name)")
    }

    /// Tears down the tap and releases all CoreAudio resources.
    /// Safe to call multiple times - subsequent calls are no-ops.
    private var _invalidating = false
    func invalidate() {
        guard beginInvalidation() else { return }
        defer { endInvalidation() }

        // destroyAsync() captures IDs, clears instance state immediately,
        // then dispatches blocking teardown to a background queue.
        // Safe even if activate() is called again before cleanup completes.
        // A secondary IO proc may still be inside a callback until its stop returns, so the
        // objects it reads stay alive until the teardown completion has run.
        let keepAlive = SecondaryKeepAlive([
            secondaryEQProcessor, secondaryAutoEQProcessor, secondaryLoudnessCompensator,
            secondaryLoudnessEqualizerProcessor, secondaryMasterEQProcessor, secondaryDeviceEQProcessor, secondaryLanes,
        ])
        secondaryResources.destroyAsync { _ = keepAlive }
        primaryResources.destroyAsync()

        logger.info("Tap invalidated for \(self.app.name)")
    }

    /// Holds objects alive across an asynchronous teardown.
    private final class SecondaryKeepAlive: @unchecked Sendable {
        let items: [AnyObject?]
        init(_ items: [AnyObject?]) { self.items = items }
    }

    /// Quit-time invalidation: both IO procs are stopped and destroyed before this returns, so
    /// the process cannot exit with a muting tap or aggregate left behind.
    func invalidateBlocking(timeout: TimeInterval) {
        guard beginInvalidation() else { return }
        defer { endInvalidation() }

        nonisolated(unsafe) var secondary = secondaryResources
        nonisolated(unsafe) var primary = primaryResources
        secondaryResources = TapResources()
        primaryResources = TapResources()
        let done = DispatchGroup()
        done.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            secondary.destroy()
            primary.destroy()
            done.leave()
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            logger.warning("Tap teardown for \(self.app.name) did not finish within \(timeout)s")
        }
        logger.info("Tap invalidated (blocking) for \(self.app.name)")
    }

    /// Awaitable invalidation: suspends until CoreAudio resources are fully
    /// destroyed. Prevents orphaned IO procs when a new tap is created immediately after.
    func invalidateAsync() async {
        guard beginInvalidation() else { return }
        defer { endInvalidation() }

        // Await full teardown of both resource sets (uses .userInitiated QoS for timely cleanup)
        await withCheckedContinuation { continuation in
            secondaryResources.destroyAsync(on: .global(qos: .userInitiated)) {
                continuation.resume()
            }
        }
        await withCheckedContinuation { continuation in
            primaryResources.destroyAsync(on: .global(qos: .userInitiated)) {
                continuation.resume()
            }
        }

        logger.info("Tap invalidated (async) for \(self.app.name)")
    }

    // MARK: - Invalidation Helpers

    /// Shared preamble for invalidation. Returns false if already invalidating or not activated.
    private func beginInvalidation() -> Bool {
        guard activated, !_invalidating else { return false }
        _invalidating = true
        activated = false
        releaseIdle(wake: false)

        _lastRenderHostTime = 0
        _activationHostTime = 0
        _hasRenderedAudio = false

        crossfadeTask?.cancel()
        crossfadeTask = nil

        logger.debug("Invalidating tap for \(self.app.name)")

        crossfadeState.complete()
        _primaryCallbackID = 0
        _secondaryCallbackID = 0

        return true
    }

    /// Shared epilogue for invalidation. Clears EQ state and resets the reentrant guard.
    private func endInvalidation() {
        secondaryEQProcessor = nil
        secondaryAutoEQProcessor = nil
        secondaryLoudnessCompensator = nil
        secondaryLoudnessEqualizerProcessor = nil
        secondaryMasterEQProcessor = nil
        secondaryDeviceEQProcessor = nil
        secondaryLanes = nil
        _invalidating = false
    }

    isolated deinit {
        invalidate()
        primaryStereoScratch.deallocate()
        secondaryStereoScratch.deallocate()
    }

    // MARK: - Crossfade Operations

    private func performCrossfadeSwitch(to primaryDeviceUID: String, allDeviceUIDs: [String]? = nil) async throws {
        let deviceUIDs = allDeviceUIDs ?? [primaryDeviceUID]

        // Re-entrant guard (ORCH-001): if already switching, tear down in-progress secondary
        if isSwitching {
            logger.warning("[CROSSFADE] Re-entrant switch detected — tearing down in-progress secondary")
            cleanupSecondaryTap()
            crossfadeState.complete()
        }
        isSwitching = true
        defer { isSwitching = false }

        logger.info("[CROSSFADE] Step 1: Reading device volumes for compensation")

        var isBluetoothDestination = false
        if let destDevice = deviceMonitor?.device(for: primaryDeviceUID) {
            let transport = destDevice.id.readTransportType()
            isBluetoothDestination = (transport == .bluetooth || transport == .bluetoothLE)
            logger.debug("[CROSSFADE] Destination device: BT=\(isBluetoothDestination)")
        }

        logger.info("[CROSSFADE] Step 2: Preparing crossfade state")

        // Enter warmingUp phase before tap creation so audio callbacks see correct state.
        // totalSamples is set inside createSecondaryTap after reading sample rate.
        // LIFE-004/005: Ensure secondary tap is cleaned up if crossfade fails or is cancelled.
        // Registered before the secondary exists so a failing createSecondaryTap cannot leave the
        // state stuck in warmingUp (that blocks idle suspension and pins the VU meter).
        var crossfadeCompleted = false
        defer {
            if !crossfadeCompleted {
                logger.warning("[CROSSFADE] Cleaning up secondary tap after failure/cancellation")
                cleanupSecondaryTap()
                crossfadeState.complete()
            }
        }

        crossfadeState.beginWarmup()

        logger.info("[CROSSFADE] Step 3: Creating secondary tap for \(deviceUIDs.count) device(s)")
        try createSecondaryTap(for: deviceUIDs)

        if isBluetoothDestination {
            logger.info("[CROSSFADE] Destination is Bluetooth - using extended warmup")
        }

        let warmupMs = isBluetoothDestination ? 300 : 50
        logger.info("[CROSSFADE] Step 4: Waiting for secondary tap warmup (\(warmupMs)ms)...")
        try await Task.sleep(for: .milliseconds(UInt64(warmupMs)))

        // Transition to crossfading phase now that warmup sleep has elapsed
        crossfadeState.beginCrossfading()
        logger.info("[CROSSFADE] Step 5: Crossfade in progress (\(CrossfadeConfig.duration * 1000)ms)")

        let timeoutMs = Int(CrossfadeConfig.duration * 1000) + (isBluetoothDestination ? 400 : 100)
        let pollIntervalMs: UInt64 = 5
        var elapsedMs: Int = 0

        while (!crossfadeState.isCrossfadeComplete || !crossfadeState.isWarmupComplete) && elapsedMs < timeoutMs {
            try await Task.sleep(for: .milliseconds(pollIntervalMs))
            elapsedMs += Int(pollIntervalMs)
        }

        // Handle timeout - force completion if progress incomplete
        let progressAtTimeout = crossfadeState.progress
        // A secondary that never rendered must not replace the working primary.
        guard crossfadeState.shouldPromoteAfterWait else {
            logger.error("[CROSSFADE] Secondary never rendered a buffer - keeping the primary")
            throw CrossfadeError.secondaryTapFailed
        }
        if progressAtTimeout < 1.0 {
            logger.warning("[CROSSFADE] Timeout at \(progressAtTimeout * 100)% - forcing completion")
            crossfadeState.progress = 1.0
        }

        // Verify secondary tap is valid before promotion
        guard secondaryResources.aggregateDeviceID.isValid, secondaryResources.deviceProcID != nil else {
            logger.error("[CROSSFADE] Secondary tap invalid after timeout")
            // defer will handle cleanup (cleanupSecondaryTap + crossfadeState.complete)
            throw CrossfadeError.secondaryTapFailed
        }

        try await Task.sleep(for: .milliseconds(10))

        logger.info("[CROSSFADE] Crossfade complete, promoting secondary")

        destroyPrimaryTap()
        promoteSecondaryToPrimary()

        crossfadeState.complete()
        crossfadeCompleted = true

        logger.info("[CROSSFADE] Complete")
    }

    private func createSecondaryTap(for outputUIDs: [String]) throws {
        precondition(!outputUIDs.isEmpty, "Must have at least one output device")

        let (tapDesc, tapID) = try createProcessTap(preferredDeviceUID: preferredTapSourceDeviceUID)
        secondaryResources.tapDescription = tapDesc
        let preferred = preferredStereoChannels(for: outputUIDs.first)
        _secondaryPreferredStereoLeftChannel = preferred.left
        _secondaryPreferredStereoRightChannel = preferred.right

        secondaryResources.tapID = tapID
        logger.debug("[CROSSFADE] Created secondary tap #\(tapID)")

        // Build multi-device aggregate description using helper
        let (description, plan) = buildAggregateDescription(
            outputUIDs: outputUIDs,
            tapUUID: tapDesc.uuid,
            name: "BetterTune-\(app.id)-secondary"
        )

        var err: OSStatus
        var aggID: AudioObjectID = .unknown
        err = AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggID)
        guard err == noErr else {
            // TapResources.destroy() handles correct teardown order + CrashGuard.untrackDevice
            secondaryResources.destroy()
            throw CrossfadeError.aggregateCreationFailed(err)
        }
        secondaryResources.aggregateDeviceID = aggID
        CrashGuard.trackDevice(aggID)

        guard secondaryResources.aggregateDeviceID.waitUntilReady(timeout: 2.0) else {
            secondaryResources.destroy()
            throw CrossfadeError.deviceNotReady
        }

        logger.debug("[CROSSFADE] Created secondary aggregate #\(self.secondaryResources.aggregateDeviceID)")

        let sampleRate: Double
        if let deviceSampleRate = try? secondaryResources.aggregateDeviceID.readNominalSampleRate() {
            sampleRate = deviceSampleRate
        } else {
            sampleRate = 48000
        }
        crossfadeState.totalSamples = CrossfadeConfig.totalSamples(at: sampleRate)

        let rampTimeSeconds: Float = 0.030
        secondaryRampCoefficient = 1 - exp(-1 / (Float(sampleRate) * rampTimeSeconds))

        _secondaryCurrentVolume = _primaryCurrentVolume

        // Create independent EQ processors for the secondary tap.
        // Each tap needs its own biquad delay buffers — sharing would corrupt filter state
        // because both callbacks run concurrently on different HAL I/O threads.
        let secEQ = EQProcessor(sampleRate: sampleRate)
        if let settings = eqProcessor?.currentSettings {
            secEQ.updateSettings(settings)
        }
        secondaryEQProcessor = secEQ

        let secAutoEQ = AutoEQProcessor(sampleRate: sampleRate)
        // The user's preamp choice must survive the swap (a fresh processor defaults to on).
        secAutoEQ.adoptSettings(from: autoEQProcessor)
        secondaryAutoEQProcessor = secAutoEQ

        let secLoudnessEqualizer = LoudnessEqualizer(settings: loudnessEqualizerProcessor?.currentSettings ?? LoudnessEqualizerSettings(), sampleRate: Float(sampleRate))
        secondaryLoudnessEqualizerProcessor = secLoudnessEqualizer

        let secLoudness = LoudnessCompensator(sampleRate: sampleRate)
        secLoudness.updateForVolume(_lastLoudnessVolume)
        if !(loudnessCompensator?.isEnabled ?? false) { secLoudness.setEnabled(false) }
        secondaryLoudnessCompensator = secLoudness

        let secMasterEQ = EQProcessor(sampleRate: sampleRate)
        secMasterEQ.updateSettings(masterEQSettings)
        secondaryMasterEQProcessor = secMasterEQ
        let secDeviceEQ = EQProcessor(sampleRate: sampleRate)
        secDeviceEQ.updateSettings(deviceEQSettings)
        secondaryDeviceEQProcessor = secDeviceEQ
        secondaryLanes = plan.isLaneMode
            ? makeLaneSet(subDeviceUIDs: plan.subDeviceUIDs, aggregateID: secondaryResources.aggregateDeviceID, sampleRate: sampleRate)
            : nil

        nextCallbackID += 1
        _secondaryCallbackID = nextCallbackID
        let secondaryCallbackID = nextCallbackID
        err = AudioDeviceCreateIOProcIDWithBlock(&secondaryResources.deviceProcID, secondaryResources.aggregateDeviceID, nil) { @Sendable [weak self] _, inInputData, _, outOutputData, _ in
            guard let self else {
                // Zero output to prevent garbage audio if controller is deallocated
                let outputs = UnsafeMutableAudioBufferListPointer(outOutputData)
                for buf in outputs {
                    if let data = buf.mData { memset(data, 0, Int(buf.mDataByteSize)) }
                }
                return
            }
            self.processAudioCallback(inInputData, to: outOutputData, callbackID: secondaryCallbackID)
        }
        guard err == noErr else {
            secondaryResources.destroy()
            throw CrossfadeError.tapCreationFailed(err)
        }

        disableHardwareInputStreams(aggregateID: secondaryResources.aggregateDeviceID, procID: secondaryResources.deviceProcID, isLaneMode: plan.isLaneMode)
        applyIOBufferIfSafe(aggregateID: secondaryResources.aggregateDeviceID, subDeviceUIDs: plan.subDeviceUIDs)

        err = AudioDeviceStart(secondaryResources.aggregateDeviceID, secondaryResources.deviceProcID)
        guard err == noErr else {
            secondaryResources.destroy()
            throw CrossfadeError.tapCreationFailed(err)
        }

        logger.debug("[CROSSFADE] Secondary tap started")
    }

    private func destroyPrimaryTap() {
        primaryResources.destroyAsync()
    }

    /// Tears down any in-progress secondary tap (used by re-entrant crossfade guard).
    private func cleanupSecondaryTap() {
        _secondaryCallbackID = 0
        _secondaryPeakLevel = 0
        if secondaryResources.isActive { secondaryResources.destroy() }
        secondaryEQProcessor = nil
        secondaryAutoEQProcessor = nil
        secondaryLoudnessCompensator = nil
        secondaryLoudnessEqualizerProcessor = nil
        secondaryMasterEQProcessor = nil
        secondaryDeviceEQProcessor = nil
        secondaryLanes = nil
    }

    private func promoteSecondaryToPrimary() {
        primaryResources = secondaryResources
        secondaryResources = TapResources()

        if let deviceSampleRate = try? primaryResources.aggregateDeviceID.readNominalSampleRate() {
            let rampTimeSeconds: Float = 0.030
            rampCoefficient = 1 - exp(-1 / (Float(deviceSampleRate) * rampTimeSeconds))
        }

        // Adopt secondary EQ processors as primary.
        // The old primary processors may still be referenced by a just-completed primary callback,
        // so defer their deallocation to ensure no use-after-free on the RT thread.
        let oldEQ = eqProcessor
        let oldAutoEQ = autoEQProcessor
        let oldLoudness = loudnessCompensator
        let oldLoudnessEqualizer = loudnessEqualizerProcessor
        let oldMasterEQ = masterEQProcessor
        let oldDeviceEQ = deviceEQProcessor
        let oldLanes = primaryLanes
        eqProcessor = secondaryEQProcessor
        autoEQProcessor = secondaryAutoEQProcessor
        loudnessCompensator = secondaryLoudnessCompensator
        loudnessEqualizerProcessor = secondaryLoudnessEqualizerProcessor
        masterEQProcessor = secondaryMasterEQProcessor
        deviceEQProcessor = secondaryDeviceEQProcessor
        primaryLanes = secondaryLanes
        secondaryEQProcessor = nil
        secondaryAutoEQProcessor = nil
        secondaryLoudnessCompensator = nil
        secondaryLoudnessEqualizerProcessor = nil
        secondaryMasterEQProcessor = nil
        secondaryDeviceEQProcessor = nil
        secondaryLanes = nil

        // Deferred cleanup: hold old processors alive briefly so any in-flight RT callback
        // that read the pointer before the swap finishes its buffer without accessing freed memory.
        // 0.5s is conservative — audio callbacks run at ~5ms intervals.
        if oldEQ != nil || oldAutoEQ != nil || oldLoudness != nil || oldLoudnessEqualizer != nil
            || oldMasterEQ != nil || oldDeviceEQ != nil || oldLanes != nil {
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
                _ = oldEQ
                _ = oldAutoEQ
                _ = oldLoudness
                _ = oldLoudnessEqualizer
                _ = oldMasterEQ
                _ = oldDeviceEQ
                _ = oldLanes
            }
        }

        _primaryCurrentVolume = _secondaryCurrentVolume
        _secondaryCurrentVolume = 0
        _primaryPreferredStereoLeftChannel = _secondaryPreferredStereoLeftChannel
        _primaryPreferredStereoRightChannel = _secondaryPreferredStereoRightChannel

        // Reassign callback role AFTER all state is swapped.
        // The barrier ensures the HAL I/O thread sees the updated EQ processors,
        // volume, ramp coefficient, and stereo channels BEFORE it sees the new
        // _primaryCallbackID and switches to primary-role behavior.
        OSMemoryBarrier()  // Flush all prior state stores before publishing new role
        _primaryCallbackID = _secondaryCallbackID
        _secondaryCallbackID = 0

        // CrossfadeState reset is handled by the caller (performCrossfadeSwitch calls complete())
    }

    /// Performs a destructive (non-crossfade) device switch with silence padding.
    /// - Parameter sourceAlreadySilent: If true (e.g. source device disconnected), skips the
    ///   pre-switch silence wait and uses a shorter post-switch settle time.
    private func performDestructiveDeviceSwitch(to primaryDeviceUID: String, allDeviceUIDs: [String]? = nil, sourceAlreadySilent: Bool = false) async throws {
        let deviceUIDs = allDeviceUIDs ?? [primaryDeviceUID]

        _forceSilence = true
        OSMemoryBarrier()
        // LIFE-011: Ensure _forceSilence and the gain dip are always cleared, even if the switch
        // throws or the task is cancelled.
        defer { _forceSilence = false; _switchGain = 1.0; OSMemoryBarrier() }
        logger.info("[SWITCH-DESTROY] Enabled _forceSilence=true (sourceAlreadySilent=\(sourceAlreadySilent))")

        if !sourceAlreadySilent {
            // Wait for current audio to drain before tearing down the old device
            try await Task.sleep(for: .milliseconds(100))
        }

        // invalidate() may have run during the drain; a rebuilt tap would leak on a dead controller.
        guard activated, !_invalidating else { throw CancellationError() }
        try performDeviceSwitch(to: deviceUIDs)

        _primaryCurrentVolume = 0
        _switchGain = 0

        // Post-switch settle: shorter when source was already silent (no old audio to drain)
        let settleMs = sourceAlreadySilent ? 80 : 150
        try await Task.sleep(for: .milliseconds(settleMs))

        _forceSilence = false

        for i in 1...10 {
            _switchGain = Float(i) / 10.0
            try await Task.sleep(for: .milliseconds(20))
        }

        logger.info("[SWITCH-DESTROY] Complete")
    }

    private func performDeviceSwitch(to outputUIDs: [String]) throws {
        precondition(!outputUIDs.isEmpty, "Must have at least one output device")
        guard activated, !_invalidating else { throw CancellationError() }

        var newResources = TapResources()

        let (newTapDesc, tapID) = try createProcessTap(preferredDeviceUID: preferredTapSourceDeviceUID)
        newResources.tapDescription = newTapDesc
        // SAFETY: _forceSilence must be true before reaching here (set by performDestructiveDeviceSwitch).
        // The old IO proc keeps running until primaryResources.destroy() below. Nothing the old
        // callback reads (callback ID, lanes, stereo channels) is replaced until the new aggregate
        // has started: a failure above must leave the old, still-primary callback intact, otherwise
        // it would zero its output forever while its stale render timestamp hides it from the
        // health monitor.
        let preferred = preferredStereoChannels(for: outputUIDs.first)

        newResources.tapID = tapID

        // Build multi-device aggregate description using helper
        let (description, plan) = buildAggregateDescription(
            outputUIDs: outputUIDs,
            tapUUID: newTapDesc.uuid,
            name: "BetterTune-\(app.id)"
        )

        var err: OSStatus
        var aggID: AudioObjectID = .unknown
        err = AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggID)
        guard err == noErr else {
            newResources.destroy()
            throw CrossfadeError.aggregateCreationFailed(err)
        }
        newResources.aggregateDeviceID = aggID
        CrashGuard.trackDevice(aggID)

        guard newResources.aggregateDeviceID.waitUntilReady(timeout: 2.0) else {
            newResources.destroy()
            throw CrossfadeError.deviceNotReady
        }

        nextCallbackID += 1
        let switchCallbackID = nextCallbackID

        // BetterTune: lanes for the new aggregate, published together with the callback ID once
        // the aggregate runs. Until then the new callback is not primary and writes silence.
        let switchRate = (try? newResources.aggregateDeviceID.readNominalSampleRate()) ?? 48_000
        let newLanes = plan.isLaneMode
            ? makeLaneSet(subDeviceUIDs: plan.subDeviceUIDs, aggregateID: newResources.aggregateDeviceID, sampleRate: switchRate)
            : nil
        err = AudioDeviceCreateIOProcIDWithBlock(&newResources.deviceProcID, newResources.aggregateDeviceID, nil) { @Sendable [weak self] _, inInputData, _, outOutputData, _ in
            guard let self else {
                // Zero output to prevent garbage audio if controller is deallocated
                let outputs = UnsafeMutableAudioBufferListPointer(outOutputData)
                for buf in outputs {
                    if let data = buf.mData { memset(data, 0, Int(buf.mDataByteSize)) }
                }
                return
            }
            self.processAudioCallback(inInputData, to: outOutputData, callbackID: switchCallbackID)
        }
        guard err == noErr else {
            newResources.destroy()
            throw CrossfadeError.tapCreationFailed(err)
        }

        disableHardwareInputStreams(aggregateID: newResources.aggregateDeviceID, procID: newResources.deviceProcID, isLaneMode: plan.isLaneMode)
        applyIOBufferIfSafe(aggregateID: newResources.aggregateDeviceID, subDeviceUIDs: plan.subDeviceUIDs)

        err = AudioDeviceStart(newResources.aggregateDeviceID, newResources.deviceProcID)
        guard err == noErr else {
            newResources.destroy()
            throw CrossfadeError.tapCreationFailed(err)
        }

        // Publish the new callback, lanes and channels, then destroy the old resources and adopt new.
        // The old callback no longer matches the ID, so it only writes silence from here on.
        let oldLanes = primaryLanes
        _primaryPreferredStereoLeftChannel = preferred.left
        _primaryPreferredStereoRightChannel = preferred.right
        primaryLanes = newLanes
        OSMemoryBarrier()
        _primaryCallbackID = switchCallbackID
        if let oldLanes {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) { _ = oldLanes }
        }
        primaryResources.destroy()
        primaryResources = newResources
        targetDeviceUIDs = outputUIDs
        currentDeviceUIDs = outputUIDs

        if let deviceSampleRate = try? primaryResources.aggregateDeviceID.readNominalSampleRate() {
            rampCoefficient = 1 - exp(-1 / (Float(deviceSampleRate) * 0.030))
            eqProcessor?.updateSampleRate(deviceSampleRate)
            autoEQProcessor?.updateSampleRate(deviceSampleRate)
            loudnessCompensator?.updateSampleRate(deviceSampleRate)
            masterEQProcessor?.updateSampleRate(deviceSampleRate)
            deviceEQProcessor?.updateSampleRate(deviceSampleRate)

            // LoudnessEqualizer is immutable — swap to new instance at new sample rate
            if let oldLE = loudnessEqualizerProcessor {
                let newLE = LoudnessEqualizer(
                    settings: oldLE.currentSettings,
                    sampleRate: Float(deviceSampleRate)
                )
                loudnessEqualizerProcessor = newLE
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) { _ = oldLE }
            }
        }
    }

    private func cleanupPartialActivation() {
        primaryResources.destroy()
    }

    /// Gate multiplier at the first and last frame of a buffer. The render loops interpolate
    /// linearly between them per sample, so the half-cosine fade-in has no per-buffer steps.
    struct OutputGateRamp: Equatable {
        var start: Float
        var end: Float
    }

    /// Advance the output-gate state machine for one buffer and return the multiplier
    /// ramp to apply across this buffer's output. Pure function; no class state. RT-safe:
    /// no allocations, no locks, no Foundation. Two `cos` per buffer (not per sample).
    ///
    /// Phase encoding: 0 armed (muted), 1 ramping (half-cosine fade-in), 2 open.
    /// Transitions: armed→ramping on first non-silent buffer; ramping→open at progress≥1.
    /// open→armed after `silenceHoldSamples` of sustained silence (re-arm next wake).
    @inline(__always)
    nonisolated static func advanceOutputGate(
        phase: inout UInt8,
        progress: inout Float,
        silentSamples: inout Int32,
        maxPeak: Float,
        frameCount: Int,
        rampSamples: Float,
        silenceHoldSamples: Int32
    ) -> OutputGateRamp {
        let isSilent = maxPeak <= outputGateSilenceThreshold
        switch phase {
        case 0:  // armed — wait for non-silent input
            if !isSilent {
                phase = 1
                progress = 0
                silentSamples = 0
            }
            return OutputGateRamp(start: 0, end: 0)
        case 1:  // ramping — half-cosine fade-in
            let startGain = 0.5 * (1 - cos(.pi * progress))
            progress = min(1.0, progress + Float(frameCount) / rampSamples)
            if progress >= 1.0 {
                phase = 2
                silentSamples = 0
                return OutputGateRamp(start: startGain, end: 1.0)
            }
            return OutputGateRamp(start: startGain, end: 0.5 * (1 - cos(.pi * progress)))
        case 2:  // open — passthrough; track sustained silence for re-arm
            if isSilent {
                silentSamples = silentSamples &+ Int32(frameCount)
                if silentSamples >= silenceHoldSamples {
                    phase = 0
                    silentSamples = 0
                }
            } else {
                silentSamples = 0
            }
            return OutputGateRamp(start: 1, end: 1)
        default:
            return OutputGateRamp(start: 1, end: 1)  // defensive; should be unreachable
        }
    }

    @inline(__always)
    nonisolated static func processMappedBuffers(
        inputBuffers: UnsafeMutableAudioBufferListPointer,
        outputBuffers: UnsafeMutableAudioBufferListPointer,
        targetVol: Float,
        crossfadeMultiplier: Float,
        outputGateMultiplier: Float,
        crossfadeMultiplierStart: Float? = nil,
        outputGateMultiplierStart: Float? = nil,
        rampCoefficient: Float,
        preferredStereoLeft: Int,
        preferredStereoRight: Int,
        currentVol: inout Float,
        eqProc: EQProcessor?,
        autoEQProc: AutoEQProcessor?,
        loudnessEqualizerProc: LoudnessEqualizer?,
        loudnessCompensatorProc: LoudnessCompensator?,
        masterEQProc: EQProcessor? = nil,
        deviceEQProc: EQProcessor? = nil,
        stereoScratch: UnsafeMutablePointer<Float>? = nil,
        stereoScratchFrames: Int = 0
    ) {
        let inputBufferCount = inputBuffers.count
        let outputBufferCount = outputBuffers.count

        for outputIndex in 0..<outputBufferCount {
            let outputBuffer = outputBuffers[outputIndex]
            guard let outputData = outputBuffer.mData else { continue }

            let inputIndex: Int
            if inputBufferCount > outputBufferCount {
                inputIndex = inputBufferCount - outputBufferCount + outputIndex
            } else {
                inputIndex = outputIndex
            }

            guard inputIndex < inputBufferCount else {
                memset(outputData, 0, Int(outputBuffer.mDataByteSize))
                continue
            }

            let inputBuffer = inputBuffers[inputIndex]
            guard let inputData = inputBuffer.mData else {
                memset(outputData, 0, Int(outputBuffer.mDataByteSize))
                continue
            }

            let inputSamples = inputData.assumingMemoryBound(to: Float.self)
            let outputSamples = outputData.assumingMemoryBound(to: Float.self)
            let inputChannels = max(1, Int(inputBuffer.mNumberChannels))
            let outputChannels = max(1, Int(outputBuffer.mNumberChannels))
            let inputSampleCount = Int(inputBuffer.mDataByteSize) / MemoryLayout<Float>.size
            let outputSampleCount = Int(outputBuffer.mDataByteSize) / MemoryLayout<Float>.size
            let inputFrameCount = inputSampleCount / inputChannels
            let outputFrameCount = outputSampleCount / outputChannels
            let frameCount = min(inputFrameCount, outputFrameCount)

            guard frameCount > 0 else {
                memset(outputData, 0, Int(outputBuffer.mDataByteSize))
                continue
            }

            // Crossfade and gate multipliers ramp per sample from their value at the start
            // of this buffer to the value at its end (no per-buffer steps).
            let multEnd = crossfadeMultiplier * outputGateMultiplier
            let multStart = (crossfadeMultiplierStart ?? crossfadeMultiplier)
                * (outputGateMultiplierStart ?? outputGateMultiplier)
            let multStep = (multEnd - multStart) / Float(frameCount)

            let safeLeft = min(max(preferredStereoLeft, 0), max(outputChannels - 1, 0))
            let safeRight = min(max(preferredStereoRight, 0), max(outputChannels - 1, 0))

            let eq = eqProc  // Parameter read — each callback passes its own processor
            let eqCanProcessStereoInterleaved = (inputChannels == 2 && outputChannels == 2)
            var dspDone = false

            if inputChannels == outputChannels {
                let sampleCount = frameCount * inputChannels
                for frame in 0..<frameCount {
                    currentVol += (targetVol - currentVol) * rampCoefficient
                    let gain = currentVol * (multStart + multStep * Float(frame))
                    let base = frame * inputChannels
                    for ch in 0..<inputChannels {
                        outputSamples[base + ch] = inputSamples[base + ch] * gain
                    }
                }
                if sampleCount < outputSampleCount {
                    memset(outputSamples.advanced(by: sampleCount), 0, (outputSampleCount - sampleCount) * MemoryLayout<Float>.size)
                }
            } else if inputChannels == 2 && outputChannels > 2, let scratch = stereoScratch, stereoScratchFrames > 0 {
                // Wide device: stage the stereo pair in the scratch block so every stereo
                // processor still runs, then scatter it onto the preferred channels.
                var done = 0
                while done < frameCount {
                    let n = min(stereoScratchFrames, frameCount - done)
                    for i in 0..<n {
                        currentVol += (targetVol - currentVol) * rampCoefficient
                        let gain = currentVol * (multStart + multStep * Float(done + i))
                        scratch[2 * i] = inputSamples[(done + i) * 2] * gain
                        scratch[2 * i + 1] = inputSamples[(done + i) * 2 + 1] * gain
                    }
                    applyStereoDSP(scratch, frameCount: n, eq: eq, masterEQ: masterEQProc, deviceEQ: deviceEQProc,
                                   autoEQ: autoEQProc, loudnessEqualizer: loudnessEqualizerProc, loudnessCompensator: loudnessCompensatorProc)
                    for i in 0..<n {
                        let outBase = (done + i) * outputChannels
                        for ch in 0..<outputChannels { outputSamples[outBase + ch] = 0 }
                        outputSamples[outBase + safeLeft] = scratch[2 * i]
                        outputSamples[outBase + safeRight] = scratch[2 * i + 1]
                    }
                    done += n
                }
                let writtenSamples = frameCount * outputChannels
                if writtenSamples < outputSampleCount {
                    memset(outputSamples.advanced(by: writtenSamples), 0, (outputSampleCount - writtenSamples) * MemoryLayout<Float>.size)
                }
                dspDone = true
            } else if inputChannels == 2 && outputChannels > 2 {
                for frame in 0..<frameCount {
                    currentVol += (targetVol - currentVol) * rampCoefficient
                    let gain = currentVol * (multStart + multStep * Float(frame))
                    let inBase = frame * 2
                    let outBase = frame * outputChannels
                    let left = inputSamples[inBase] * gain
                    let right = inputSamples[inBase + 1] * gain

                    for ch in 0..<outputChannels {
                        outputSamples[outBase + ch] = 0
                    }
                    outputSamples[outBase + safeLeft] = left
                    outputSamples[outBase + safeRight] = right
                }
                let writtenSamples = frameCount * outputChannels
                if writtenSamples < outputSampleCount {
                    memset(outputSamples.advanced(by: writtenSamples), 0, (outputSampleCount - writtenSamples) * MemoryLayout<Float>.size)
                }
            } else if inputChannels == 1 && outputChannels > 1 {
                for frame in 0..<frameCount {
                    currentVol += (targetVol - currentVol) * rampCoefficient
                    let gain = currentVol * (multStart + multStep * Float(frame))
                    let sample = inputSamples[frame] * gain
                    let outBase = frame * outputChannels

                    for ch in 0..<outputChannels {
                        outputSamples[outBase + ch] = 0
                    }
                    outputSamples[outBase + safeLeft] = sample
                    outputSamples[outBase + safeRight] = sample
                }
                let writtenSamples = frameCount * outputChannels
                if writtenSamples < outputSampleCount {
                    memset(outputSamples.advanced(by: writtenSamples), 0, (outputSampleCount - writtenSamples) * MemoryLayout<Float>.size)
                }
            } else if inputChannels >= 2 && outputChannels == 1 {
                // Mono device: fold the pair down instead of dropping the right channel.
                for frame in 0..<frameCount {
                    currentVol += (targetVol - currentVol) * rampCoefficient
                    let gain = currentVol * (multStart + multStep * Float(frame))
                    let inBase = frame * inputChannels
                    outputSamples[frame] = (inputSamples[inBase] + inputSamples[inBase + 1]) * 0.5 * gain
                }
                if frameCount < outputSampleCount {
                    memset(outputSamples.advanced(by: frameCount), 0, (outputSampleCount - frameCount) * MemoryLayout<Float>.size)
                }
            } else {
                for frame in 0..<frameCount {
                    currentVol += (targetVol - currentVol) * rampCoefficient
                    let gain = currentVol * (multStart + multStep * Float(frame))
                    let inBase = frame * inputChannels
                    let outBase = frame * outputChannels
                    let copiedChannels = min(inputChannels, outputChannels)
                    for ch in 0..<copiedChannels {
                        outputSamples[outBase + ch] = inputSamples[inBase + ch] * gain
                    }
                    if copiedChannels < outputChannels {
                        for ch in copiedChannels..<outputChannels {
                            outputSamples[outBase + ch] = 0
                        }
                    }
                }
                let writtenSamples = frameCount * outputChannels
                if writtenSamples < outputSampleCount {
                    memset(outputSamples.advanced(by: writtenSamples), 0, (outputSampleCount - writtenSamples) * MemoryLayout<Float>.size)
                }
            }

            if !dspDone && eqCanProcessStereoInterleaved {
                applyStereoDSP(outputSamples, frameCount: frameCount, eq: eq, masterEQ: masterEQProc, deviceEQ: deviceEQProc,
                               autoEQ: autoEQProc, loudnessEqualizer: loudnessEqualizerProc, loudnessCompensator: loudnessCompensatorProc)
            }

            let writtenSampleCount = frameCount * outputChannels
            SoftLimiter.processBuffer(outputSamples, sampleCount: writtenSampleCount)
        }
    }

    /// The stereo processors of the legacy path, run in place on an interleaved stereo block.
    /// RT-safe: no allocation, locks or logging.
    @inline(__always)
    nonisolated private static func applyStereoDSP(
        _ samples: UnsafeMutablePointer<Float>,
        frameCount: Int,
        eq: EQProcessor?,
        masterEQ: EQProcessor?,
        deviceEQ: EQProcessor?,
        autoEQ: AutoEQProcessor?,
        loudnessEqualizer: LoudnessEqualizer?,
        loudnessCompensator: LoudnessCompensator?
    ) {
        if let eq, eq.isEnabled {
            eq.process(input: samples, output: samples, frameCount: frameCount)
        }
        // BetterTune: system-wide master EQ, then the device's own EQ
        if let masterEQ, masterEQ.isEnabled {
            masterEQ.process(input: samples, output: samples, frameCount: frameCount)
        }
        if let deviceEQ, deviceEQ.isEnabled {
            deviceEQ.process(input: samples, output: samples, frameCount: frameCount)
        }
        // Per-device AutoEQ correction (after per-app EQ)
        if let autoEQ, autoEQ.isEnabled {
            autoEQ.process(input: samples, output: samples, frameCount: frameCount)
        }
        // Loudness Equalization (before loudness compensation)
        if let loudnessEqualizer, loudnessEqualizer.isEnabled {
            loudnessEqualizer.process(input: UnsafePointer(samples), output: samples, frameCount: frameCount, channelCount: 2)
        }
        // Loudness compensation (after all EQ, before limiting)
        if let loudnessCompensator, loudnessCompensator.isEnabled {
            loudnessCompensator.process(input: samples, output: samples, frameCount: frameCount)
        }
    }

    /// BetterTune: renders a lane aggregate. The tap (last input buffer) is ramped and run
    /// through the per-app EQ, master EQ and leveler once into a stereo source block, then
    /// every device lane processes that block into its own output buffer.
    /// RT-safe: no allocation, locks or logging; splits long buffers into `maxFrames` blocks.
    @inline(__always)
    nonisolated static func processLaneBuffers(
        inputBuffers: UnsafeMutableAudioBufferListPointer,
        outputBuffers: UnsafeMutableAudioBufferListPointer,
        lanes: LaneSet,
        targetVol: Float,
        crossfadeMultiplier: Float,
        outputGateMultiplier: Float,
        crossfadeMultiplierStart: Float? = nil,
        outputGateMultiplierStart: Float? = nil,
        rampCoefficient: Float,
        currentVol: inout Float,
        eqProc: EQProcessor?,
        masterEQProc: EQProcessor?,
        loudnessEqualizerProc: LoudnessEqualizer?
    ) {
        for buffer in outputBuffers {
            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
        }

        // The tap is the trailing input buffer; hardware inputs (if any) come first.
        var tapIndex = inputBuffers.count - 1
        while tapIndex >= 0 && inputBuffers[tapIndex].mData == nil { tapIndex -= 1 }
        guard tapIndex >= 0, let tapData = inputBuffers[tapIndex].mData else { return }
        let tapChannels = max(1, Int(inputBuffers[tapIndex].mNumberChannels))
        let tapFrames = Int(inputBuffers[tapIndex].mDataByteSize) / (MemoryLayout<Float>.size * tapChannels)
        let input = tapData.assumingMemoryBound(to: Float.self)
        let source = lanes.source
        let laneCount = lanes.laneCount
        let routes = lanes.routes
        let outputCount = outputBuffers.count

        let multEnd = crossfadeMultiplier * outputGateMultiplier
        let multStart = (crossfadeMultiplierStart ?? crossfadeMultiplier)
            * (outputGateMultiplierStart ?? outputGateMultiplier)
        let multStep = (multEnd - multStart) / Float(max(tapFrames, 1))

        var offset = 0
        while offset < tapFrames {
            let frames = min(lanes.maxFrames, tapFrames - offset)
            let base = offset * tapChannels
            for i in 0..<frames {
                currentVol += (targetVol - currentVol) * rampCoefficient
                let gain = currentVol * (multStart + multStep * Float(offset + i))
                let frame = base + i * tapChannels
                let left = input[frame]
                let right = tapChannels > 1 ? input[frame + 1] : left
                source[2 * i] = left * gain
                source[2 * i + 1] = right * gain
            }

            if let eqProc, eqProc.isEnabled {
                eqProc.process(input: source, output: source, frameCount: frames)
            }
            if let masterEQProc, masterEQProc.isEnabled {
                masterEQProc.process(input: source, output: source, frameCount: frames)
            }
            if let loudnessEqualizerProc, loudnessEqualizerProc.isEnabled {
                loudnessEqualizerProc.process(input: UnsafePointer(source), output: source, frameCount: frames, channelCount: 2)
            }

            for laneIndex in 0..<laneCount {
                let route = routes[laneIndex]
                guard route.bufferIndex < outputCount else { continue }
                let buffer = outputBuffers[route.bufferIndex]
                guard let outData = buffer.mData else { continue }
                let channels = max(1, Int(buffer.mNumberChannels))
                let bufferFrames = Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * channels)
                guard offset + frames <= bufferFrames else { continue }
                lanes.lanes[laneIndex].process(
                    source: source,
                    frameCount: frames,
                    output: outData.assumingMemoryBound(to: Float.self).advanced(by: offset * channels),
                    outputChannels: channels,
                    left: route.leftChannel,
                    right: route.rightChannel
                )
            }
            offset += frames
        }
    }

    // MARK: - RT-Safe Audio Callback (DO NOT MODIFY WITHOUT RT-SAFETY REVIEW)
    // This callback runs on CoreAudio's real-time HAL I/O thread.
    // See .claude/rules/rt-safety.md for constraints.

    /// Unified audio processing callback for both primary and secondary taps.
    /// Role is determined at runtime via callbackID comparison (atomic UInt32 read).
    ///
    /// After crossfade promotion, the promoted IO proc's callbackID is reassigned
    /// to match _primaryCallbackID, so it seamlessly switches to primary-role
    /// state (correct peak level, EQ processors, volume variable, crossfade curve).
    ///
    /// **RT SAFETY CONSTRAINTS — DO NOT:**
    /// - Allocate memory (malloc, Array append, String operations)
    /// - Acquire locks/mutexes
    /// - Use Objective-C messaging
    /// - Call print/logging functions
    /// - Perform file/network I/O
    nonisolated private func processAudioCallback(
        _ inputBufferList: UnsafePointer<AudioBufferList>,
        to outputBufferList: UnsafeMutablePointer<AudioBufferList>,
        callbackID: UInt32
    ) {
        RTFloatEnvironment.ensureFlushToZero()  // the HAL IO thread starts with denormals on
        _lastRenderHostTime = mach_absolute_time()
        _hasRenderedAudio = true

        let isPrimary = (callbackID == _primaryCallbackID)
        let isSecondary = !isPrimary && (callbackID == _secondaryCallbackID)

        let outputBuffers = UnsafeMutableAudioBufferListPointer(outputBufferList)

        // Stale callback from a previous generation (e.g., old promoted tap after
        // a second crossfade reassigned _primaryCallbackID) — zero output safely.
        guard isPrimary || isSecondary else {
            for buf in outputBuffers {
                if let data = buf.mData { memset(data, 0, Int(buf.mDataByteSize)) }
            }
            return
        }

        // SAFETY: Mutable cast required by UnsafeMutableAudioBufferListPointer API,
        // but we only read through this pointer. Input buffer data is owned by CoreAudio
        // and valid for callback duration.
        let inputBuffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputBufferList))

        // Force silence — primary only. During destructive device switch,
        // _forceSilence is set before the old IO proc is torn down.
        if isPrimary && _forceSilence {
            for buf in outputBuffers {
                if let data = buf.mData { memset(data, 0, Int(buf.mDataByteSize)) }
            }
            return
        }

        // Track peak level for VU meter
        var maxPeak: Float = 0.0
        var totalSamplesThisBuffer: Int = 0
        for inputBuffer in inputBuffers {
            guard let inputData = inputBuffer.mData else { continue }
            let inputSamples = inputData.assumingMemoryBound(to: Float.self)
            let channels = max(1, Int(inputBuffer.mNumberChannels))
            let sampleCount = Int(inputBuffer.mDataByteSize) / MemoryLayout<Float>.size
            if totalSamplesThisBuffer == 0 {
                totalSamplesThisBuffer = sampleCount / channels
            }
            // BetterTune: peak over every channel (FineTune scanned channel 0 only, so
            // right-only content showed an empty meter).
            guard sampleCount > 0 else { continue }
            var bufferPeak: Float = 0
            vDSP_maxmgv(inputSamples, 1, &bufferPeak, vDSP_Length(sampleCount))
            if bufferPeak > maxPeak { maxPeak = bufferPeak }
        }
        let rawPeak = min(maxPeak, 1.0)

        if isPrimary {
            _peakLevel = _peakLevel + levelSmoothingFactor * (rawPeak - _peakLevel)
        } else {
            _secondaryPeakLevel = _secondaryPeakLevel + levelSmoothingFactor * (rawPeak - _secondaryPeakLevel)
            // Only the secondary callback advances crossfade progress (single-writer pattern).
            _ = crossfadeState.updateProgress(samples: totalSamplesThisBuffer)
        }

        // Advance the gate before the _isMuted early-return: feeding synthetic silence
        // while muted lets _outputGateSilentSamples accumulate and re-arm the gate after
        // the silence hold, so unmute after a long mute still gets a fade-in.
        // _forceSilence is left to the destructive-switch path, which always pairs with
        // a fresh activate(initial:) and so resets gate state.
        let gateMultiplier: Float
        let gateMultiplierStart: Float
        if isPrimary {
            let gateInputPeak: Float = _isMuted ? 0.0 : rawPeak
            let gateRamp = Self.advanceOutputGate(
                phase: &_outputGateRawPhase,
                progress: &_outputGateProgress,
                silentSamples: &_outputGateSilentSamples,
                maxPeak: gateInputPeak,
                frameCount: totalSamplesThisBuffer,
                rampSamples: _outputGateRampSamples,
                silenceHoldSamples: _outputGateSilenceHoldSamples
            )
            gateMultiplier = gateRamp.end
            gateMultiplierStart = gateRamp.start
        } else {
            // Secondary tap fades in via crossfadeState; skip the gate to avoid double-attenuation.
            gateMultiplier = 1.0
            gateMultiplierStart = 1.0
        }

        let outputGateMultiplier = gateMultiplier * _switchGain
        let outputGateMultiplierStart = gateMultiplierStart * _switchGain

        // BetterTune: mute ramps the gain to zero (FineTune zeroed the buffer instantly, which
        // clicks). Once silent, single-device taps skip processing; lane taps keep feeding
        // their delay lines so stale audio cannot reappear after unmute.
        let muted = _isMuted
        let lanes = isPrimary ? primaryLanes : secondaryLanes
        if muted && lanes == nil {
            let rampedOut = isPrimary ? _primaryCurrentVolume : _secondaryCurrentVolume
            if rampedOut <= 0.00001 {
                for buf in outputBuffers {
                    if let data = buf.mData { memset(data, 0, Int(buf.mDataByteSize)) }
                }
                return
            }
        }

        let targetVol = muted ? 0 : _volume
        var currentVol: Float
        let crossfadeMultiplier: Float
        let crossfadeMultiplierStart: Float
        let rampCoeff: Float
        let stereoLeft: Int
        let stereoRight: Int
        let eqProc: EQProcessor?
        let autoEQProc: AutoEQProcessor?
        let loudnessEqualizerProc: LoudnessEqualizer?
        let loudnessCompensatorProc: LoudnessCompensator?
        let masterEQProc: EQProcessor?
        let deviceEQProc: EQProcessor?

        if isPrimary {
            currentVol = _primaryCurrentVolume
            // Equal-power crossfade: primary uses cosine curve (1→0).
            // CrossfadeState.primaryMultiplier handles all phase logic including the
            // race condition guard (returns 0.0 when progress >= 1.0 in idle phase).
            crossfadeMultiplier = crossfadeState.primaryMultiplier
            crossfadeMultiplierStart = (crossfadeState.phase == .crossfading && _primaryCrossfadeLast >= 0)
                ? _primaryCrossfadeLast : crossfadeMultiplier
            _primaryCrossfadeLast = crossfadeState.phase == .crossfading ? crossfadeMultiplier : -1
            rampCoeff = rampCoefficient
            stereoLeft = _primaryPreferredStereoLeftChannel
            stereoRight = _primaryPreferredStereoRightChannel
            eqProc = eqProcessor
            autoEQProc = autoEQProcessor
            loudnessEqualizerProc = loudnessEqualizerProcessor
            loudnessCompensatorProc = loudnessCompensator
            masterEQProc = masterEQProcessor
            deviceEQProc = deviceEQProcessor
        } else {
            currentVol = _secondaryCurrentVolume
            // Secondary uses sine curve (0→1).
            // .warmingUp → 0.0 (muted), .crossfading → sin(progress*π/2), .idle → 1.0
            crossfadeMultiplier = crossfadeState.secondaryMultiplier
            crossfadeMultiplierStart = (crossfadeState.phase == .crossfading && _secondaryCrossfadeLast >= 0)
                ? _secondaryCrossfadeLast : crossfadeMultiplier
            _secondaryCrossfadeLast = crossfadeState.phase == .crossfading ? crossfadeMultiplier : -1
            rampCoeff = secondaryRampCoefficient
            stereoLeft = _secondaryPreferredStereoLeftChannel
            stereoRight = _secondaryPreferredStereoRightChannel
            eqProc = secondaryEQProcessor
            autoEQProc = secondaryAutoEQProcessor
            loudnessEqualizerProc = secondaryLoudnessEqualizerProcessor
            loudnessCompensatorProc = secondaryLoudnessCompensator
            masterEQProc = secondaryMasterEQProcessor
            deviceEQProc = secondaryDeviceEQProcessor
        }

        if let lanes {
            Self.processLaneBuffers(
                inputBuffers: inputBuffers,
                outputBuffers: outputBuffers,
                lanes: lanes,
                targetVol: targetVol,
                crossfadeMultiplier: crossfadeMultiplier,
                outputGateMultiplier: outputGateMultiplier,
                crossfadeMultiplierStart: crossfadeMultiplierStart,
                outputGateMultiplierStart: outputGateMultiplierStart,
                rampCoefficient: rampCoeff,
                currentVol: &currentVol,
                eqProc: eqProc,
                masterEQProc: masterEQProc,
                loudnessEqualizerProc: loudnessEqualizerProc
            )
            if isPrimary {
                _primaryCurrentVolume = currentVol
            } else {
                _secondaryCurrentVolume = currentVol
            }
            return
        }

        Self.processMappedBuffers(
            inputBuffers: inputBuffers,
            outputBuffers: outputBuffers,
            targetVol: targetVol,
            crossfadeMultiplier: crossfadeMultiplier,
            outputGateMultiplier: outputGateMultiplier,
            crossfadeMultiplierStart: crossfadeMultiplierStart,
            outputGateMultiplierStart: outputGateMultiplierStart,
            rampCoefficient: rampCoeff,
            preferredStereoLeft: stereoLeft,
            preferredStereoRight: stereoRight,
            currentVol: &currentVol,
            eqProc: eqProc,
            autoEQProc: autoEQProc,
            loudnessEqualizerProc: loudnessEqualizerProc,
            loudnessCompensatorProc: loudnessCompensatorProc,
            masterEQProc: masterEQProc,
            deviceEQProc: deviceEQProc,
            stereoScratch: isPrimary ? primaryStereoScratch : secondaryStereoScratch,
            stereoScratchFrames: Self.stereoScratchFrames
        )

        if isPrimary {
            _primaryCurrentVolume = currentVol
        } else {
            _secondaryCurrentVolume = currentVol
        }
    }
}

// FineTune/Audio/Lanes/TestSignalPlayer.swift
// BetterTune: alignment test tones for output groups (DL-6).
//
// The player owns a private, non-stacked aggregate of the group's connected members (no
// tap) and renders the test signal through the same LaneProcessors the real path uses, so
// delay, trim, channel mode, polarity, mute/solo, device EQ and AutoEQ all apply to what
// the user hears while aligning.
import AppKit
import AudioToolbox
import Foundation
import Observation
import os
import Synchronization

// MARK: - Signal definitions

nonisolated enum TestSignalKind: String, CaseIterable, Identifiable, Sendable {
    /// A click on every member at once, twice a second.
    case clickTrain
    /// Twice a second, one click, passed from member to member.
    case alternatingClicks
    /// Mono pink noise on every member. Misalignment makes it hiss (comb filtering).
    case pinkNoise

    var id: String { rawValue }

    func title(_ locale: Locale) -> String {
        switch self {
        case .clickTrain: l10n("Clicks", locale)
        case .alternatingClicks: l10n("Alternating", locale)
        case .pinkNoise: l10n("Pink noise", locale)
        }
    }

    func detail(_ locale: Locale) -> String {
        switch self {
        case .clickTrain: l10n("Clicks on all devices at once. Adjust until they sound like one.", locale)
        case .alternatingClicks: l10n("One click per device, in turn. Listen for gaps and overlaps.", locale)
        case .pinkNoise: l10n("Mono noise on all devices. It hisses when misaligned and focuses to one point when aligned.", locale)
        }
    }

    var symbol: String {
        switch self {
        case .clickTrain: "metronome"
        case .alternatingClicks: "arrow.left.arrow.right"
        case .pinkNoise: "waveform"
        }
    }

    /// Alternating clicks need somebody to alternate with.
    var minimumMembers: Int { self == .alternatingClicks ? 2 : 1 }
}

// MARK: - Pink noise

/// Paul Kellet's refined pink filter over uniform white noise: -3 dB per octave from a few
/// tens of Hz up to near Nyquist. Deterministic for a given seed.
nonisolated struct PinkNoiseSource {
    private var state: UInt64
    private var b0: Float = 0, b1: Float = 0, b2: Float = 0, b3: Float = 0, b4: Float = 0, b5: Float = 0, b6: Float = 0

    init(seed: UInt64 = 0x9E37_79B9_7F4A_7C15) {
        state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
    }

    /// Uniform white noise in [-1, 1).
    private mutating func white() -> Float {
        // xorshift64*
        state ^= state >> 12
        state ^= state << 25
        state ^= state >> 27
        let r = state &* 0x2545_F491_4F6C_DD1D
        let top = UInt32(truncatingIfNeeded: r >> 40)  // 24 bits
        return Float(top) / Float(1 << 23) - 1
    }

    /// Next pink sample, unscaled (RMS about 0.4 for unit-range white input).
    mutating func next() -> Float {
        let w = white()
        b0 = 0.99886 * b0 + w * 0.0555179
        b1 = 0.99332 * b1 + w * 0.0750759
        b2 = 0.96900 * b2 + w * 0.1538520
        b3 = 0.86650 * b3 + w * 0.3104856
        b4 = 0.55000 * b4 + w * 0.5329522
        b5 = -0.7616 * b5 - w * 0.0168980
        let pink = b0 + b1 + b2 + b3 + b4 + b5 + b6 + w * 0.5362
        b6 = w * 0.115926
        return pink
    }

    /// Gain that brings the unscaled output to `targetRMS`, measured on a fresh source.
    static func gain(forRMS targetRMS: Float, seed: UInt64 = 0x9E37_79B9_7F4A_7C15) -> Float {
        var source = PinkNoiseSource(seed: seed)
        for _ in 0..<4096 { _ = source.next() }  // let the filter settle
        let count = 1 << 16
        var sum: Double = 0
        for _ in 0..<count {
            let v = Double(source.next())
            sum += v * v
        }
        let rms = (sum / Double(count)).squareRoot()
        return rms > 0 ? targetRMS / Float(rms) : 1
    }
}

// MARK: - Generator

/// What a lane renderer plays: planar mono blocks, one channel per group member.
nonisolated protocol LaneSignalSource: AnyObject, Sendable {
    /// Writes `frames` frames of every member into `planar` (`memberCount × frames` floats, member-major).
    func render(frames: Int, into planar: UnsafeMutablePointer<Float>)
}

/// Renders the test signals as planar mono blocks, one channel per group member.
///
/// Levels: clicks peak at -18 dBFS, noise runs at -18 dBFS RMS. The whole signal fades in
/// over 10 ms at the start and out over 10 ms after `requestStop()`.
///
/// Threading: `render` runs on the HAL I/O thread only; `requestStop()` may be called from
/// anywhere. `render` does not allocate, lock or log.
nonisolated final class TestSignalGenerator: LaneSignalSource, @unchecked Sendable {
    static let levelDBFS: Float = -18
    static let fadeSeconds: Double = 0.010
    static let clicksPerSecond: Double = 2
    /// First click starts this long after the signal does, clear of the fade-in.
    static let firstClickSeconds: Double = 0.1
    static let clickSeconds: Double = 0.002
    static let clickFrequency: Double = 2000

    static var level: Float { powf(10, levelDBFS / 20) }

    let kind: TestSignalKind
    let memberCount: Int
    let sampleRate: Double
    /// Frames between click starts.
    let periodFrames: Int
    let firstClickFrame: Int
    let clickFrames: Int
    let fadeFrames: Int

    private let click: UnsafeMutablePointer<Float>
    private var noise = PinkNoiseSource()
    private let noiseGain: Float
    private var position: Int64 = 0
    private var fadeProgress: Float = 0
    private let stopRequested = Atomic<Bool>(false)
    private let finished = Atomic<Bool>(false)

    init(kind: TestSignalKind, memberCount: Int, sampleRate: Double) {
        self.kind = kind
        self.memberCount = max(1, memberCount)
        self.sampleRate = sampleRate.isFinite && sampleRate > 0 ? sampleRate : 48_000
        let rate = self.sampleRate
        periodFrames = max(1, Int((rate / Self.clicksPerSecond).rounded()))
        firstClickFrame = Int((rate * Self.firstClickSeconds).rounded())
        clickFrames = max(8, Int((rate * Self.clickSeconds).rounded()))
        fadeFrames = max(1, Int((rate * Self.fadeSeconds).rounded()))

        click = .allocate(capacity: clickFrames)
        var peak: Float = 0
        for n in 0..<clickFrames {
            let phase = Double(n) / Double(clickFrames)
            let window = 0.5 - 0.5 * cos(2 * Double.pi * phase)
            let v = Float(sin(2 * Double.pi * Self.clickFrequency * Double(n) / rate) * window)
            click[n] = v
            peak = max(peak, abs(v))
        }
        let scale = peak > 0 ? Self.level / peak : 0
        for n in 0..<clickFrames { click[n] *= scale }

        noiseGain = PinkNoiseSource.gain(forRMS: Self.level)
        // Settle the filter so the fade-in starts from steady-state noise.
        for _ in 0..<4096 { _ = noise.next() }
    }

    deinit { click.deallocate() }

    /// Asks the signal to fade out. Safe from any thread.
    func requestStop() {
        stopRequested.store(true, ordering: .relaxed)
    }

    /// True once a requested fade-out has reached silence.
    var isFinished: Bool { finished.load(ordering: .relaxed) }

    /// The member that gets click number `index` (`nil` = every member).
    func member(forClick index: Int) -> Int? {
        kind == .alternatingClicks ? index % memberCount : nil
    }

    /// Writes `frames` frames of every member into `planar` (`memberCount × frames` floats,
    /// member-major). The buffer is fully overwritten.
    func render(frames: Int, into planar: UnsafeMutablePointer<Float>) {
        guard frames > 0 else { return }
        planar.update(repeating: 0, count: memberCount * frames)

        let target: Float = stopRequested.load(ordering: .relaxed) ? 0 : 1
        let step = 1 / Float(fadeFrames)
        var progress = fadeProgress
        var pos = position

        for i in 0..<frames {
            if progress < target {
                progress = min(target, progress + step)
            } else if progress > target {
                progress = max(target, progress - step)
            }
            var fade: Float = 1
            if progress < 1 {
                let s = progress <= 0 ? 0 : sinf(progress * .pi / 2)
                fade = s * s
            }

            switch kind {
            case .pinkNoise:
                let v = noise.next() * noiseGain * fade
                if v != 0 {
                    for m in 0..<memberCount { planar[m * frames + i] = v }
                }
            case .clickTrain, .alternatingClicks:
                let rel = pos - Int64(firstClickFrame)
                if rel >= 0 {
                    let index = Int(rel / Int64(periodFrames))
                    let offset = Int(rel - Int64(index) * Int64(periodFrames))
                    if offset < clickFrames {
                        let v = click[offset] * fade
                        if let only = member(forClick: index) {
                            planar[only * frames + i] = v
                        } else {
                            for m in 0..<memberCount { planar[m * frames + i] = v }
                        }
                    }
                }
            }
            pos += 1
        }

        fadeProgress = progress
        position = pos
        if target == 0 && progress <= 0 { finished.store(true, ordering: .relaxed) }
    }
}

// MARK: - Renderer (audio thread)

/// Feeds the generator through the lanes into an aggregate's output buffers.
nonisolated final class TestSignalRenderer: @unchecked Sendable {
    let source: any LaneSignalSource
    var generator: TestSignalGenerator? { source as? TestSignalGenerator }
    let lanes: LaneSet
    private let planar: UnsafeMutablePointer<Float>
    private let stereo: UnsafeMutablePointer<Float>
    private let maxFrames: Int

    convenience init(generator: TestSignalGenerator, lanes: LaneSet) {
        self.init(source: generator, lanes: lanes)
    }

    init(source: any LaneSignalSource, lanes: LaneSet) {
        self.source = source
        self.lanes = lanes
        maxFrames = lanes.maxFrames
        planar = .allocate(capacity: max(1, lanes.laneCount) * lanes.maxFrames)
        planar.initialize(repeating: 0, count: max(1, lanes.laneCount) * lanes.maxFrames)
        stereo = .allocate(capacity: lanes.maxFrames * 2)
        stereo.initialize(repeating: 0, count: lanes.maxFrames * 2)
    }

    deinit {
        planar.deallocate()
        stereo.deallocate()
    }

    /// IO proc body. RT-safe: no allocation, locks or logging.
    func render(into outputList: UnsafeMutablePointer<AudioBufferList>) {
        let buffers = UnsafeMutableAudioBufferListPointer(outputList)
        for buffer in buffers {
            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
        }
        let laneCount = lanes.laneCount
        guard laneCount > 0 else { return }

        // Every lane buffer covers the same IO cycle; size the pass from the first one.
        let first = lanes.routes[0]
        guard first.bufferIndex < buffers.count else { return }
        let firstBuffer = buffers[first.bufferIndex]
        let firstChannels = max(1, Int(firstBuffer.mNumberChannels))
        let total = Int(firstBuffer.mDataByteSize) / (MemoryLayout<Float>.size * firstChannels)

        var offset = 0
        while offset < total {
            let frames = min(maxFrames, total - offset)
            source.render(frames: frames, into: planar)
            for laneIndex in 0..<laneCount {
                let route = lanes.routes[laneIndex]
                guard route.bufferIndex < buffers.count else { continue }
                let buffer = buffers[route.bufferIndex]
                guard let data = buffer.mData else { continue }
                let channels = max(1, Int(buffer.mNumberChannels))
                let bufferFrames = Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * channels)
                guard offset + frames <= bufferFrames else { continue }

                let mono = planar + laneIndex * frames
                for j in 0..<frames {
                    let v = mono[j]
                    stereo[2 * j] = v
                    stereo[2 * j + 1] = v
                }
                lanes.lanes[laneIndex].process(
                    source: stereo,
                    frameCount: frames,
                    output: data.assumingMemoryBound(to: Float.self).advanced(by: offset * channels),
                    outputChannels: channels,
                    left: route.leftChannel,
                    right: route.rightChannel
                )
            }
            offset += frames
        }
    }
}

// MARK: - Bus renderer

/// Renders click train / pink noise into the mix-bus internal source (mono; the bus puts it on
/// every lane, so lane delay, trim, mute and EQ apply). Alternating clicks need one signal per
/// member and keep the aggregate path.
nonisolated final class BusTestSignalRenderer: @unchecked Sendable {
    private let kind: TestSignalKind
    private var generator: TestSignalGenerator?
    private var rate: Double = 0
    private let stopFlag = Atomic<Bool>(false)

    init(kind: TestSignalKind) { self.kind = kind }

    func requestStop() { stopFlag.store(true, ordering: .relaxed) }

    /// Feeder thread.
    func render(mono: UnsafeMutablePointer<Float>, frames: Int, sampleRate: Double) {
        if generator == nil || sampleRate != rate {
            generator = TestSignalGenerator(kind: kind, memberCount: 1, sampleRate: sampleRate)
            rate = sampleRate
        }
        if stopFlag.load(ordering: .relaxed) { generator?.requestStop() }
        generator?.render(frames: frames, into: mono)
    }
}

// MARK: - Player

/// One running test: the aggregate, its IO proc and the renderer it keeps alive.
nonisolated final class TestSignalSession: @unchecked Sendable {
    let renderer: TestSignalRenderer
    var resources: TapResources
    /// Lane device UIDs (aggregates flattened to their sub-devices, streamless devices dropped).
    let deviceUIDs: [String]
    /// The group members the session was started for, before flattening.
    let memberUIDs: [String]
    let startedAt: Date

    init(renderer: TestSignalRenderer, resources: TapResources, deviceUIDs: [String], memberUIDs: [String]) {
        self.renderer = renderer
        self.resources = resources
        self.deviceUIDs = deviceUIDs
        self.memberUIDs = memberUIDs
        startedAt = Date()
    }

    /// Blocking teardown (stops the IO proc first). Run off the main thread.
    func destroy() {
        resources.destroy()
    }
}

/// Plays alignment test tones on a group's members.
///
/// Only one test runs at a time. It stops by itself after 30 s, when the group or one of
/// its devices goes away, and whenever `stop()` is called (popup close, tab or group
/// change). While a test plays on an engaged group the group master is muted so the
/// regular mix does not cover it; the previous mute state is restored afterwards.
@MainActor
@Observable
final class TestSignalPlayer {
    static let shared = TestSignalPlayer()
    static let maxDuration: TimeInterval = 30

    private(set) var activeKind: TestSignalKind?
    private(set) var activeGroupID: UUID?
    private(set) var secondsRemaining = 0
    private(set) var lastError: String?
    /// The language its messages are written in: the Settings window's, set by `start`.
    private var locale = L10n.processLocale

    var isPlaying: Bool { activeKind != nil }

    @ObservationIgnored private let logger = Logger(subsystem: "com.studiobaeks.BetterTune", category: "TestSignalPlayer")
    @ObservationIgnored private weak var engine: AudioEngine?
    @ObservationIgnored private var session: TestSignalSession?
    @ObservationIgnored private var busRenderer: BusTestSignalRenderer?
    @ObservationIgnored private var busStartedAt: Date?
    @ObservationIgnored private var tickTask: Task<Void, Never>?
    @ObservationIgnored private var lastLaneMap: [String: LaneSettings] = [:]
    @ObservationIgnored private var mutedMasterByUs = false
    @ObservationIgnored private var terminationObserver: NSObjectProtocol?

    private init() {}

    // MARK: Start / stop

    /// Starts (or switches to) a test signal on `group`'s connected members.
    func start(_ kind: TestSignalKind, group: OutputGroup, engine: AudioEngine, locale: Locale) {
        self.locale = locale
        tearDown(restoreMaster: false)
        lastError = nil
        self.engine = engine

        let connected = connectedMembers(of: group, engine: engine)
        guard !connected.isEmpty else {
            lastError = l10n("None of this group's devices are connected.", locale)
            restoreMaster()
            return
        }
        guard connected.count >= kind.minimumMembers else {
            lastError = l10n("Alternating clicks need at least two connected devices.", locale)
            restoreMaster()
            return
        }

        // Mix-bus engine: click train and noise play through the group bus itself.
        if engine.isBusMode, kind != .alternatingClicks, engine.isOutputGroupEngaged,
           group.id == engine.activeOutputGroup?.id {
            let renderer = BusTestSignalRenderer(kind: kind)
            if engine.startBusInternal({ mono, frames, rate in
                renderer.render(mono: mono, frames: frames, sampleRate: rate)
            }) {
                busRenderer = renderer
                busStartedAt = Date()
                // A stop scheduled by the previous bus tone's teardown must not kill this one.
                busStopToken += 1
                installTerminationObserver()
                activeKind = kind
                activeGroupID = group.id
                secondsRemaining = Int(Self.maxDuration)
                startTicking(groupID: group.id)
                // A duck left by an aggregate test would silence the bus-fed tone.
                restoreMaster()
                logger.info("Test signal \(kind.rawValue, privacy: .public) on the group bus")
                return
            }
        }

        do {
            let session = try makeSession(kind: kind, group: group, deviceUIDs: connected, engine: engine)
            self.session = session
        } catch {
            logger.error("Test signal failed to start: \(error.localizedDescription, privacy: .public)")
            lastError = error.localizedDescription
            restoreMaster()
            return
        }

        if engine.isOutputGroupEngaged {
            engine.setDuckedForTestTone(true)
            mutedMasterByUs = true
        }
        installTerminationObserver()

        activeKind = kind
        activeGroupID = group.id
        secondsRemaining = Int(Self.maxDuration)
        startTicking(groupID: group.id)
        logger.info("Test signal \(kind.rawValue, privacy: .public) on \(connected.count) device(s)")
    }

    /// Stops the signal (with a 10 ms fade) and restores the group master.
    func stop() {
        tearDown(restoreMaster: true)
    }

    /// Bumped whenever a new bus tone starts, which invalidates stops scheduled by earlier teardowns.
    private var busStopToken = 0

    /// Whether a deferred bus stop may still run: no newer bus tone has started since it was scheduled.
    static func deferredBusStopApplies(scheduled: Int, current: Int, busActive: Bool) -> Bool {
        scheduled == current && !busActive
    }

    private func tearDown(restoreMaster shouldRestore: Bool) {
        tickTask?.cancel()
        tickTask = nil
        activeKind = nil
        activeGroupID = nil
        secondsRemaining = 0
        lastLaneMap = [:]

        if let renderer = busRenderer {
            busRenderer = nil
            busStartedAt = nil
            renderer.requestStop()
            // Let the 10 ms fade-out reach the lanes before the source stops.
            let token = busStopToken
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self, weak engine] in
                MainActor.assumeIsolated {
                    guard let self,
                          Self.deferredBusStopApplies(scheduled: token, current: self.busStopToken,
                                                      busActive: self.busRenderer != nil) else { return }
                    engine?.stopBusInternal()
                }
            }
        }
        if let session {
            self.session = nil
            session.renderer.generator?.requestStop()
            // Let the fade-out play, then tear the aggregate down off the main thread.
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.04) {
                session.destroy()
            }
        }
        if shouldRestore {
            restoreMaster()
            removeTerminationObserver()
        }
    }

    private func restoreMaster() {
        guard mutedMasterByUs else { return }
        mutedMasterByUs = false
        engine?.setDuckedForTestTone(false)
    }

    private func installTerminationObserver() {
        guard terminationObserver == nil else { return }
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        }
    }

    private func removeTerminationObserver() {
        if let terminationObserver { NotificationCenter.default.removeObserver(terminationObserver) }
        terminationObserver = nil
    }

    // MARK: Ticking (settings refresh, countdown, safety stops)

    private func startTicking(groupID: UUID) {
        tickTask?.cancel()
        tickTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, let self else { return }
                self.tick(groupID: groupID)
            }
        }
    }

    private func tick(groupID: UUID) {
        if let startedAt = busStartedAt, let engine {
            let elapsed = Date().timeIntervalSince(startedAt)
            if elapsed >= Self.maxDuration || !engine.isBusMode || !engine.busInternalIsLive {
                stop()
                return
            }
            secondsRemaining = max(0, Int((Self.maxDuration - elapsed).rounded(.up)))
            if !engine.outputGroups.contains(where: { $0.id == groupID }) {
                lastError = l10n("The group was removed.", locale)
                stop()
            }
            return
        }
        guard let session, let engine else { return }
        let elapsed = Date().timeIntervalSince(session.startedAt)
        if elapsed >= Self.maxDuration {
            stop()
            return
        }
        secondsRemaining = max(0, Int((Self.maxDuration - elapsed).rounded(.up)))

        guard let group = engine.outputGroups.first(where: { $0.id == groupID }) else {
            lastError = l10n("The group was removed.", locale)
            stop()
            return
        }
        let connected = connectedMembers(of: group, engine: engine)
        let expected = session.deviceUIDs
        if Self.membershipChanged(connected: connected, sessionMembers: session.memberUIDs) {
            lastError = l10n("A device was connected or disconnected.", locale)
            stop()
            return
        }

        // Follow live edits (delay, trim, channel, polarity, mute, solo, EQ).
        let map = engine.laneSettingsMap(for: -1, deviceUIDs: expected, group: group)
        guard map != lastLaneMap else { return }
        lastLaneMap = map
        session.renderer.lanes.apply { map[$0] ?? .neutral }
    }

    // MARK: Aggregate

    /// Whether the group's connected members differ from those the session started with.
    /// Compared as members, not lane UIDs: an aggregate member is flattened into sub-devices.
    nonisolated static func membershipChanged(connected: [String], sessionMembers: [String]) -> Bool {
        Set(connected) != Set(sessionMembers)
    }

    /// Connected members, clock device first, then group order.
    private func connectedMembers(of group: OutputGroup, engine: AudioEngine) -> [String] {
        let connected = group.memberUIDs.filter { uid in
            guard let device = engine.deviceMonitor.device(for: uid) else { return false }
            return device.id.isDeviceAlive()
        }
        guard let clock = engine.resolvedClockUID(for: group), connected.contains(clock) else { return connected }
        return [clock] + connected.filter { $0 != clock }
    }

    private func makeSession(kind: TestSignalKind, group: OutputGroup, deviceUIDs requested: [String], engine: AudioEngine) throws -> TestSignalSession {
        let (session, map) = try Self.buildSession(
            requested: requested,
            deviceID: { uid in
                if let id = engine.deviceMonitor.device(for: uid)?.id { return id }
                return Self.hardwareDeviceID(forUID: uid)
            },
            makeSource: { count, rate in TestSignalGenerator(kind: kind, memberCount: count, sampleRate: rate) },
            laneSettings: { uids in engine.laneSettingsMap(for: -1, deviceUIDs: uids, group: group) },
            logger: logger,
            locale: locale
        )
        lastLaneMap = map
        return session
    }

    nonisolated static func hardwareDeviceID(forUID uid: String) -> AudioDeviceID? {
        guard let all = try? AudioObjectID.readDeviceList() else { return nil }
        return all.first { (try? $0.readDeviceUID()) == uid }
    }

    /// Builds the private, non-stacked aggregate of `requested` and starts an IO proc that plays
    /// `makeSource` through the lanes. Blocks while the aggregate becomes ready (up to 2 s).
    nonisolated static func buildSession(
        requested: [String],
        deviceID: (String) -> AudioDeviceID?,
        makeSource: (_ memberCount: Int, _ sampleRate: Double) -> any LaneSignalSource,
        laneSettings: (_ laneUIDs: [String]) -> [String: LaneSettings],
        logger: Logger,
        locale: Locale = L10n.popup
    ) throws -> (TestSignalSession, [String: LaneSettings]) {

        // Same flattening rules as the live path (user aggregates can't be nested).
        let plan = ProcessTapController.planAggregate(
            outputUIDs: requested,
            expand: { deviceID($0)?.aggregateSubDeviceUIDs() },
            outputStreamCount: { deviceID($0)?.streamCount(scope: kAudioObjectPropertyScopeOutput) ?? 0 }
        )
        let uids = plan.subDeviceUIDs
        guard let clockID = deviceID(plan.clockDeviceUID) else {
            throw TestSignalError.message(l10n("The clock device is unavailable.", locale))
        }

        // Drift-correct only members that do not share the clock's hardware domain.
        let clockDomain: UInt32 = (try? clockID.read(kAudioDevicePropertyClockDomain, defaultValue: UInt32(0))) ?? 0
        var subDevices: [[String: Any]] = []
        for (index, uid) in uids.enumerated() {
            let domain: UInt32 = deviceID(uid).flatMap { try? $0.read(kAudioDevicePropertyClockDomain, defaultValue: UInt32(0)) } ?? 0
            let sharesClock = index == 0 || (clockDomain != 0 && clockDomain == domain)
            var entry: [String: Any] = [
                kAudioSubDeviceUIDKey: uid,
                kAudioSubDeviceDriftCompensationKey: !sharesClock
            ]
            if !sharesClock {
                entry[kAudioSubDeviceDriftCompensationQualityKey] = kAudioAggregateDriftCompensationMaxQuality
            }
            subDevices.append(entry)
        }

        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "BetterTune-test-\(UUID().uuidString.prefix(8))",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: plan.clockDeviceUID,
            kAudioAggregateDeviceClockDeviceKey: plan.clockDeviceUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceSubDeviceListKey: subDevices
        ]

        var resources = TapResources()
        var aggID: AudioObjectID = .unknown
        let createErr = AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggID)
        guard createErr == noErr else {
            throw TestSignalError.message(l10n("Could not create the test device (error \(createErr)).", locale))
        }
        resources.aggregateDeviceID = aggID
        CrashGuard.trackDevice(aggID)

        do {
            guard aggID.waitUntilReady(timeout: 2.0) else {
                throw TestSignalError.message(l10n("The test device did not become ready.", locale))
            }

            let sampleRate = (try? aggID.readNominalSampleRate()) ?? (try? clockID.readNominalSampleRate()) ?? 48_000
            let layout = LaneLayout.make(
                deviceUIDs: uids,
                streamChannelCounts: { deviceID($0)?.outputStreamChannelCounts() ?? [] },
                preferredStereo: { deviceID($0)?.preferredStereoChannelIndices() ?? (0, 1) }
            )
            guard !layout.lanes.isEmpty else {
                throw TestSignalError.message(l10n("The group's devices have no stereo outputs.", locale))
            }
            if !layout.matches(bufferChannelCounts: aggID.outputStreamChannelCounts()) {
                logger.warning("Test lane layout does not match the aggregate's streams; some devices may stay silent")
            }

            let map = laneSettings(layout.lanes.map(\.deviceUID))
            let frameSize = aggID.readBufferFrameSize()
            let maxFrames = min(16_384, max(4_096, Int(frameSize) * 2))
            let lanes = LaneSet(layout: layout, sampleRate: sampleRate, settings: { map[$0] ?? .neutral }, maxFrames: maxFrames)
            let renderer = TestSignalRenderer(source: makeSource(layout.lanes.count, sampleRate), lanes: lanes)

            // NULL dispatch queue: the HAL calls the block on its own real-time thread.
            let ioErr = AudioDeviceCreateIOProcIDWithBlock(&resources.deviceProcID, aggID, nil) { @Sendable _, _, _, outOutputData, _ in
                renderer.render(into: outOutputData)
            }
            guard ioErr == noErr else {
                throw TestSignalError.message(l10n("Could not create the test IO proc (error \(ioErr)).", locale))
            }
            disableAllInputStreams(aggregateID: aggID, procID: resources.deviceProcID, logger: logger)

            let startErr = AudioDeviceStart(aggID, resources.deviceProcID)
            guard startErr == noErr else {
                throw TestSignalError.message(l10n("Could not start the test device (error \(startErr)).", locale))
            }
            return (TestSignalSession(renderer: renderer, resources: resources, deviceUIDs: layout.lanes.map(\.deviceUID), memberUIDs: requested), map)
        } catch {
            resources.destroy()
            throw error
        }
    }

    /// The test reads no input. Marking the aggregate's hardware input streams unused keeps an
    /// audio interface's inputs powered down (and the microphone prompt away).
    nonisolated private static func disableAllInputStreams(aggregateID: AudioObjectID, procID: AudioDeviceIOProcID?, logger: Logger) {
        guard let procID else { return }
        let inputCount = aggregateID.streamCount(scope: kAudioObjectPropertyScopeInput)
        guard inputCount > 0 else { return }

        // AudioHardwareIOProcStreamUsage: { void* mIOProc; UInt32 mNumberStreams; UInt32 mStreamIsOn[]; }
        let headerSize = MemoryLayout<UnsafeMutableRawPointer>.size + MemoryLayout<UInt32>.size
        let totalSize = headerSize + inputCount * MemoryLayout<UInt32>.size
        let raw = UnsafeMutableRawPointer.allocate(byteCount: totalSize, alignment: MemoryLayout<UnsafeMutableRawPointer>.alignment)
        defer { raw.deallocate() }
        raw.initializeMemory(as: UInt8.self, repeating: 0, count: totalSize)
        raw.storeBytes(of: unsafeBitCast(procID, to: UnsafeMutableRawPointer.self), as: UnsafeMutableRawPointer.self)
        raw.storeBytes(of: UInt32(inputCount), toByteOffset: MemoryLayout<UnsafeMutableRawPointer>.size, as: UInt32.self)

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyIOProcStreamUsage,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        let err = AudioObjectSetPropertyData(aggregateID, &address, 0, nil, UInt32(totalSize), raw)
        if err != noErr {
            logger.warning("Could not disable test input streams (\(err))")
        }
    }
}

nonisolated enum TestSignalError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self {
        case .message(let text): text
        }
    }
}

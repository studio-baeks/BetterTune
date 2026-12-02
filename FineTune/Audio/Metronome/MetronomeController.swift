// FineTune/Audio/Metronome/MetronomeController.swift
// BetterTune: main-actor facade for the metronome (UI, shortcuts and URLs talk to this).
import Foundation
import Observation
import Synchronization

@MainActor
protocol MetronomeProviding: AnyObject {
    var metronome: MetronomeController { get }
}

/// The mix-bus engine's way to play the metronome: through the system bus, so groups, lane
/// delays and mutes apply (design 12 S8).
@MainActor
protocol BusMetronomeOutput: AnyObject {
    /// Feeds `render` into the system bus. False when no live bus can carry it.
    func startBusInternal(_ render: @escaping BusInternalFeeder.Render) -> Bool
    func stopBusInternal()
    /// The bus is still carrying the sound that was started.
    var busInternalIsLive: Bool { get }
}

/// The legacy engine's way to play the metronome on every member of the engaged output group
/// (it has no bus to feed).
@MainActor
protocol GroupMetronomeOutput: AnyObject {
    /// An engaged multi-device group takes the metronome (legacy engine only).
    var groupInternalWanted: Bool { get }
    /// Starts `render` on the group. False when nothing can carry it; `onFailure` runs when the
    /// group's aggregate cannot be built after this returned true.
    func startGroupInternal(_ render: @escaping BusInternalFeeder.Render, onFailure: @escaping @MainActor () -> Void) -> Bool
    func stopGroupInternal()
    /// The running group stream still plays on the group's current members.
    var groupInternalIsLive: Bool { get }
}

@Observable
@MainActor
final class MetronomeController {
    private(set) var isRunning = false
    /// Beat index (0-based) of the most recent beat while running, nil when stopped.
    private(set) var currentBeat: Int?
    /// Increments on every beat so a repeated beat 0 (1-beat bars) still triggers the indicator.
    private(set) var beatPulse = 0

    var settings: MetronomeSettings {
        didSet {
            guard settings != oldValue else { return }
            settingsManager.metronomeSettings = settings
            renderState.apply(settings)
            if settings.outputDeviceUID != oldValue.outputDeviceUID, isRunning { restart() }
        }
    }

    @ObservationIgnored private let settingsManager: SettingsManager
    /// Created on first start so tests and idle sessions never touch audio.
    @ObservationIgnored private var engine: MetronomeEngine?
    @ObservationIgnored private var pollTimer: Timer?
    @ObservationIgnored private var lastSerial = 0
    @ObservationIgnored private let renderState = MetronomeRenderState()
    @ObservationIgnored private lazy var busRenderer = MetronomeBusRenderer(state: renderState)
    @ObservationIgnored private var playsOnBus = false
    @ObservationIgnored private var playsOnGroup = false
    /// The group stream failed to start; the metronome stays on its own engine until the route changes.
    @ObservationIgnored private var groupFailed = false
    /// Set by the legacy engine: the metronome plays on the engaged group's members.
    @ObservationIgnored weak var groupOutput: (any GroupMetronomeOutput)?
    /// Set while the mix-bus engine runs: the metronome plays through the system bus.
    @ObservationIgnored weak var busOutput: (any BusMetronomeOutput)?

    init(settingsManager: SettingsManager) {
        self.settingsManager = settingsManager
        self.settings = settingsManager.metronomeSettings
    }

    // MARK: Transport

    func start() {
        guard !isRunning else { return }
        guard startOutput() else { return }
        isRunning = true
        lastSerial = 0
        beginPolling()
    }

    func stop() {
        guard isRunning else { return }
        endPolling()
        stopOutput()
        isRunning = false
        currentBeat = nil
    }

    func toggle() { isRunning ? stop() : start() }

    func setRunning(_ on: Bool) { on ? start() : stop() }

    private func restart() {
        guard startOutput() else {
            endPolling(); isRunning = false; currentBeat = nil
            return
        }
        lastSerial = 0
    }

    /// Bus first (default output, bus live), else the metronome's own AVAudioEngine (a specific
    /// device, legacy mode, or no live bus).
    private func startOutput() -> Bool {
        stopOutput()
        if settings.outputDeviceUID == nil, let busOutput {
            renderState.apply(settings)
            let renderer = busRenderer
            renderer.reset()
            if busOutput.startBusInternal({ mono, frames, rate in
                renderer.render(mono: mono, frames: frames, sampleRate: rate)
            }) {
                playsOnBus = true
                return true
            }
        }
        if settings.outputDeviceUID == nil, !groupFailed, let groupOutput, groupOutput.groupInternalWanted {
            renderState.apply(settings)
            let renderer = busRenderer
            renderer.reset()
            if groupOutput.startGroupInternal({ mono, frames, rate in
                renderer.render(mono: mono, frames: frames, sampleRate: rate)
            }, onFailure: { [weak self] in self?.groupStartFailed() }) {
                playsOnGroup = true
                return true
            }
        }
        let engine = self.engine ?? makeEngine()
        self.engine = engine
        return engine.start(deviceUID: settings.outputDeviceUID, settings: settings)
    }

    private func stopOutput() {
        if playsOnBus { busOutput?.stopBusInternal(); playsOnBus = false }
        if playsOnGroup { groupOutput?.stopGroupInternal(); playsOnGroup = false }
        engine?.stop()
    }

    /// The bus engine appeared, went away, or its system bus changed: re-pick the output.
    func busRouteChanged() {
        // A metronome pinned to a device never touched the bus: nothing to re-pick.
        guard isRunning, settings.outputDeviceUID == nil else { return }
        if playsOnBus, busOutput?.busInternalIsLive == true { return }
        restart()
    }

    /// The engaged group (legacy engine) or its members changed: follow it.
    func groupRouteChanged() {
        guard isRunning, settings.outputDeviceUID == nil, !playsOnBus else { return }
        let wants = groupOutput?.groupInternalWanted == true
        if !wants { groupFailed = false }
        if wants == playsOnGroup {
            if playsOnGroup, groupOutput?.groupInternalIsLive != true { restart() }
            return
        }
        if wants && groupFailed { return }
        restart()
    }

    private func groupStartFailed() {
        guard playsOnGroup else { return }
        groupFailed = true
        if isRunning { restart() }
    }

    private func makeEngine() -> MetronomeEngine {
        let engine = MetronomeEngine(state: renderState)
        engine.onConfigurationChange = { [weak self] in
            guard let self, self.isRunning else { return }
            self.restart()
        }
        return engine
    }

    // MARK: Tempo

    func setBPM(_ bpm: Int) { settings.bpm = MetronomeSettings.clampBPM(bpm) }

    func adjustBPM(by delta: Int) { setBPM(settings.bpm + delta) }

    // MARK: URL

    func apply(_ command: MetronomeURLCommand) {
        if let bpm = command.bpm { setBPM(bpm) }
        switch command.power {
        case .on: start()
        case .off: stop()
        case .toggle: toggle()
        case nil: break
        }
    }

    // MARK: Beat publishing

    /// The render thread only bumps an atomic counter; this publishes to observers when a beat
    /// has passed, so the UI updates at beat rate, not buffer rate.
    private func beginPolling() {
        endPolling()
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollBeat() }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func endPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func pollBeat() {
        let state = renderState
        let serial = state.beatSerial.load(ordering: .acquiring)
        guard serial != lastSerial else { return }
        lastSerial = serial
        currentBeat = state.lastBeat.load(ordering: .relaxed)
        beatPulse &+= 1
    }
}

// FineTune/Audio/Metronome/MetronomeController.swift
// BetterTune: main-actor facade for the metronome (UI, shortcuts and URLs talk to this).
import Foundation
import Observation
import Synchronization

@MainActor
protocol MetronomeProviding: AnyObject {
    var metronome: MetronomeController { get }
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
            engine?.state.apply(settings)
            if settings.outputDeviceUID != oldValue.outputDeviceUID, isRunning { restart() }
        }
    }

    @ObservationIgnored private let settingsManager: SettingsManager
    /// Created on first start so tests and idle sessions never touch audio.
    @ObservationIgnored private var engine: MetronomeEngine?
    @ObservationIgnored private var pollTimer: Timer?
    @ObservationIgnored private var lastSerial = 0
    @ObservationIgnored private var tapTempo = TapTempo()

    init(settingsManager: SettingsManager) {
        self.settingsManager = settingsManager
        self.settings = settingsManager.metronomeSettings
    }

    // MARK: Transport

    func start() {
        guard !isRunning else { return }
        let engine = self.engine ?? makeEngine()
        self.engine = engine
        guard engine.start(deviceUID: settings.outputDeviceUID, settings: settings) else { return }
        isRunning = true
        lastSerial = 0
        beginPolling()
    }

    func stop() {
        guard isRunning else { return }
        endPolling()
        engine?.stop()
        isRunning = false
        currentBeat = nil
    }

    func toggle() { isRunning ? stop() : start() }

    func setRunning(_ on: Bool) { on ? start() : stop() }

    private func restart() {
        engine?.stop()
        guard let engine, engine.start(deviceUID: settings.outputDeviceUID, settings: settings) else {
            endPolling(); isRunning = false; currentBeat = nil
            return
        }
        lastSerial = 0
    }

    private func makeEngine() -> MetronomeEngine {
        let engine = MetronomeEngine()
        engine.onConfigurationChange = { [weak self] in
            guard let self, self.isRunning else { return }
            self.restart()
        }
        return engine
    }

    // MARK: Tempo

    func setBPM(_ bpm: Int) { settings.bpm = MetronomeSettings.clampBPM(bpm) }

    func adjustBPM(by delta: Int) { setBPM(settings.bpm + delta) }

    /// Registers a tap; sets the BPM once two taps are in.
    func tap(at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if let bpm = tapTempo.tap(at: time) { setBPM(bpm) }
    }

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
        guard let state = engine?.state else { return }
        let serial = state.beatSerial.load(ordering: .acquiring)
        guard serial != lastSerial else { return }
        lastSerial = serial
        currentBeat = state.lastBeat.load(ordering: .relaxed)
        beatPulse &+= 1
    }
}

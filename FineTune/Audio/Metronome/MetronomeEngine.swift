// FineTune/Audio/Metronome/MetronomeEngine.swift
// BetterTune: AVAudioEngine metronome. Clicks are synthesized sample-accurately inside the render
// block (no timers, no allocation, no locks, no logging). Parameters cross over via atomics.
import AVFoundation
import AudioToolbox
import Synchronization
import os

/// State shared between the main actor (writes parameters, reads the beat) and the render thread.
nonisolated final class MetronomeRenderState: @unchecked Sendable {
    // Parameters (written on main, read on the render thread).
    let bpm = Atomic<Int>(100)
    let beatsPerBar = Atomic<Int>(4)
    let subdivision = Atomic<Int>(1)
    let accent = Atomic<Bool>(true)
    let sound = Atomic<Int>(0)
    let volumeMilli = Atomic<Int>(700)
    // Published beat info (written on the render thread, polled on main).
    let beatSerial = Atomic<Int>(0)
    let lastBeat = Atomic<Int>(0)

    // Render-thread-only state.
    private var scheduler = MetronomeScheduler(sampleRate: 48_000)
    private var voice = MetronomeVoice(sampleRate: 48_000)

    /// Call while the engine is stopped.
    func prepare(sampleRate: Double) {
        scheduler = MetronomeScheduler(sampleRate: sampleRate)
        voice = MetronomeVoice(sampleRate: sampleRate)
        beatSerial.store(0, ordering: .relaxed)
        lastBeat.store(0, ordering: .relaxed)
    }

    func apply(_ s: MetronomeSettings) {
        bpm.store(s.bpm, ordering: .relaxed)
        beatsPerBar.store(s.beatsPerBar, ordering: .relaxed)
        subdivision.store(s.subdivision.ticksPerBeat, ordering: .relaxed)
        accent.store(s.accentEnabled, ordering: .relaxed)
        sound.store(s.sound.rawValue, ordering: .relaxed)
        volumeMilli.store(Int((s.volume * 1000).rounded()), ordering: .relaxed)
    }

    func render(frames: Int, list: UnsafeMutablePointer<AudioBufferList>) {
        let buffers = UnsafeMutableAudioBufferListPointer(list)
        guard let first = buffers.first, let base = first.mData?.assumingMemoryBound(to: Float.self) else { return }
        renderMono(frames: frames, into: base)

        // Same signal on every other channel.
        for i in 1..<max(buffers.count, 1) where i < buffers.count {
            if let dst = buffers[i].mData { memcpy(dst, base, frames * MemoryLayout<Float>.size) }
        }
    }

    /// Renders `frames` mono frames (the mix-bus internal source feeds this).
    func renderMono(frames: Int, into base: UnsafeMutablePointer<Float>) {
        let params = MetronomeParams(
            bpm: bpm.load(ordering: .relaxed),
            beatsPerBar: beatsPerBar.load(ordering: .relaxed),
            subdivision: subdivision.load(ordering: .relaxed),
            accent: accent.load(ordering: .relaxed))
        let kind = MetronomeSound(rawValue: sound.load(ordering: .relaxed)) ?? .click
        let v = Float(volumeMilli.load(ordering: .relaxed)) / 1000
        let level = v * v * 0.9

        var sched = scheduler
        var voice = self.voice
        var cursor = 0
        func fill(upTo end: Int) {
            while cursor < end {
                base[cursor] = voice.isSounding ? voice.next() * level : 0
                cursor += 1
            }
        }
        sched.process(frames: frames, params: params) { offset, tick in
            fill(upTo: min(offset, frames))
            voice.trigger(tick, sound: kind)
            if tick.sub == 0 {
                lastBeat.store(tick.beat, ordering: .relaxed)
                beatSerial.wrappingAdd(1, ordering: .releasing)
            }
        }
        fill(upTo: frames)
        scheduler = sched
        self.voice = voice
    }
}

@MainActor
final class MetronomeEngine {
    let state: MetronomeRenderState
    var onConfigurationChange: (() -> Void)?

    private var engine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private var configObserver: NSObjectProtocol?
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "BetterTune", category: "Metronome")

    init(state: MetronomeRenderState = MetronomeRenderState()) { self.state = state }

    var isRunning: Bool { engine != nil }

    /// Starts the engine. `deviceUID == nil` (or an unavailable device) plays on the system output.
    @discardableResult
    func start(deviceUID: String?, settings: MetronomeSettings) -> Bool {
        stop()
        let engine = AVAudioEngine()
        if let deviceUID, let id = Self.deviceID(forUID: deviceUID) {
            do { try engine.outputNode.auAudioUnit.setDeviceID(id) } catch {
                logger.warning("Metronome output device unavailable, using system output")
            }
        }
        let rate = engine.outputNode.outputFormat(forBus: 0).sampleRate
        let sampleRate = rate > 0 ? rate : 48_000
        state.prepare(sampleRate: sampleRate)
        state.apply(settings)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) else { return false }
        let node = Self.makeSourceNode(state: state, format: format)
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        do { try engine.start() } catch {
            logger.error("Metronome engine failed to start: \(error.localizedDescription)")
            return false
        }
        self.engine = engine
        sourceNode = node
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.onConfigurationChange?() }
        }
        return true
    }

    func stop() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        engine?.stop()
        if let node = sourceNode { engine?.detach(node) }
        sourceNode = nil
        engine = nil
    }

    /// Built outside the main actor so the render closure carries no actor isolation.
    private nonisolated static func makeSourceNode(state: MetronomeRenderState, format: AVAudioFormat) -> AVAudioSourceNode {
        AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList in
            state.render(frames: Int(frameCount), list: audioBufferList)
            return noErr
        }
    }

    /// CoreAudio device ID for a device UID, nil if it is not connected.
    nonisolated static func deviceID(forUID uid: String) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var cfUID = uid as CFString
        let status = withUnsafeMutablePointer(to: &cfUID) { qualifier in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &address,
                UInt32(MemoryLayout<CFString>.size), qualifier, &size, &deviceID)
        }
        return status == noErr && deviceID != kAudioObjectUnknown ? deviceID : nil
    }
}

/// Renders the metronome into the mix-bus internal source. Feeder thread only after `start`.
nonisolated final class MetronomeBusRenderer: @unchecked Sendable {
    let state: MetronomeRenderState
    private var preparedRate: Double = 0

    init(state: MetronomeRenderState) { self.state = state }

    /// Makes the next render start the metronome from scratch (beat 0, immediate click), like
    /// the AVAudioEngine path does on every start. Call while the feeder is stopped.
    func reset() { preparedRate = 0 }

    func render(mono: UnsafeMutablePointer<Float>, frames: Int, sampleRate: Double) {
        if sampleRate != preparedRate {
            state.prepare(sampleRate: sampleRate)
            preparedRate = sampleRate
        }
        state.renderMono(frames: frames, into: mono)
    }
}

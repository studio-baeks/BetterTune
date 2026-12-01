// FineTune/Audio/HAL/BusHALEvents.swift
// BetterTune: HAL listeners that tell the bus controller about device changes (design 8).
import AudioToolbox
import Foundation
import os

/// What the bus controller needs to know from Core Audio.
nonisolated enum HALEvent: Equatable, Sendable {
    /// Output devices that disappeared from the device list.
    case devicesLost(Set<String>)
    /// Devices that appeared.
    case devicesFound(Set<String>)
    /// A device's nominal sample rate changed (any transport, wired USB included).
    case sampleRateChanged(String)
    /// The default output device changed (nil: there is none).
    case defaultOutputChanged(String?)
}

/// Registers HAL listeners (device list, default output, nominal rate of every device) through
/// the `AudioHAL` seam and turns them into `HALEvent`s on the main actor.
///
/// Listener blocks run on `queue`; the event source keeps its small state under a lock and
/// forwards events through `hop` (production: `DispatchQueue.main`; tests: inline, with a
/// `SimulatedHAL` that fires listeners synchronously). Never creates or changes any HAL object.
nonisolated final class BusHALEventSource: @unchecked Sendable {
    typealias MainHop = @Sendable (@escaping @MainActor @Sendable () -> Void) -> Void

    static let dispatchToMain: MainHop = { work in
        DispatchQueue.main.async { MainActor.assumeIsolated { work() } }
    }
    static let inline: MainHop = { work in MainActor.assumeIsolated { work() } }

    private struct State {
        var known: [String: AudioObjectID] = [:]
        var rateTokens: [String: HALListenerToken] = [:]
        var systemTokens: [HALListenerToken] = []
        var lastDefault: String?
        var onEvent: (@MainActor @Sendable (HALEvent) -> Void)?
        var running = false
    }

    private let hal: any AudioHAL
    private let queue: DispatchQueue
    private let hop: MainHop
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(hal: any AudioHAL, queue: DispatchQueue = DispatchQueue(label: "bus-hal-events", qos: .utility),
         hop: @escaping MainHop = BusHALEventSource.dispatchToMain) {
        self.hal = hal
        self.queue = queue
        self.hop = hop
    }

    deinit { stop() }

    var isRunning: Bool { state.withLock { $0.running } }

    /// Takes the current device list as the baseline and starts listening. The baseline reads
    /// are a handful of property reads; call from any thread.
    func start(onEvent: @escaping @MainActor @Sendable (HALEvent) -> Void) {
        let already = state.withLock { s -> Bool in
            if s.running { return true }
            s.running = true
            s.onEvent = onEvent
            return false
        }
        guard !already else { return }
        let current = currentDevices()
        let defaultUID = currentDefaultUID()
        state.withLock { s in
            s.known = current
            s.lastDefault = defaultUID
        }
        for (uid, id) in current { addRateListener(uid: uid, id: id) }
        addSystemListener(kAudioHardwarePropertyDevices) { [weak self] in self?.devicesChanged() }
        addSystemListener(kAudioHardwarePropertyDefaultOutputDevice) { [weak self] in self?.defaultChanged() }
    }

    func stop() {
        let (tokens, onEvent): ([HALListenerToken], Bool) = state.withLock { s in
            guard s.running else { return ([], false) }
            s.running = false
            s.onEvent = nil
            let all = s.systemTokens + Array(s.rateTokens.values)
            s.systemTokens = []
            s.rateTokens = [:]
            s.known = [:]
            return (all, true)
        }
        guard onEvent else { return }
        for token in tokens { try? hal.removePropertyListener(token) }
    }

    // MARK: Listeners

    private func addSystemListener(_ selector: AudioObjectPropertySelector, _ body: @escaping @Sendable () -> Void) {
        let address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        if let token = try? hal.addPropertyListener(object: .system, address: address, queue: queue, handler: { _, _ in body() }) {
            state.withLock { $0.systemTokens.append(token) }
        }
    }

    private func addRateListener(uid: String, id: AudioObjectID) {
        let address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let handler: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.emit(.sampleRateChanged(uid)) }
        if let token = try? hal.addPropertyListener(object: id, address: address, queue: queue, handler: handler) {
            state.withLock { $0.rateTokens[uid] = token }
        }
    }

    // MARK: Handlers

    private func devicesChanged() {
        let current = currentDevices()
        let (lost, found, oldTokens): (Set<String>, [String: AudioObjectID], [HALListenerToken]) = state.withLock { s in
            guard s.running else { return ([], [:], []) }
            // A uid that came back with another object id between two notifications was lost
            // and found again: its rate listener is bound to the dead object.
            let reenumerated = Set(current.filter { s.known[$0.key] != nil && s.known[$0.key] != $0.value }.keys)
            let lost = Set(s.known.keys).subtracting(current.keys).union(reenumerated)
            let found = current.filter { s.known[$0.key] == nil || reenumerated.contains($0.key) }
            let tokens = lost.compactMap { s.rateTokens.removeValue(forKey: $0) }
            s.known = current
            return (lost, found, tokens)
        }
        for token in oldTokens { try? hal.removePropertyListener(token) }
        for (uid, id) in found { addRateListener(uid: uid, id: id) }
        if !lost.isEmpty { emit(.devicesLost(lost)) }
        if !found.isEmpty { emit(.devicesFound(Set(found.keys))) }
    }

    private func defaultChanged() {
        let uid = currentDefaultUID()
        let changed = state.withLock { s -> Bool in
            guard s.running, s.lastDefault != uid else { return false }
            s.lastDefault = uid
            return true
        }
        if changed { emit(.defaultOutputChanged(uid)) }
    }

    private func emit(_ event: HALEvent) {
        guard let onEvent = state.withLock({ $0.onEvent }) else { return }
        hop { onEvent(event) }
    }

    // MARK: Reads

    /// Output-capable devices that are not BetterTune's own aggregates.
    private func currentDevices() -> [String: AudioObjectID] {
        var result: [String: AudioObjectID] = [:]
        for id in (try? hal.deviceIDs()) ?? [] {
            guard hal.streamCount(of: id, scope: .output) > 0, let uid = try? hal.deviceUID(of: id) else { continue }
            if let name = try? hal.deviceName(of: id), BusAggregateName.classify(name) != .foreign { continue }
            result[uid] = id
        }
        return result
    }

    private func currentDefaultUID() -> String? {
        guard let id = try? hal.defaultOutputDeviceID() else { return nil }
        return try? hal.deviceUID(of: id)
    }
}

// FineTune/Audio/Feedback/GroupStreamPlayer.swift
// BetterTune: a continuous app-generated sound (the metronome) on every member of the engaged
// output group on the legacy engine. Same private aggregate and lanes as `GroupPopPlayer`, but
// held for as long as the sound runs.
import Foundation
import os

/// Plays a mono render closure on every lane.
nonisolated final class GroupStreamSource: LaneSignalSource, @unchecked Sendable {
    private let produce: BusInternalFeeder.Render
    let memberCount: Int
    let sampleRate: Double

    init(render: @escaping BusInternalFeeder.Render, memberCount: Int, sampleRate: Double) {
        self.produce = render
        self.memberCount = max(1, memberCount)
        self.sampleRate = sampleRate
    }

    func render(frames: Int, into planar: UnsafeMutablePointer<Float>) {
        guard frames > 0 else { return }
        produce(planar, frames, sampleRate)
        var m = 1
        while m < memberCount {
            (planar + m * frames).update(from: planar, count: frames)
            m += 1
        }
    }
}

@MainActor
final class GroupStreamPlayer {
    private let logger = Logger(subsystem: "com.studiobaeks.BetterTune", category: "GroupStreamPlayer")
    private var session: TestSignalSession?
    private var members: [String] = []
    private var lastLaneMap: [String: LaneSettings] = [:]
    private var building = false
    /// Bumped by every start and stop, so a build that finishes late is dropped.
    private var generation = 0

    /// A stream is running or being built.
    var isActive: Bool { building || session != nil }

    /// The running stream plays on exactly these members.
    func plays(on candidate: [String]) -> Bool {
        isActive && Set(members) == Set(candidate)
    }

    /// Starts `render` on `members` (clock first). The aggregate is built off the main thread;
    /// `onFailure` runs if that fails. False when there is nothing to fan out to.
    func start(
        _ render: @escaping BusInternalFeeder.Render, members: [String], group: OutputGroup, engine: AudioEngine,
        onFailure: @escaping @MainActor () -> Void
    ) -> Bool {
        guard members.count > 1 else { return false }
        stop()
        self.members = members
        building = true
        let token = generation
        let logger = logger
        Task.detached(priority: .userInitiated) { [weak self, weak engine] in
            let result = Result {
                try TestSignalPlayer.buildSession(
                    requested: members,
                    deviceID: { TestSignalPlayer.hardwareDeviceID(forUID: $0) },
                    makeSource: { GroupStreamSource(render: render, memberCount: $0, sampleRate: $1) },
                    laneSettings: { _ in [:] },
                    logger: logger
                ).0
            }
            await MainActor.run {
                guard let self else {
                    if case .success(let orphan) = result { orphan.destroy() }
                    return
                }
                self.finish(result, token: token, group: group, engine: engine, onFailure: onFailure)
            }
        }
        return true
    }

    private func finish(
        _ result: Result<TestSignalSession, Error>, token: Int, group: OutputGroup, engine: AudioEngine?,
        onFailure: @escaping @MainActor () -> Void
    ) {
        guard token == generation else {
            if case .success(let stale) = result {
                DispatchQueue.global(qos: .utility).async { stale.destroy() }
            }
            return
        }
        building = false
        switch result {
        case .success(let built):
            session = built
            lastLaneMap = [:]
            if let engine { refreshLanes(group: group, engine: engine) }
        case .failure(let error):
            logger.error("Group stream could not start: \(error.localizedDescription, privacy: .public)")
            members = []
            onFailure()
        }
    }

    /// Follows live edits (delay, trim, channel mode, polarity, mute, solo, EQ).
    func refreshLanes(group: OutputGroup, engine: AudioEngine) {
        guard let session else { return }
        let map = engine.laneSettingsMap(for: -1, deviceUIDs: session.deviceUIDs, group: group)
        guard map != lastLaneMap else { return }
        lastLaneMap = map
        session.renderer.lanes.apply { map[$0] ?? .neutral }
    }

    func stop() {
        generation += 1
        building = false
        members = []
        guard let old = session else { return }
        session = nil
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.05) { old.destroy() }
    }
}

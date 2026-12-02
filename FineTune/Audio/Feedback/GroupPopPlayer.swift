// FineTune/Audio/Feedback/GroupPopPlayer.swift
// BetterTune: plays short sounds on every member of the engaged output group on the legacy
// engine, which has no mix bus to feed. The sound goes through a private aggregate of the
// members and the same lanes as the real path (delay, trim, channel mode, EQ), so it is
// aligned like the music is.
//
// The aggregate is built on the first sound (off the main thread; the sound waits for it) and
// kept for a few seconds, so a run of volume steps pays the setup once.
import Foundation
import os

/// The part of a private group aggregate the pop player uses (the real one is a
/// `TestSignalSession`; tests substitute a fake that builds without hardware).
nonisolated protocol GroupPopSession: AnyObject, Sendable {
    var deviceUIDs: [String] { get }
    func applyLanes(_ map: [String: LaneSettings])
    func destroy()
}

extension TestSignalSession: GroupPopSession {
    func applyLanes(_ map: [String: LaneSettings]) {
        renderer.lanes.apply { map[$0] ?? .neutral }
    }
}

/// Plays one `OneShotMixer` on every lane.
nonisolated final class GroupPopSource: LaneSignalSource, @unchecked Sendable {
    let mixer: OneShotMixer
    let memberCount: Int
    let sampleRate: Double

    init(mixer: OneShotMixer, memberCount: Int, sampleRate: Double) {
        self.mixer = mixer
        self.memberCount = max(1, memberCount)
        self.sampleRate = sampleRate
    }

    func render(frames: Int, into planar: UnsafeMutablePointer<Float>) {
        guard frames > 0 else { return }
        planar.update(repeating: 0, count: frames)
        mixer.mix(into: planar, frames: frames, sampleRate: sampleRate)
        var m = 1
        while m < memberCount {
            (planar + m * frames).update(from: planar, count: frames)
            m += 1
        }
    }
}

@MainActor
final class GroupPopPlayer {
    /// How long the aggregate stays up after the last sound or key press.
    static let idleSeconds: TimeInterval = 6

    /// Builds the aggregate for `members` playing `mixer` (blocking; runs off the main thread).
    typealias SessionBuilder = @Sendable (_ members: [String], _ mixer: OneShotMixer) throws -> any GroupPopSession

    private struct Pending {
        let clip: PopClip
        let gain: Float
    }

    private let logger = Logger(subsystem: "com.studiobaeks.BetterTune", category: "GroupPopPlayer")
    private let mixer = OneShotMixer()
    private let buildSession: SessionBuilder
    private var session: (any GroupPopSession)?
    private var sessionMembers: [String] = []
    private var lastLaneMap: [String: LaneSettings] = [:]
    private var building = false
    private var pending: Pending?
    private var idleTask: Task<Void, Never>?
    private let idle: TimeInterval

    /// The real builder: a private aggregate of the members and the same lanes as the live path.
    static let hardwareBuilder: SessionBuilder = { members, mixer in
        try TestSignalPlayer.buildSession(
            requested: members,
            deviceID: { TestSignalPlayer.hardwareDeviceID(forUID: $0) },
            makeSource: { GroupPopSource(mixer: mixer, memberCount: $0, sampleRate: $1) },
            laneSettings: { _ in [:] },
            logger: Logger(subsystem: "com.studiobaeks.BetterTune", category: "GroupPopPlayer")
        ).0
    }

    init(idleSeconds: TimeInterval = GroupPopPlayer.idleSeconds, buildSession: @escaping SessionBuilder = GroupPopPlayer.hardwareBuilder) {
        idle = idleSeconds
        self.buildSession = buildSession
    }

    /// The aggregate for `members` is up (a pop plays at once).
    func isReady(for members: [String]) -> Bool {
        session != nil && Set(sessionMembers) == Set(members)
    }

    var isBuilding: Bool { building }
    /// A sound is still sounding in the mixer.
    var isPlaying: Bool { !mixer.isIdle }

    /// Plays `clip` on `members` (clock first). Returns false when there is nothing to fan out
    /// to. `fallback` runs when the aggregate cannot be built, so the sound is not lost.
    @discardableResult
    func play(
        _ clip: PopClip, gain: Float, members: [String], group: OutputGroup, engine: AudioEngine?,
        fallback: @escaping @MainActor () -> Void
    ) -> Bool {
        guard members.count > 1 else { return false }
        if let session, Set(sessionMembers) == Set(members) {
            refreshLanes(session, group: group, engine: engine)
            mixer.trigger(clip, gain: gain)
            scheduleIdleTeardown()
            return true
        }
        pending = Pending(clip: clip, gain: gain)
        guard !building else { return true }
        startBuild(members: members, group: group, engine: engine, fallback: fallback)
        return true
    }

    /// Builds the aggregate ahead of the first sound (volume key pressed), or keeps the live one
    /// up while keys keep coming. No sound plays.
    func prewarm(members: [String], group: OutputGroup, engine: AudioEngine?) {
        guard members.count > 1 else { return }
        if isReady(for: members) {
            scheduleIdleTeardown()
            return
        }
        guard !building else { return }
        startBuild(members: members, group: group, engine: engine, fallback: {})
    }

    private func startBuild(members: [String], group: OutputGroup, engine: AudioEngine?, fallback: @escaping @MainActor () -> Void) {
        tearDown()
        building = true
        let mixer = mixer
        let builder = buildSession
        Task.detached(priority: .userInitiated) { [weak self, weak engine] in
            let result = Result { try builder(members, mixer) }
            await MainActor.run {
                self?.finishBuild(result, members: members, group: group, engine: engine, fallback: fallback)
            }
        }
    }

    private func finishBuild(
        _ result: Result<any GroupPopSession, Error>, members: [String], group: OutputGroup,
        engine: AudioEngine?, fallback: @escaping @MainActor () -> Void
    ) {
        building = false
        let waiting = pending
        pending = nil
        switch result {
        case .success(let built):
            session = built
            sessionMembers = members
            lastLaneMap = [:]
            refreshLanes(built, group: group, engine: engine)
            if let waiting { mixer.trigger(waiting.clip, gain: waiting.gain) }
            scheduleIdleTeardown()
        case .failure(let error):
            logger.error("Group pop could not start: \(error.localizedDescription, privacy: .public)")
            if waiting != nil { fallback() }
        }
    }

    private func refreshLanes(_ session: any GroupPopSession, group: OutputGroup, engine: AudioEngine?) {
        guard let engine else { return }
        let map = engine.laneSettingsMap(for: -1, deviceUIDs: session.deviceUIDs, group: group)
        guard map != lastLaneMap else { return }
        lastLaneMap = map
        session.applyLanes(map)
    }

    private func scheduleIdleTeardown() {
        idleTask?.cancel()
        let idle = idle
        idleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(idle))
            guard !Task.isCancelled else { return }
            self?.tearDown()
        }
    }

    /// Drops the aggregate (blocking teardown happens off the main thread).
    func tearDown() {
        idleTask?.cancel()
        idleTask = nil
        mixer.clear()
        guard let old = session else { return }
        session = nil
        sessionMembers = []
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.05) { old.destroy() }
    }
}

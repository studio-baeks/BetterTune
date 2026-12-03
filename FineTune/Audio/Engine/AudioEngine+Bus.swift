// FineTune/Audio/Engine/AudioEngine+Bus.swift
// BetterTune: runs AudioEngine on the mix-bus engine (design 8, 12 S8/S9, 13).
//
// In bus mode the engine only produces desired state: `busSync()` turns devices, default
// output, active group, apps, direct apps, performance mode and routes into a `BusPlannerInput`
// and the DSP parameters of every app, device lane and the master into a `BusEngineState`.
// No tap is created here; the `BusController` owns every tap and aggregate.
import AudioToolbox
import Foundation
import os

extension AudioEngine {
    // MARK: Mode

    var isBusMode: Bool { busHost != nil && !busDraining }

    /// The mode the settings ask for, after the availability flag and `--legacy-engine`.
    var desiredEngineMode: EngineMode {
        busAvailability() ? settingsManager.appSettings.engineMode : .legacy
    }

    /// Legacy taps exist when the bus engine is off, and for apps whose bus fell back to L4.
    func legacyTapsAllowed(for pid: pid_t) -> Bool {
        guard busHost != nil else { return true }
        return busFallback.values.contains { $0.contains(pid) }
    }

    /// The Settings picker (or `start()`) changed the engine mode.
    func engineModeChanged() { applyEngineMode() }

    func applyEngineMode() {
        guard !busDraining else { return }  // re-checked when the drain finishes
        let wantsBus = desiredEngineMode == .bus
        if wantsBus && busHost == nil {
            enterBusMode()
        } else if !wantsBus && busHost != nil {
            leaveBusMode()
        }
    }

    private func enterBusMode() {
        logger.info("Engine mode: mix bus")
        // Invariant I6: the legacy engine is gone before the bus builds anything.
        stopHealthMonitor()
        for tap in taps.values { tap.invalidate() }
        taps.removeAll()
        appliedPIDs.removeAll()
        let host = busHostFactory()
        host.onFallbackToLegacy = { [weak self] key in self?.busFellBack(key) }
        host.onDirect = { [weak self] key in self?.busWentDirect(key) }
        host.onDefaultOutputChange = { [weak self] _ in self?.busSync() }
        host.onInternalRouteChanged = { [weak self] in self?.metronome.busRouteChanged() }
        host.setIdleSuspension(settingsManager.appSettings.pauseWhenIdle)
        busHost = host
        attachEffects(to: host)
        metronome.busOutput = self
        applyPersistedSettings()
        metronome.busRouteChanged()
    }

    /// Fades the buses out (an empty plan), waits until every HAL object is gone, then builds
    /// the legacy engine (I6: one engine at a time).
    private func leaveBusMode() {
        guard let host = busHost else { return }
        logger.info("Engine mode: leaving mix bus")
        busDraining = true
        detachEffects()
        host.stopInternal()
        host.apply(BusEngineState())
        drainBus(host, waited: 0, shutDown: false)
    }

    private func drainBus(_ host: BusEngineHost, waited: Double, shutDown: Bool) {
        let step = 0.05
        _ = scheduler.schedule(after: step) { [weak self] in
            guard let self, self.busHost === host else { return }
            let gone = !host.hasLivePlans && host.isQuiescent
            if !shutDown {
                if gone || waited >= 3 {
                    host.shutdown()
                    self.drainBus(host, waited: 0, shutDown: true)
                } else {
                    self.drainBus(host, waited: waited + step, shutDown: false)
                }
            } else if host.isQuiescent || waited >= 3 {
                self.finishLeavingBus()
            } else {
                self.drainBus(host, waited: waited + step, shutDown: true)
            }
        }
    }

    private func finishLeavingBus() {
        busHost = nil
        busDraining = false
        busFallback.removeAll()
        metronome.busOutput = nil
        metronome.busRouteChanged()
        applyEngineMode()  // the setting may have flipped again while draining
        if busHost == nil {
            applyPersistedSettings()
            if permission.status == .authorized, !performanceState.isActive { startHealthMonitor() }
        }
    }

    /// Destroys the bus engine at once (engine stop, app quit).
    func tearDownBusImmediately() {
        guard let host = busHost else { return }
        detachEffects()
        host.shutdown(blocking: true)
        busHost = nil
        busDraining = false
        busFallback.removeAll()
        metronome.busOutput = nil
        metronome.busRouteChanged()
    }

    // MARK: Effects (Audio Unit chains)

    /// The effects UI follows the engine that really runs, not the persisted setting.
    private func attachEffects(to host: BusEngineHost) {
        let model = EffectsUIModel.shared(for: settingsManager)
        let controller = model.controller
        host.effects.setBuilder(AUHostSlotBuilder(quarantine: controller.quarantine))
        host.effects.quarantine = controller.quarantine
        host.effects.cycleFrames = Int(host.controller.timing.aggregateBufferFrames)
        host.effects.onStatus = { [weak controller] id, status in controller?.applySlotStatus(slotID: id, status: status) }
        host.effects.onSuspended = { [weak controller] reason in controller?.setEffectsSuspended(reason: reason) }
        host.effects.onQuarantined = { [weak controller] component, reason in
            controller?.noteQuarantined([component], reason: reason)
        }
        let bridge = BusEffectsBridge(engine: self)
        effectsBridge = bridge
        model.controller.renderer = bridge
        for (slotID, unit) in model.controller.openEditorUnits { host.effects.editorOpened(slotID: slotID, unit: unit) }
        refreshEffectsGate()
    }

    /// Effects run only inside the bus engine: the controls stay off when every bus fell back to
    /// legacy taps (L4) or direct (L5). A partial fallback keeps them on; no statuses yet counts as running.
    private func refreshEffectsGate() {
        guard let host = busHost, !busDraining else { return }
        let statuses = host.controller.statuses
        let running = statuses.isEmpty || statuses.contains { $0.level.isBusLevel }
        EffectsUIModel.shared(for: settingsManager).busRunning = running
    }

    private func detachEffects() {
        let model = EffectsUIModel.shared(for: settingsManager)
        model.busRunning = false
        model.controller.renderer = NoOpEffectsRenderer()
        effectsBridge = nil
    }

    // MARK: Ladder callbacks

    /// L4: the bus is torn down; its apps get legacy taps (I6 holds because the controller
    /// reports after teardown).
    private func busFellBack(_ key: BusKey) {
        guard let host = busHost, !busDraining else { return }
        let result = host.controller.lastResult
        var pids: Set<pid_t> = []
        for app in tapApps {
            switch result.dispositions[BusAppIdentity(app.persistenceIdentifier)] {
            case .slot(let k)?, .rest(let k)?, .overflow(let k)?:
                if k == key { pids.insert(app.id) }
            default: break
            }
        }
        busFallback[key] = pids
        appliedPIDs.subtract(pids)
        applyPersistedSettings()
        let tapped = pids.filter { taps[$0] != nil }
        if tapped.isEmpty { host.controller.reportLegacyFailed(key) }
        refreshEffectsGate()
        logger.warning("Bus \(key.description, privacy: .public) fell back to legacy taps for \(tapped.count) app(s)")
    }

    /// L5: leave the bus's apps untapped (audio plays raw).
    private func busWentDirect(_ key: BusKey) {
        releaseFallback(key)
        refreshEffectsGate()
        logger.error("Bus \(key.description, privacy: .public) is direct: apps play untapped")
    }

    private func releaseFallback(_ key: BusKey) {
        for pid in busFallback.removeValue(forKey: key) ?? [] {
            taps.removeValue(forKey: pid)?.invalidate()
            appliedPIDs.remove(pid)
        }
    }

    // MARK: Sync

    /// Recomputes desired state and hands it to the bus engine. Cheap; the controller debounces.
    func busSync() {
        guard let host = busHost, !busDraining else {
            if busHost == nil { legacyGroupSoundSync() }
            return
        }
        for key in busFallback.keys where host.controller.statuses.first(where: { $0.key == key })?.level != .legacy {
            releaseFallback(key)
        }
        host.apply(makeBusState())
        refreshEffectsGate()
    }

    // MARK: State

    func busTransport(of device: AudioDevice) -> BusTransport {
        switch device.id.readTransportType() {
        case .builtIn: return .builtIn
        case .usb, .thunderbolt, .hdmi, .displayPort: return .wired
        case .airPlay: return .airPlay
        case .bluetooth, .bluetoothLE: return .bluetooth
        default: return .other
        }
    }

    /// The group whose member settings apply to devices of the system bus.
    private func busActiveGroupInput() -> BusGroupInput? {
        guard activeOutputGroup != nil, let defaultUID = deviceVolumeMonitor.defaultDeviceUID else { return nil }
        let uids = followDefaultOutputUIDs(defaultUID: defaultUID)
        guard uids.count > 1 else { return nil }
        return BusGroupInput(memberUIDs: uids, clockUID: uids[0])
    }

    /// Connected members of a group, clock first.
    func busConnectedMembers(of group: OutputGroup) -> [String] {
        group.resolvedOutputUIDs(isConnected: isDeviceConnected, isBuiltIn: isBuiltInDevice, isBluetooth: isBluetoothDevice)
    }

    /// Process ids of an app: its own pid plus the pids of its helper process objects.
    private func busProcessIDs(of app: AudioApp) -> [BusProcessID] {
        var pids: Set<BusProcessID> = [BusProcessID(app.id)]
        for object in app.processObjectIDs {
            if let pid = try? object.readProcessPID() { pids.insert(BusProcessID(pid)) }
        }
        return pids.sorted()
    }

    private func busRoute(for app: AudioApp) -> BusAppRoute {
        if let groupID = settingsManager.appGroupRoute(for: app.persistenceIdentifier),
           let group = settingsManager.outputGroup(id: groupID) {
            let uids = busConnectedMembers(of: group)
            if !uids.isEmpty { return .deviceSet(Set(uids)) }
        }
        if getDeviceSelectionMode(for: app) == .multi {
            let uids = getSelectedDeviceUIDs(for: app).filter { deviceMonitor.device(for: $0) != nil }
            if !uids.isEmpty { return .deviceSet(uids) }
        }
        if followsDefault.contains(app.id) { return .followDefault }
        if let uid = appDeviceRouting[app.id] { return .device(uid) }
        return .followDefault
    }

    private func busAppIsConfigured(_ app: AudioApp) -> Bool {
        let id = app.persistenceIdentifier
        return volumeState.getVolume(for: app.id) != 1 || volumeState.getMute(for: app.id)
            || volumeState.getBoost(for: app.id) != .x1
            || settingsManager.getEQSettings(for: id).isEnabled
            || settingsManager.appBalance(for: id) != 0
            || settingsManager.isAppLevelerEnabled(for: id)
            || !settingsManager.effectChain(for: .app(id)).isEmpty
            || !(settingsManager.isFollowingDefault(for: id))
            || settingsManager.appGroupRoute(for: id) != nil
    }

    /// Meter level of an app in bus mode: its own strip, or the rest strip of the bus that captures it.
    func busAppLevel(for app: AudioApp, host: BusEngineHost) -> Float {
        let identity = BusAppIdentity(app.persistenceIdentifier)
        switch host.controller.lastResult.dispositions[identity] {
        case .slot?: return host.meters.appLevel(identity)
        case .rest(let key)?: return host.meters.restLevel(of: key)
        default: return 0
        }
    }

    static let busSelfIdentity = BusAppIdentity("__self__")

    func makeBusState() -> BusEngineState {
        var state = BusEngineState()
        guard permission.status == .authorized else { return state }

        let outputs = outputDevices.filter { isAliveCheck($0.id) }
        var input = BusPlannerInput()
        input.devices = outputs.map { BusDeviceInfo(uid: $0.uid, transport: busTransport(of: $0)) }
        input.defaultOutputUID = deviceVolumeMonitor.defaultDeviceUID
        input.activeGroup = busActiveGroupInput()
        input.includeSystemSounds = input.activeGroup != nil ? (activeOutputGroup?.includeSystemSounds ?? true) : true
        // Performance mode: input apps are direct (isAutoDirect), instrument devices are protected,
        // and tonal/heavy DSP is bypassed below. The buses keep playing.
        let bypass = bypassEQ, bypassLoud = bypassLoudness
        input.protectedDevices = performanceProtectedUIDs

        // BetterTune's own process is never tapped (its sounds enter through the internal source).
        var planned: [BusAppInput] = [BusAppInput(identity: Self.busSelfIdentity, processIDs: [BusProcessID(ownProcessID)])]
        var direct: Set<BusAppIdentity> = [Self.busSelfIdentity]
        var autoDirect: Set<BusAppIdentity> = []
        for app in tapApps {
            let identity = BusAppIdentity(app.persistenceIdentifier)
            // The alert daemon is idle between alerts: it only takes a slot while boost or EQ is set.
            let isAlert = app.isAlertSource
            let configured = isAlert ? alertIsConfigured(app) : busAppIsConfigured(app)
            planned.append(BusAppInput(
                identity: identity, processIDs: busProcessIDs(of: app), route: busRoute(for: app),
                playsToDeviceUID: isAlert ? alertTarget()?.uid : nil, isConfigured: configured, hasRecentAudio: !isAlert, isListed: !isAlert || configured))
            if settingsManager.isIgnored(app.persistenceIdentifier) { direct.insert(identity) }
            if isAutoDirect(app) { autoDirect.insert(identity) }
            var appState = busAppState(app)
            if bypass { appState.bypassEQ() }
            if bypassLoud { appState.bypassLoudness() }
            appState.auChain = AUChainState(slots: settingsManager.effectChain(for: .app(app.persistenceIdentifier)))
            state.apps[identity] = appState
        }
        input.apps = planned
        input.directApps = direct
        input.autoDirectApps = autoDirect
        state.input = input

        // Master: the group master volume applies only while a group is engaged.
        var master = MasterDSPState()
        if input.activeGroup != nil {
            master.volume = settingsManager.masterVolume
            master.isMuted = settingsManager.isMasterMuted
        }
        master.groupVolume = isDuckedForTestTone ? 0 : 1
        master.eq = settingsManager.masterEQ
        master.leveler.enabled = settingsManager.appSettings.loudnessEqualizationEnabled
        if bypass { master.bypassEQ() }
        if bypassLoud { master.bypassLoudness() }
        master.auChain = AUChainState(slots: settingsManager.effectChain(for: .master))
        state.master = master
        // Performance mode and the global A/B switch only turn the chains' wet path off.
        state.auBypass = bypass || settingsManager.effectsBypassed

        for device in outputs {
            var lane = busLane(for: device)
            if bypass { lane.settings.bypassEQ() }
            if bypassLoud { lane.settings.bypassLoudness() }
            lane.auChain = AUChainState(slots: settingsManager.effectChain(for: .device(device.uid)))
            state.lanes[device.uid] = lane
        }
        return state
    }

    private func busAppState(_ app: AudioApp) -> AppDSPState {
        let id = app.persistenceIdentifier
        var s = AppDSPState()
        s.volume = volumeState.getVolume(for: app.id)
        s.boost = volumeState.getBoost(for: app.id).rawValue
        s.isMuted = volumeState.getMute(for: app.id)
        if app.isAlertSource { s.volume = 1; s.isMuted = false }  // the row's slider is the macOS alert volume
        s.balance = settingsManager.appBalance(for: id)
        s.eq = settingsManager.getEQSettings(for: id)
        s.leveler.enabled = settingsManager.isAppLevelerEnabled(for: id)
        return s
    }

    /// The group whose member settings apply to `uid`: the engaged group, else a group an app
    /// is routed to.
    private func busGroup(containing uid: String) -> (group: OutputGroup, isActive: Bool)? {
        if let active = activeOutputGroup, isOutputGroupEngaged, active.memberUIDs.contains(uid) { return (active, true) }
        // Only a group a running app is routed to can have its own bus, and it must not overlap the
        // system bus (the planner rejects overlapping buses, and the system bus would then carry
        // the group's member settings). Sorted so a device in two groups resolves the same way.
        let systemUIDs: Set<String> = (activeOutputGroup != nil && isOutputGroupEngaged)
            ? Set(activeOutputGroup?.memberUIDs ?? [])
            : Set([deviceVolumeMonitor.defaultDeviceUID].compactMap { $0 })
        let routed = Set(tapApps.compactMap { settingsManager.appGroupRoute(for: $0.persistenceIdentifier) })
        for groupID in routed.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let group = settingsManager.outputGroup(id: groupID), group.memberUIDs.contains(uid),
                  systemUIDs.isDisjoint(with: group.memberUIDs) else { continue }
            return (group, false)
        }
        return nil
    }

    private func busLane(for device: AudioDevice) -> LaneDSPState {
        let uid = device.uid
        let found = busGroup(containing: uid)
        let member = found?.group.member(for: uid)
        var lane = LaneSettings()
        lane.delayMs = member?.delayMs ?? 0
        lane.channelMode = member?.channelMode ?? .stereo
        lane.invertPolarity = member?.invertPolarity ?? false
        var gain = member?.trimGain(atLevel: found?.isActive == true ? groupBalanceLevel : nil) ?? 1
        if member?.isMuted == true { gain = 0 }
        if found?.isActive == true, let solo = soloedDeviceUID, solo != uid,
           found?.group.memberUIDs.contains(solo) == true { gain = 0 }
        let deviceVolume = deviceVolumeMonitor.volumes[device.id] ?? 1
        if outputVolumeBackend(for: device.id) == .software {
            gain *= deviceVolumeMonitor.outputProcessingGain(for: device.id)
        }
        lane.gain = gain
        lane.deviceEQ = (found?.isActive == true ? member?.eq : nil) ?? settingsManager.deviceEQ(for: uid)
        lane.autoEQProfile = autoEQProfileForActivation(deviceUID: uid)
        lane.autoEQPreampEnabled = settingsManager.autoEQPreampEnabled
        lane.loudnessCompensationEnabled = settingsManager.appSettings.loudnessCompensationEnabled
        lane.loudnessVolume = deviceVolume * (found?.isActive == true ? groupMasterGain : 1)
        var state = LaneDSPState()
        state.settings = lane
        state.balance = settingsManager.deviceBalance(for: uid)
        return state
    }

    // MARK: Group routes (per-app route to an output group)

    /// Routes `app` to an output group (nil = back to System Audio). Works in both engines'
    /// settings; only the bus engine plays it (legacy ignores the route).
    func setGroupRoute(for app: AudioApp, groupID: UUID?) {
        settingsManager.setAppGroupRoute(groupID, for: app.persistenceIdentifier)
        busSync()
    }

    func groupRoute(for app: AudioApp) -> UUID? {
        settingsManager.appGroupRoute(for: app.persistenceIdentifier)
    }

    /// Devices for an app row's output menu: in bus mode the available output groups come first.
    func appRouteChoices(devices: [AudioDevice]) -> [AudioDevice] {
        guard isBusMode else { return devices }
        let groups = outputGroups.filter { isOutputGroupAvailable($0) }.map(AudioDevice.groupPlaceholder)
        return groups + devices
    }

    /// Help text of the routing subtitle when the app plays on an output group.
    func routeHelp(for app: AudioApp) -> String? {
        guard let id = groupRoute(for: app), let group = settingsManager.outputGroup(id: id) else { return nil }
        guard let ms = groupRouteExtraLatencyMs(group) else { return l10n("Plays on \"\(group.name)\"") }
        return l10n("Plays on \"\(group.name)\". Adds up to \(Int(ms.rounded())) ms of latency (device alignment).")
    }

    /// Extra latency the route to `group` adds: the largest member delay (PDC holds every
    /// other member back to the slowest one), nil when the group has no delays.
    func groupRouteExtraLatencyMs(_ group: OutputGroup) -> Double? {
        let delay = group.members.map(\.delayMs).max() ?? 0
        return delay > 0 ? delay : nil
    }
}

// MARK: - Metronome and test signal on the bus

extension AudioEngine: BusMetronomeOutput {
    /// Feeds `render` into the system bus. False when the bus is not live (the metronome then
    /// plays through its own AVAudioEngine).
    func startBusInternal(_ render: @escaping BusInternalFeeder.Render) -> Bool {
        guard isBusMode, let host = busHost else { return false }
        return host.startInternal(render)
    }

    func stopBusInternal() { busHost?.stopInternal() }

    var busInternalIsLive: Bool { busHost?.isInternalActive == true && busHost?.canPlayInternal == true }
}

// MARK: - Volume-feedback pop on the group

extension AudioEngine: FeedbackPopOutput {
    var feedbackPopRoute: VolumeFeedback.Route {
        // The bus wins without looking at the group: reading its members costs ~1.5 ms per key.
        if isBusMode, busHost?.canPlayInternal == true { return .bus }
        return VolumeFeedback.route(
            busLive: false,
            groupMemberCount: feedbackGroupUIDs(reuse: false).count,
            groupIncludesSystemSounds: activeOutputGroup?.includeSystemSounds ?? false
        )
    }

    /// Members for the pop path. Reading them costs ~0.8 ms, and the route check is always
    /// followed at once by the enqueue or the prewarm, so that call hands over what it just read
    /// (once, and only within a few milliseconds).
    private func feedbackGroupUIDs(reuse: Bool) -> [String] {
        let now = ProcessInfo.processInfo.systemUptime
        if reuse, let handed = feedbackGroupCache, now - handed.at < 0.05 {
            feedbackGroupCache = nil
            return handed.uids
        }
        let uids = engagedGroupOutputUIDs()
        feedbackGroupCache = (now, uids)
        return uids
    }

    /// Connected members of the engaged group (clock first); empty when no group is engaged.
    func engagedGroupOutputUIDs() -> [String] {
        guard isOutputGroupEngaged, let group = activeOutputGroup, let clock = resolvedClockUID(for: group) else { return [] }
        return followDefaultOutputUIDs(defaultUID: clock)
    }

    func playFeedbackPop(_ clip: PopClip, route: VolumeFeedback.Route, fallback: @escaping @MainActor () -> Void) -> Bool {
        switch route {
        case .bus:
            return busHost?.playOneShot(clip) ?? false
        case .group:
            guard let group = activeOutputGroup else { return false }
            return groupPopPlayer.play(clip, gain: 1, members: feedbackGroupUIDs(reuse: true), group: group, engine: self, fallback: fallback)
        case .defaultDevice:
            return false
        }
    }

    func prewarmFeedbackPop(route: VolumeFeedback.Route) {
        switch route {
        case .bus:
            busHost?.prewarmOneShot()
        case .group:
            guard let group = activeOutputGroup else { return }
            groupPopPlayer.prewarm(members: feedbackGroupUIDs(reuse: true), group: group, engine: self)
        case .defaultDevice:
            break
        }
    }
}

// MARK: - Metronome on the group (legacy engine)

extension AudioEngine: GroupMetronomeOutput {
    var groupInternalWanted: Bool {
        busHost == nil && engagedGroupOutputUIDs().count > 1 && (activeOutputGroup?.includeSystemSounds ?? false)
    }

    func startGroupInternal(_ render: @escaping BusInternalFeeder.Render, onFailure: @escaping @MainActor () -> Void) -> Bool {
        guard groupInternalWanted, let group = activeOutputGroup else { return false }
        return groupStreamPlayer.start(render, members: engagedGroupOutputUIDs(), group: group, engine: self, onFailure: onFailure)
    }

    func stopGroupInternal() { groupStreamPlayer.stop() }

    var groupInternalIsLive: Bool { groupStreamPlayer.plays(on: engagedGroupOutputUIDs()) }

    /// Legacy engine: group, member or lane changes re-pick the metronome output and refresh the
    /// running stream's lanes. Runs from `busSync()`, which every such change already calls.
    func legacyGroupSoundSync() {
        metronome.groupRouteChanged()
        if groupStreamPlayer.isActive, let group = activeOutputGroup {
            groupStreamPlayer.refreshLanes(group: group, engine: self)
        }
    }
}

// MARK: - Effects bridge

/// Forwards chain edits from the effects controller to the bus engine. Chain contents travel
/// through `makeBusState()`, so every change is a state sync; plugin windows are handed to the
/// runtime for parameter mirroring.
@MainActor
final class BusEffectsBridge: EffectsRendering {
    private weak var engine: AudioEngine?
    init(engine: AudioEngine) { self.engine = engine }

    func effectsChainDidChange(_ location: EffectsLocation, slots: [AUSlotState]) { engine?.busSync() }
    func effectsBypassDidChange(_ bypassed: Bool) { engine?.busSync() }
    func effectsEditorOpened(slotID: UUID, unit: AUAudioUnit?) {
        engine?.busHost?.effects.editorOpened(slotID: slotID, unit: unit)
    }
    func effectsEditorClosed(slotID: UUID) { engine?.busHost?.effects.editorClosed(slotID: slotID) }
    func effectsEditorStateSaved(slotID: UUID, state: Data) {
        engine?.busHost?.effects.editorStateSaved(slotID: slotID, state: state)
    }
    func effectsRetry(slotID: UUID) { engine?.busHost?.effects.retry(slotID: slotID) }
}

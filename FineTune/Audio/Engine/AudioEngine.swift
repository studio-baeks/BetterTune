// FineTune/Audio/Engine/AudioEngine.swift
import AppKit
import AudioToolbox
import Foundation
import os
import UserNotifications

@Observable
@MainActor
final class AudioEngine {
    let processMonitor: any AudioProcessMonitoring
    let deviceMonitor: any AudioDeviceProviding
    let bluetoothDeviceMonitor: BluetoothDeviceMonitor
    let deviceVolumeMonitor: any DeviceVolumeProviding
    let volumeState: VolumeState
    let settingsManager: SettingsManager
    let autoEQProfileManager: AutoEQProfileManager
    let permission: AudioRecordingPermission
    let appListCoordinator: AppListCoordinator

    #if !APP_STORE
    let ddcController: DDCController
    #endif

    var taps: [pid_t: any ProcessTapControlling] = [:]

    /// Factory for creating tap controllers. Overridable for testing.
    private let tapFactory: @MainActor (AudioApp, [String], String?) throws -> any ProcessTapControlling

    /// Closure to check if a device is alive. Overridable for testing.
    let isAliveCheck: (AudioDeviceID) -> Bool

    /// One-shot HAL listeners for devices that were present but not alive during priority resolution.
    /// Keyed by AudioDeviceID. Each entry holds the device UID, listener block, and a timeout task.
    private var aliveWatchers: [AudioDeviceID: (uid: String, block: AudioObjectPropertyListenerBlock, timeout: Task<Void, Never>)] = [:]

    /// Number of pending alive watchers (exposed for testing).
    var pendingAliveWatcherCount: Int { aliveWatchers.count }

    var appliedPIDs: Set<pid_t> = []
    var appDeviceRouting: [pid_t: String] = [:]  // pid → deviceUID (always explicit)
    var followsDefault: Set<pid_t> = []  // Apps that follow system default
    /// The last output default confirmed by FineTune (user change or programmatic switch).
    /// Used to restore after macOS auto-switches to a lower-priority device.
    private var lastConfirmedDefaultUID: String?
    /// Timestamp of the last auto-switch override. Used to distinguish rapid BT auto-switches
    /// (< 1s apart) from deliberate user changes (> 1s after last override).
    private var lastAutoSwitchOverrideTime: Date?
    private var pendingCleanup: [pid_t: Task<Void, Never>] = [:]  // Grace period for stale tap cleanup
    private var staleCleanupTask: Task<Void, Never>?  // Debounced cleanup scheduling
    private var healthMonitorTask: Task<Void, Never>?  // Periodic tap health monitor
    private var idleMonitorTask: Task<Void, Never>?  // BetterTune: idle suspension of legacy taps
    private var processRefreshInFlight: Set<pid_t> = []  // Taps being rebuilt for a changed process list
    private var tapRecoveryCooldownUntil: [pid_t: Date] = [:]  // Prevents tap recreation thrashing
    /// BetterTune: member soloed in the active output group (alignment checks; not persisted).
    private(set) var soloedDeviceUID: String?
    let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "BetterTune", category: "AudioEngine")

    // BetterTune: performance safety state (logic lives in "MARK: - BetterTune: Performance safety").
    /// Performance mode (PS-5): active = manual OR any auto condition. Observable for UI.
    private(set) var performanceState = PerformanceModeState()
    /// How long auto conditions must stay clear before performance mode ends (prevents flapping).
    var performanceExitDelay: TimeInterval = 2.0
    /// How long input must stay stopped before an app is tapped again (PS-4).
    var autoDirectRetapDelay: TimeInterval = AutoDirectPolicy.retapDelay
    /// BetterTune's own PID; never auto-directed. Overridable for testing.
    var ownProcessID: pid_t = ProcessInfo.processInfo.processIdentifier
    /// Replaces system notifications for performance mode (tests). nil = UNUserNotificationCenter.
    var performanceNotifier: (@MainActor (_ title: String, _ body: String) -> Void)?
    private var performanceSource: any PerformanceConditionSource
    @ObservationIgnored private var performanceExitTask: EngineScheduledWork?
    /// Delayed work (auto-direct re-tap, performance-mode exit). Tests swap in a manual clock.
    @ObservationIgnored var scheduler: any EngineScheduling = TaskEngineScheduler()
    /// BetterTune: the metronome. Created on first use; no audio runs until it is started.
    @ObservationIgnored private(set) lazy var metronome: MetronomeController = {
        let controller = MetronomeController(settingsManager: settingsManager)
        controller.groupOutput = self
        return controller
    }()
    /// BetterTune: plays the volume-feedback pop on the engaged group on the legacy engine (the bus engine mixes it into the bus).
    @ObservationIgnored private(set) lazy var groupPopPlayer = GroupPopPlayer()
    @ObservationIgnored var feedbackGroupCache: (at: TimeInterval, uids: [String])?
    /// BetterTune: the metronome on the engaged group on the legacy engine.
    @ObservationIgnored private(set) lazy var groupStreamPlayer = GroupStreamPlayer()
    /// PIDs whose input stopped recently; they stay direct until the debounce task fires.
    private var autoDirectRetapTasks: [pid_t: EngineScheduledWork] = [:]
    @ObservationIgnored private var lastInputPIDs: Set<pid_t> = []
    @ObservationIgnored private var rateRecreationInFlight: Set<pid_t> = []
    @ObservationIgnored private var rateRecreationPending: Set<pid_t> = []

    // MARK: Mix-bus engine (AudioEngine+Bus.swift)

    /// The running bus engine, nil in legacy mode. Non-nil while the bus drains at a mode switch.
    @ObservationIgnored var busHost: BusEngineHost?
    @ObservationIgnored var busDraining = false
    /// Receives the effects controller's chain changes while the bus engine runs.
    @ObservationIgnored var effectsBridge: BusEffectsBridge?
    /// Apps that run on legacy taps because their bus reached ladder level L4.
    @ObservationIgnored var busFallback: [BusKey: Set<pid_t>] = [:]
    /// Builds the bus engine (production: `CoreAudioHAL`; tests: `SimulatedHAL`).
    @ObservationIgnored var busHostFactory: @MainActor () -> BusEngineHost = { BusEngineHost(.production()) }
    /// Whether a `.bus` setting may take effect (tests override it; the flag stays false).
    @ObservationIgnored var busAvailability: () -> Bool = { BusEngineAvailability.allowsBusEngine }

    /// Level meters of playing Direct apps (listen-only taps). Nil until the app enables them, so
    /// tests never create taps.
    @ObservationIgnored var directMeters: DirectMeterManager?
    @ObservationIgnored var directMeterTask: Task<Void, Never>?
    /// Whether a process plays output now (tests override).
    @ObservationIgnored var meterProcessRunning: (AudioObjectID) -> Bool = { $0.readProcessIsRunningOutput() }
    /// The output devices of a process (tests override).
    @ObservationIgnored var meterProcessDevices: (AudioObjectID) -> [AudioDeviceID] = {
        (try? $0.readArray(kAudioProcessPropertyDevices, scope: .output, defaultValue: AudioDeviceID.unknown)) ?? []
    }

    // MARK: - Priority State Machine

    /// Tracks whether we're waiting for macOS to potentially auto-switch after a device connect.
    private enum PriorityState {
        case stable
        case pendingAutoSwitch(connectedDeviceUID: String, timeoutTask: Task<Void, Never>)
    }

    private var outputPriorityState: PriorityState = .stable
    private var inputPriorityState: PriorityState = .stable

    /// Grace period for auto-switch detection (wired devices)
    private let autoSwitchGracePeriod: TimeInterval = 2.0

    /// Extended grace period for Bluetooth devices (firmware handshake takes longer)
    private let btAutoSwitchGracePeriod: TimeInterval = 5.0

    // MARK: - Echo Suppression

    private let outputEchoTracker = EchoTracker(label: "Output")
    private let inputEchoTracker = EchoTracker(label: "Input")

    var outputDevices: [AudioDevice] {
        deviceMonitor.outputDevices
    }

    func outputVolumeBackend(for deviceID: AudioDeviceID) -> VolumeControlTier {
        deviceVolumeMonitor.outputVolumeBackend(for: deviceID)
    }

    var inputDevices: [AudioDevice] {
        deviceMonitor.inputDevices
    }

    /// Output devices sorted by user-defined priority order.
    /// Devices in the priority list appear in that order; new/unknown devices are appended alphabetically.
    var prioritySortedOutputDevices: [AudioDevice] {
        let devices = outputDevices
        let priorityOrder = settingsManager.devicePriorityOrder
        let devicesByUID = Dictionary(devices.map { ($0.uid, $0) }, uniquingKeysWith: { _, latest in latest })

        // Collect devices in priority order (skip stale UIDs)
        var sorted: [AudioDevice] = []
        var seen = Set<String>()
        for uid in priorityOrder {
            if let device = devicesByUID[uid] {
                sorted.append(device)
                seen.insert(uid)
            }
        }

        // Append new devices alphabetically
        let remaining = devices
            .filter { !seen.contains($0.uid) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        sorted.append(contentsOf: remaining)

        return sorted
    }

    /// Input devices sorted by user-defined priority order.
    var prioritySortedInputDevices: [AudioDevice] {
        let devices = inputDevices
        let priorityOrder = settingsManager.inputDevicePriorityOrder
        let devicesByUID = Dictionary(devices.map { ($0.uid, $0) }, uniquingKeysWith: { _, latest in latest })

        var sorted: [AudioDevice] = []
        var seen = Set<String>()
        for uid in priorityOrder {
            if let device = devicesByUID[uid] {
                sorted.append(device)
                seen.insert(uid)
            }
        }

        let remaining = devices
            .filter { !seen.contains($0.uid) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        sorted.append(contentsOf: remaining)

        return sorted
    }

    /// Output devices and groups in one priority order (the edit list). A group is represented
    /// by a placeholder `AudioDevice` whose uid is its priority entry.
    var prioritySortedOutputEntries: [AudioDevice] {
        Self.mergeOutputEntries(
            devices: prioritySortedOutputDevices,
            groups: listedOutputGroups,
            priorityOrder: settingsManager.devicePriorityOrder
        )
    }

    nonisolated static func mergeOutputEntries(devices: [AudioDevice], groups: [OutputGroup], priorityOrder: [String]) -> [AudioDevice] {
        let byEntry = Dictionary(groups.map { ($0.priorityEntry, AudioDevice.groupPlaceholder($0)) }, uniquingKeysWith: { _, latest in latest })
        let deviceByUID = Dictionary(devices.map { ($0.uid, $0) }, uniquingKeysWith: { _, latest in latest })
        var result: [AudioDevice] = []
        var seen = Set<String>()
        for entry in priorityOrder where seen.insert(entry).inserted {
            if let group = byEntry[entry] { result.append(group) } else if let device = deviceByUID[entry] { result.append(device) }
        }
        let missingGroups = groups.map(\.priorityEntry).filter { !seen.contains($0) }.compactMap { byEntry[$0] }
        return missingGroups + result + devices.filter { !seen.contains($0.uid) }
    }

    /// What the priority order says the output should be right now.
    enum OutputTarget {
        case device(AudioDevice)
        case group(OutputGroup)
    }

    /// Walks the merged priority order. A group wins when it is available and auto-activates;
    /// otherwise the next entry is tried. Falls back to any alive connected device.
    func resolveOutputTarget(excluding: String? = nil) -> OutputTarget? {
        let connected = Dictionary(outputDevices.map { ($0.uid, $0) }, uniquingKeysWith: { _, latest in latest })
        for entry in settingsManager.devicePriorityOrder {
            if let groupID = OutputGroup.id(fromPriorityEntry: entry) {
                // A hidden group is never turned on automatically (only by hand).
                guard let group = settingsManager.outputGroup(id: groupID), group.autoActivate,
                      !settingsManager.isOutputGroupHidden(groupID),
                      isOutputGroupAvailable(group),
                      excluding.map({ !group.memberUIDs.contains($0) }) ?? true,
                      let clock = resolvedClockUID(for: group),
                      let clockDevice = connected[clock], isAliveCheck(clockDevice.id) else { continue }
                return .group(group)
            }
            // Hidden devices keep their stored place but are never chosen automatically.
            guard entry != excluding, !settingsManager.isOutputDeviceHidden(entry),
                  let device = connected[entry], isAliveCheck(device.id) else { continue }
            return .device(device)
        }
        return outputDevices.first {
            $0.uid != excluding && !settingsManager.isOutputDeviceHidden($0.uid) && isAliveCheck($0.id)
        }.map { .device($0) }
    }

    /// Rank for seeding the priority list: lower wins. Virtual and aggregate devices go last.
    var deviceTransportRank: (AudioDevice) -> Int = { device in
        AudioEngine.priorityRank(for: device.id.readTransportType())
    }

    nonisolated static let virtualPriorityRank = 9

    nonisolated static func priorityRank(for transport: TransportType) -> Int {
        switch transport {
        case .builtIn: return 0
        case .usb, .thunderbolt: return 1
        case .bluetooth, .bluetoothLE: return 2
        case .hdmi, .displayPort: return 3
        case .airPlay: return 4
        case .unknown: return 5
        case .virtual, .aggregate: return virtualPriorityRank
        }
    }

    /// Order in which unseen devices enter the priority list: the current default first (unless
    /// virtual), then physical devices by transport, virtual and aggregate devices last. Stable
    /// within a rank, so ties keep the monitor's name order.
    static func seedPriorityOrder(devices: [AudioDevice], defaultUID: String?, rank: (AudioDevice) -> Int) -> [AudioDevice] {
        let ranked = devices.enumerated().map { index, device -> (AudioDevice, Int, Int) in
            let r = rank(device)
            let effective = (device.uid == defaultUID && r < virtualPriorityRank) ? -1 : r
            return (device, effective, index)
        }
        return ranked.sorted { ($0.1, $0.2) < ($1.1, $1.2) }.map(\.0)
    }

    /// Adds one output device to the priority list. A physical device lands above any
    /// virtual device already listed, so a virtual driver never outranks real hardware by default.
    private func registerOutputDeviceInPriority(_ device: AudioDevice) {
        let isVirtual = deviceTransportRank(device) >= Self.virtualPriorityRank
        let virtualUIDs: Set<String> = isVirtual
            ? []
            : Set(outputDevices.filter { deviceTransportRank($0) >= Self.virtualPriorityRank }.map(\.uid))
        settingsManager.ensureDeviceInPriority(device.uid, aheadOf: virtualUIDs)
    }

    /// Registers any output devices not yet in the priority list.
    /// Call this when devices change (not from computed properties).
    func registerNewDevicesInPriority() {
        let known = Set(settingsManager.devicePriorityOrder)
        let fresh = outputDevices.filter { !known.contains($0.uid) }
        for device in Self.seedPriorityOrder(
            devices: fresh,
            defaultUID: deviceVolumeMonitor.defaultDeviceUID,
            rank: deviceTransportRank
        ) {
            registerOutputDeviceInPriority(device)
        }
        for device in inputDevices {
            settingsManager.ensureInputDeviceInPriority(device.uid)
        }
    }

    /// Returns the highest-priority device that is both connected and alive.
    /// `isDeviceAlive()` is checked internally — callers never need to check separately.
    /// `isEligible` lets the caller leave devices out (hidden ones are never chosen automatically).
    static func resolveHighestPriority(
        priorityOrder: [String],
        connectedDevices: [AudioDevice],
        excluding: String? = nil,
        isAlive: ((AudioDeviceID) -> Bool)? = nil,
        isEligible: ((AudioDevice) -> Bool)? = nil
    ) -> AudioDevice? {
        let eligible = isEligible ?? { _ in true }
        let aliveCheck = isAlive ?? { $0.isDeviceAlive() }
        let connected = Dictionary(
            connectedDevices.map { ($0.uid, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        for uid in priorityOrder {
            guard uid != excluding,
                  let device = connected[uid], eligible(device),
                  aliveCheck(device.id) else { continue }
            return device
        }
        // Fallback: any alive connected device not excluded
        return connectedDevices.first {
            $0.uid != excluding && eligible($0) && aliveCheck($0.id)
        }
    }


    init(
        permission: AudioRecordingPermission,
        settingsManager: SettingsManager,
        autoEQProfileManager: AutoEQProfileManager,
        deviceProvider: (any AudioDeviceProviding)? = nil,
        processMonitor: (any AudioProcessMonitoring)? = nil,
        deviceVolumeMonitor: (any DeviceVolumeProviding)? = nil,
        tapFactory: (@MainActor (AudioApp, [String], String?) throws -> any ProcessTapControlling)? = nil,
        isAlive: ((AudioDeviceID) -> Bool)? = nil,
        performanceSource: (any PerformanceConditionSource)? = nil,
        startMonitorsAutomatically: Bool = true
    ) {
        self.permission = permission
        let manager = settingsManager
        self.settingsManager = manager
        self.appListCoordinator = AppListCoordinator(settingsManager: manager)
        self.autoEQProfileManager = autoEQProfileManager
        self.volumeState = VolumeState(settingsManager: manager)
        self.isAliveCheck = isAlive ?? { $0.isDeviceAlive() }
        self.performanceSource = performanceSource ?? SystemPerformanceConditionSource()

        // If a custom deviceProvider is given, use it directly.
        // Otherwise create a real AudioDeviceMonitor (needed by DeviceVolumeMonitor and default tap factory).
        let realDeviceMonitor: AudioDeviceMonitor?
        if let provider = deviceProvider {
            realDeviceMonitor = provider as? AudioDeviceMonitor
            self.deviceMonitor = provider
        } else {
            let monitor = AudioDeviceMonitor()
            realDeviceMonitor = monitor
            self.deviceMonitor = monitor
        }
        self.processMonitor = processMonitor ?? AudioProcessMonitor()
        self.bluetoothDeviceMonitor = BluetoothDeviceMonitor()

        #if !APP_STORE
        let ddc = DDCController(settingsManager: manager)
        self.ddcController = ddc
        if let dvMonitor = deviceVolumeMonitor {
            self.deviceVolumeMonitor = dvMonitor
        } else {
            guard let realDeviceMonitor else {
                preconditionFailure("AudioEngine: must provide deviceVolumeMonitor when deviceProvider is not AudioDeviceMonitor")
            }
            self.deviceVolumeMonitor = DeviceVolumeMonitor(deviceMonitor: realDeviceMonitor, settingsManager: manager, ddcController: ddc)
        }
        #else
        if let dvMonitor = deviceVolumeMonitor {
            self.deviceVolumeMonitor = dvMonitor
        } else {
            guard let realDeviceMonitor else {
                preconditionFailure("AudioEngine: must provide deviceVolumeMonitor when deviceProvider is not AudioDeviceMonitor")
            }
            self.deviceVolumeMonitor = DeviceVolumeMonitor(deviceMonitor: realDeviceMonitor, settingsManager: manager)
        }
        #endif

        // Tap factory: use provided factory or default to ProcessTapController
        if let factory = tapFactory {
            self.tapFactory = factory
        } else {
            self.tapFactory = { app, deviceUIDs, preferredSource in
                if deviceUIDs.count == 1 {
                    return ProcessTapController(
                        app: app,
                        targetDeviceUID: deviceUIDs[0],
                        deviceMonitor: realDeviceMonitor,
                        preferredTapSourceDeviceUID: preferredSource
                    )
                } else {
                    return ProcessTapController(
                        app: app,
                        targetDeviceUIDs: deviceUIDs,
                        deviceMonitor: realDeviceMonitor,
                        preferredTapSourceDeviceUID: preferredSource
                    )
                }
            }
        }

        outputEchoTracker.onTimeout = { [weak self] _ in
            self?.restoreConfirmedDefault()
        }
        inputEchoTracker.onTimeout = { [weak self] _ in
            guard let self, self.settingsManager.appSettings.lockInputDevice else { return }
            self.restoreLockedInputDevice()
        }

        // Wire callbacks — needed for both test and production mode
        wireCallbacks()
        manager.onEffectsChanged = { [weak self] in self?.busSync() }

        if startMonitorsAutomatically {
            Task { @MainActor in
                if self.permission.status == .authorized {
                    self.processMonitor.start()
                }
                self.deviceMonitor.start()
                self.bluetoothDeviceMonitor.start()

                #if !APP_STORE
                ddc.onProbeCompleted = { [weak self] in
                    self?.deviceVolumeMonitor.refreshAfterDDCProbe()
                    self?.refreshAllTapOutputStates()
                }
                ddc.start()
                #endif

                // Start device volume monitor AFTER deviceMonitor.start() populates devices
                self.deviceVolumeMonitor.start()

                self.runStartupSequence()
            }
        }

        // Start process monitor when permission is granted
        if startMonitorsAutomatically && permission.status != .authorized {
            observePermissionGranted()
        }
    }

    private func observePermissionGranted() {
        withObservationTracking {
            _ = self.permission.status
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.permission.status == .authorized {
                    self.processMonitor.start()
                    self.applyPersistedSettings()
                    self.startHealthMonitor()
                    self.logger.info("Audio capture authorized — process monitor started")
                } else {
                    self.observePermissionGranted()
                }
            }
        }
    }

    /// Pushes a device's new volume into the taps (VU meter, loudness) and the lanes (software
    /// volume, trim keyframes, loudness level). Also used after BetterTune writes a hardware
    /// volume itself, because the HAL listener's echo is deduped and never reaches here.
    @discardableResult
    private func applyDeviceVolumeChange(deviceID: AudioDeviceID, newVolume: Float) -> String? {
        guard let deviceUID = deviceMonitor.outputDevices.first(where: { $0.id == deviceID })?.uid else { return nil }
        let loudnessEnabled = settingsManager.appSettings.loudnessCompensationEnabled && !bypassLoudness
        for (_, tap) in taps {
            if tap.currentDeviceUID == deviceUID {
                tap.currentDeviceVolume = newVolume
                if tap.currentDeviceUIDs.count == 1,
                   outputVolumeBackend(for: deviceID) == .software {
                    tap.volume = effectiveVolume(for: tap.app.id, deviceUIDs: tap.currentDeviceUIDs)
                }
                tap.updateLoudnessCompensation(
                    volume: effectiveLoudnessVolume(for: tap),
                    enabled: loudnessEnabled
                )
            }
        }
        // BetterTune: lanes carry each member's software volume and loudness level.
        refreshLaneSettings(containing: deviceUID)
        return deviceUID
    }

    /// Wire all event callbacks from monitors to AudioEngine handlers.
    private func wireCallbacks() {
        // Sync device volume changes to taps for VU meter accuracy
        deviceVolumeMonitor.onVolumeChanged = { [weak self] deviceID, newVolume in
            guard let self, let deviceUID = self.applyDeviceVolumeChange(deviceID: deviceID, newVolume: newVolume) else { return }
            self.handleGroupVolumeChange(deviceUID: deviceUID, newVolume: newVolume)
        }

        deviceVolumeMonitor.onMuteChanged = { [weak self] deviceID, isMuted in
            guard let self else { return }
            guard let deviceUID = self.deviceMonitor.outputDevices.first(where: { $0.id == deviceID })?.uid else { return }
            for (_, tap) in self.taps {
                if tap.currentDeviceUID == deviceUID {
                    tap.isDeviceMuted = isMuted
                    if tap.currentDeviceUIDs.count == 1,
                       self.outputVolumeBackend(for: deviceID) == .software {
                        tap.volume = self.effectiveVolume(for: tap.app.id, deviceUIDs: tap.currentDeviceUIDs)
                    }
                }
            }
            self.refreshLaneSettings(containing: deviceUID)
            self.mirrorGroupMuteChange(deviceUID: deviceUID, isMuted: isMuted)
        }

        processMonitor.onAppsChanged = { [weak self] apps in
            self?.applyPersistedSettings()
            self?.scheduleStaleCleanup()
            self?.evaluatePerformanceConditions()
        }

        // BetterTune: in performance mode, apps that start capturing input leave the tap path (PS-4).
        (processMonitor as? any AudioInputActivityProviding)?.onInputActivityChanged = { [weak self] pids in
            self?.handleInputActivityChanged(pids)
        }
        performanceSource.onChange = { [weak self] in
            self?.evaluatePerformanceConditions()
        }

        // Priority order closures — only for concrete AudioDeviceMonitor
        if let realMonitor = deviceMonitor as? AudioDeviceMonitor {
            realMonitor.outputPriorityOrder = { [weak self] in
                self?.settingsManager.devicePriorityOrder ?? []
            }
            realMonitor.inputPriorityOrder = { [weak self] in
                self?.settingsManager.inputDevicePriorityOrder ?? []
            }
            realMonitor.onOutputDeviceSampleRateChanged = { [weak self] uid, newRate in
                Task { @MainActor [weak self] in
                    await self?.handleOutputDeviceSampleRateChanged(uid: uid, newRate: newRate)
                }
            }
        }

        deviceMonitor.onDeviceDisconnected = { [weak self] deviceUID, deviceName in
            self?.handleDeviceDisconnected(deviceUID, name: deviceName)
            self?.bluetoothDeviceMonitor.refresh()
        }

        deviceMonitor.onDeviceConnected = { [weak self] deviceUID, deviceName in
            self?.handleDeviceConnected(deviceUID, name: deviceName)
            self?.bluetoothDeviceMonitor.notifyDeviceAppearedInCoreAudio()
        }

        deviceMonitor.onInputDeviceDisconnected = { [weak self] deviceUID, deviceName in
            self?.logger.info("Input device disconnected: \(deviceName) (\(deviceUID))")
            self?.handleInputDeviceDisconnected(deviceUID)
        }

        deviceMonitor.onInputDeviceConnected = { [weak self] deviceUID, deviceName in
            self?.logger.info("Input device connected: \(deviceName) (\(deviceUID))")
            self?.settingsManager.ensureInputDeviceInPriority(deviceUID)
            self?.handleInputDeviceConnected(deviceUID, name: deviceName)
        }

        (deviceVolumeMonitor as? DeviceVolumeMonitor)?.onSystemDeviceChanged = { [weak self] in
            self?.alertRouteChanged()
        }

        deviceVolumeMonitor.onDefaultDeviceChanged = { [weak self] newDefaultUID in
            self?.handleDefaultDeviceChanged(newDefaultUID)
        }

        deviceVolumeMonitor.onDefaultInputDeviceChanged = { [weak self] newDefaultInputUID in
            Task { @MainActor [weak self] in
                self?.handleDefaultInputDeviceChanged(newDefaultInputUID)
            }
        }
    }

    var apps: [AudioApp] {
        processMonitor.activeApps
    }

    /// BetterTune: every process the engine taps, the listed apps plus the alert daemon.
    var tapApps: [AudioApp] {
        apps + (alertApp.flatMap { alertIsConfigured($0) ? [$0] : nil } ?? [])
    }

    // MARK: - Displayable Apps (Active + Pinned Inactive)

    /// Combined list of active apps and pinned inactive apps for UI display, without the alert row.
    /// Pinned apps come first in the user's order (default: alphabetical), then unpinned active
    /// apps alphabetically.
    var displayableApps: [DisplayableApp] {
        let (byID, ids) = arrangedSounds(includeAlert: false)
        return ids.compactMap { byID[$0] }
    }

    /// Every Sounds row, hidden ones included (edit mode): apps and the alert row in one order.
    var soundsRows: [SoundsRow] {
        let (byID, ids) = arrangedSounds(includeAlert: true)
        return ids.compactMap { id in
            if id == SoundsOrdering.alertID { return .alert }
            return byID[id].map { .app($0) }
        }
    }

    /// The normal popup's Sounds rows: hidden apps and a hidden alert row are left out.
    var visibleSoundsRows: [SoundsRow] {
        soundsRows.filter { row in
            switch row {
            case .alert: return settingsManager.isAlertRowVisible
            case .app(let app): return !settingsManager.isAppHidden(app.id)
            }
        }
    }

    /// Edit mode's Hidden section: hidden apps and the alert row when it is hidden (unsorted).
    func hiddenSoundsItems(alertName: String) -> [HiddenItem] {
        soundsRows.compactMap { row in
            switch row {
            case .alert:
                return settingsManager.isAlertRowVisible ? nil : HiddenItem(kind: .alert, key: SoundsOrdering.alertID, name: alertName)
            case .app(let app):
                return settingsManager.isAppHidden(app.id) ? HiddenItem(kind: .app, key: app.id, name: app.displayName) : nil
            }
        }
    }

    /// Drag in edit mode: `visibleTarget` is a slot of the list without the hidden rows; hidden
    /// pinned apps keep their stored positions.
    func moveVisibleSoundsRow(id: String, visibleTarget: Int) {
        let full = soundsRows.map(\.id)
        let visible = visibleSoundsRows.map(\.id)
        let target = HiddenList.fullInsertionIndex(full: full, visible: visible, id: id, visibleTarget: visibleTarget)
        moveSoundsRow(id: id, to: target)
    }

    private func arrangedSounds(includeAlert: Bool) -> ([String: DisplayableApp], [String]) {
        let activeApps = apps
            .filter { !$0.isSystemVoice && !appListCoordinator.isIgnored(identifier: $0.persistenceIdentifier) }
        let activeIdentifiers = Set(activeApps.map { $0.persistenceIdentifier })
        let byName: (String, String) -> Bool = { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }

        let pinnedInactiveInfos = appListCoordinator.pinnedAppInfo()
            .filter {
                !activeIdentifiers.contains($0.persistenceIdentifier)
                    && !appListCoordinator.isIgnored(identifier: $0.persistenceIdentifier)
            }

        let pinnedActive = activeApps
            .filter { appListCoordinator.isPinned(identifier: $0.persistenceIdentifier) }
            .sorted { byName($0.name, $1.name) }
            .map { DisplayableApp.active($0) }
        let pinnedInactive = pinnedInactiveInfos
            .sorted { byName($0.displayName, $1.displayName) }
            .map { DisplayableApp.pinnedInactive($0) }
        let unpinnedActive = activeApps
            .filter { !appListCoordinator.isPinned(identifier: $0.persistenceIdentifier) }
            .sorted { byName($0.name, $1.name) }
            .map { DisplayableApp.active($0) }

        let pinned = pinnedActive + pinnedInactive
        var byID: [String: DisplayableApp] = [:]
        for app in pinned + unpinnedActive { byID[app.id] = app }
        let ids = SoundsOrdering.arrange(
            pinned: pinned.map(\.id), unpinned: unpinnedActive.map(\.id),
            includeAlert: includeAlert, order: settingsManager.soundsOrder)
        return (byID, ids)
    }

    /// Edit-mode drag of a Sounds row to `target` (index in the resulting list). Dropping an app
    /// pins it; the new order is stored. Audio settings are untouched.
    func moveSoundsRow(id: String, to target: Int) {
        let rows = soundsRows
        let ids = rows.map(\.id)
        let pinned = Set(rows.compactMap { row -> String? in
            if case .app(let app) = row, isPinned(identifier: app.id) { return app.id }
            return nil
        })
        guard ids.contains(id) else { return }
        if id != SoundsOrdering.alertID, !pinned.contains(id),
           case .app(.active(let app))? = rows.first(where: { $0.id == id }) {
            pinApp(app)
        }
        let result = SoundsOrdering.afterDrag(list: ids, id: id, to: target, pinned: pinned, order: settingsManager.soundsOrder)
        settingsManager.setSoundsOrder(result.order)
    }

    /// "Move to Direct": the app is no longer tapped and is listed in the Direct section.
    func moveAppToDirect(id: String) {
        for displayable in displayableApps {
            switch displayable {
            case .active(let app) where app.persistenceIdentifier == id:
                ignoreApp(app)
                return
            case .pinnedInactive(let info) where info.persistenceIdentifier == id:
                settingsManager.ignoreApp(id, info: IgnoredAppInfo(
                    persistenceIdentifier: info.persistenceIdentifier,
                    displayName: info.displayName,
                    bundleID: info.bundleID))
                return
            default:
                continue
            }
        }
    }

    /// What the normal popup lists: hidden apps are left out (they stay tapped and keep their settings).
    var visibleDisplayableApps: [DisplayableApp] {
        displayableApps.filter { !settingsManager.isAppHidden($0.id) }
    }

    func isAppHidden(identifier: String) -> Bool {
        settingsManager.isAppHidden(identifier)
    }

    func setAppHidden(identifier: String, hidden: Bool) {
        settingsManager.setAppHidden(identifier, hidden: hidden)
    }

    // MARK: - Pinning

    /// Pin an active app so it remains visible when inactive.
    func pinApp(_ app: AudioApp) {
        appListCoordinator.pinApp(app)
    }

    /// Unpin an app by its persistence identifier.
    func unpinApp(_ identifier: String) {
        appListCoordinator.unpinApp(identifier)
    }

    /// Check if an app is pinned.
    func isPinned(_ app: AudioApp) -> Bool {
        appListCoordinator.isPinned(app)
    }

    /// Check if an identifier is pinned (for inactive apps).
    func isPinned(identifier: String) -> Bool {
        appListCoordinator.isPinned(identifier: identifier)
    }

    // MARK: - Ignored Apps

    /// Hide an active app so FineTune ignores it entirely. Persists the ignore,
    /// then tears down the live tap so audio returns to natural volume.
    func ignoreApp(_ app: AudioApp) {
        defer { busSync() }
        appListCoordinator.recordIgnore(app)

        if let tap = taps.removeValue(forKey: app.id) {
            tap.invalidate()
        }
        appDeviceRouting.removeValue(forKey: app.id)
        followsDefault.remove(app.id)
        appliedPIDs.remove(app.id)
    }

    /// Unhide an app by its persistence identifier.
    /// Immediately creates a tap if the app is currently running.
    func unignoreApp(_ identifier: String) {
        appListCoordinator.clearIgnore(identifier)
        applyPersistedSettings()
        busSync()
    }

    /// Check if an identifier is hidden.
    func isIgnored(identifier: String) -> Bool {
        appListCoordinator.isIgnored(identifier: identifier)
    }

    // MARK: - Inactive App Settings (by persistence identifier)

    func getVolumeForInactive(identifier: String) -> Float {
        appListCoordinator.getVolumeForInactive(identifier: identifier)
    }

    func setVolumeForInactive(identifier: String, to volume: Float) {
        appListCoordinator.setVolumeForInactive(identifier: identifier, to: volume)
    }

    func getBoostForInactive(identifier: String) -> BoostLevel {
        appListCoordinator.getBoostForInactive(identifier: identifier)
    }

    func setBoostForInactive(identifier: String, to boost: BoostLevel) {
        appListCoordinator.setBoostForInactive(identifier: identifier, to: boost)
    }

    func getMuteForInactive(identifier: String) -> Bool {
        appListCoordinator.getMuteForInactive(identifier: identifier)
    }

    func setMuteForInactive(identifier: String, to muted: Bool) {
        appListCoordinator.setMuteForInactive(identifier: identifier, to: muted)
    }

    func getEQSettingsForInactive(identifier: String) -> EQSettings {
        appListCoordinator.getEQSettingsForInactive(identifier: identifier)
    }

    func setEQSettingsForInactive(_ settings: EQSettings, identifier: String) {
        appListCoordinator.setEQSettingsForInactive(settings, identifier: identifier)
    }

    func getDeviceRoutingForInactive(identifier: String) -> String? {
        appListCoordinator.getDeviceRoutingForInactive(identifier: identifier)
    }

    func setDeviceRoutingForInactive(identifier: String, deviceUID: String?) {
        appListCoordinator.setDeviceRoutingForInactive(identifier: identifier, deviceUID: deviceUID)
    }

    func isFollowingDefaultForInactive(identifier: String) -> Bool {
        appListCoordinator.isFollowingDefaultForInactive(identifier: identifier)
    }

    func getDeviceSelectionModeForInactive(identifier: String) -> DeviceSelectionMode {
        appListCoordinator.getDeviceSelectionModeForInactive(identifier: identifier)
    }

    func setDeviceSelectionModeForInactive(identifier: String, to mode: DeviceSelectionMode) {
        appListCoordinator.setDeviceSelectionModeForInactive(identifier: identifier, to: mode)
    }

    func getSelectedDeviceUIDsForInactive(identifier: String) -> Set<String> {
        appListCoordinator.getSelectedDeviceUIDsForInactive(identifier: identifier)
    }

    func setSelectedDeviceUIDsForInactive(identifier: String, to uids: Set<String>) {
        appListCoordinator.setSelectedDeviceUIDsForInactive(identifier: identifier, to: uids)
    }

    /// Audio levels for all active apps (for VU meter visualization)
    /// Returns a dictionary mapping PID to peak audio level (0-1)
    var audioLevels: [pid_t: Float] {
        var levels: [pid_t: Float] = [:]
        for (pid, tap) in taps {
            levels[pid] = tap.audioLevel
        }
        return levels
    }

    /// Get audio level for a specific app
    func getAudioLevel(for app: AudioApp) -> Float {
        taps[app.id]?.audioLevel ?? 0.0
    }

    /// Level of the audio going to an output device: the loudest tap that plays on it.
    func outputLevel(forDeviceUID uid: String) -> Float {
        var level: Float = 0
        for tap in taps.values where tap.currentDeviceUIDs.contains(uid) {
            level = max(level, tap.audioLevel)
        }
        return level
    }

    /// Level of an engaged output group: the loudest of its members; 0 while it is not the active group.
    func outputLevel(forGroup group: OutputGroup) -> Float {
        guard activeOutputGroup?.id == group.id else { return 0 }
        return group.memberUIDs.reduce(Float(0)) { max($0, outputLevel(forDeviceUID: $1)) }
    }

    func start() {
        // Monitors have internal guards against double-starting
        if permission.status == .authorized {
            processMonitor.start()
        }
        deviceMonitor.start()
        runStartupSequence()
        logger.info("AudioEngine started")
    }

    /// Shared by the launch Task and `start()` so the two paths cannot drift. Performance
    /// conditions are evaluated before any tap exists: our own taps would otherwise mask a
    /// device that a DAW already holds.
    func runStartupSequence() {
        restoreActiveOutputGroup()
        activateTopPriorityGroup()
        applyEngineMode()
        startPerformanceSafety()
        applyPersistedSettings()
        registerNewDevicesInPriority()
        // Seed the confirmed default from whatever macOS has at startup (a restored group set it already)
        if lastConfirmedDefaultUID == nil {
            lastConfirmedDefaultUID = deviceVolumeMonitor.defaultDeviceUID
        }
        if permission.status == .authorized, busHost == nil {
            startHealthMonitor()
        }
        if settingsManager.appSettings.lockInputDevice {
            restoreLockedInputDevice()
        }
    }

    var isHealthMonitorRunning: Bool { healthMonitorTask != nil }

    func stop(blocking: Bool = false) {
        stopPerformanceSafety()
        stopHealthMonitor()
        stopDirectMeters()
        processMonitor.stop()
        deviceMonitor.stop()
        for tap in taps.values {
            // At quit the process may end before queued teardown runs and leave muting aggregates.
            if blocking { tap.invalidateBlocking(timeout: 1.5) } else { tap.invalidate() }
        }
        taps.removeAll()
        tearDownBusImmediately()
        logger.info("AudioEngine stopped")
    }

    /// Explicit shutdown for app termination. Ensures all listeners are cleaned up.
    /// Call from applicationWillTerminate or equivalent lifecycle hook.
    /// Note: For menu bar apps, process exit cleans up resources anyway, so this is optional.
    func shutdown() {
        stop(blocking: true)  // also destroys the bus engine's taps and aggregates
        deviceVolumeMonitor.stop()
        logger.info("AudioEngine shutdown complete")
    }

    // MARK: - Settings Reset

    /// Resets all persisted settings and synchronizes in-memory engine state.
    /// Active taps are kept alive but reverted to defaults (unity volume, unmuted, flat EQ).
    func handleSettingsReset() {
        // 1. Clear persisted state
        settingsManager.resetAllSettings()
        EffectsUIModel.shared(for: settingsManager).controller.closeEditorsWithoutSlots()

        // 2. Clear in-memory routing and tracking state
        appliedPIDs.removeAll()
        appDeviceRouting.removeAll()
        followsDefault.removeAll()
        soloedDeviceUID = nil

        // 3. Clear cached per-app audio state
        volumeState.resetAll()

        // 4. Refresh output state caches so software-backed devices reset to defaults.
        deviceVolumeMonitor.refreshOutputDeviceStates()

        // 5. Push defaults to all active taps
        for tap in taps.values {
            applyTapOutputState(to: tap, for: tap.app.id, deviceUIDs: tap.currentDeviceUIDs)
            tap.updateEQSettings(.flat)
            tap.updateMasterEQ(EQSettings(isEnabled: false))
            tap.updateAutoEQProfile(nil)
            tap.updateLoudnessCompensation(volume: effectiveLoudnessVolume(for: tap), enabled: false)
        }

        // 6. Reset cleared the performance lists and behaviour switches: re-evaluate watchers and
        // conditions, then re-apply the (default) behaviour if performance mode is active.
        performanceSettingsChanged()
        performanceBehaviorChanged()

        // 7. Re-apply from clean settings (re-establishes routing to system default)
        applyEngineMode()
        applyPersistedSettings()

        // 7. Things the engine does not own: bus idle suspension follows the default again, and
        // the app resets hotkeys and re-reconciles the media-key tap.
        idleSuspensionChanged()
        onSettingsReset?()

        logger.info("Settings reset: engine state synchronized")
    }

    /// Fired at the end of `handleSettingsReset`; the app wires hotkey and media-key resets here.
    var onSettingsReset: (() -> Void)?

    func setVolume(for app: AudioApp, to volume: Float) {
        volumeState.setVolume(for: app.id, to: volume, identifier: app.persistenceIdentifier)
        defer { busSync() }
        if let deviceUID = appDeviceRouting[app.id] {
            ensureTapExists(for: app, deviceUID: deviceUID)
        }
        if let tap = taps[app.id] {
            tap.volume = effectiveVolume(for: app.id, deviceUIDs: tap.currentDeviceUIDs)
            if settingsManager.appSettings.loudnessCompensationEnabled, !bypassLoudness {
                tap.updateLoudnessCompensation(
                    volume: effectiveLoudnessVolume(for: tap),
                    enabled: true
                )
                if tap.currentDeviceUIDs.count > 1 {
                    tap.updateLaneSettings(laneSettingsMap(for: app.id, deviceUIDs: tap.currentDeviceUIDs))
                }
            }
        }
    }

    func getVolume(for app: AudioApp) -> Float {
        volumeState.getVolume(for: app.id)
    }

    // MARK: - Boost

    func setBoost(for app: AudioApp, to boost: BoostLevel) {
        volumeState.setBoost(for: app.id, to: boost, identifier: app.persistenceIdentifier)
        defer { busSync() }
        if let tap = taps[app.id] {
            tap.volume = effectiveVolume(for: app.id, deviceUIDs: tap.currentDeviceUIDs)
        }
    }

    func getBoost(for app: AudioApp) -> BoostLevel {
        volumeState.getBoost(for: app.id)
    }

    /// Effective gain for ProcessTapController: app volume × boost, plus optional
    /// single-device software output gain for software-backed devices.
    /// Single-device-routed apps on `.software`-backed devices always receive the
    /// device's software gain; multi-destination routing keeps `appGain` alone
    /// because per-device software gain has no unambiguous meaning across fan-out.
    private func effectiveVolume(for pid: pid_t, deviceUIDs: [String]? = nil) -> Float {
        // BetterTune: apps that follow an engaged output group also get the group master volume.
        let masterGain: Float = (followsDefault.contains(pid) && isOutputGroupEngaged) ? groupMasterGain : 1
        let appGain = volumeState.getVolume(for: pid) * volumeState.getBoost(for: pid).rawValue * masterGain

        // Multi-device (lane) routes apply each device's software volume inside its lane.
        guard let resolvedUIDs = deviceUIDs, resolvedUIDs.count == 1,
              let primaryUID = resolvedUIDs.first,
              let device = deviceMonitor.device(for: primaryUID),
              outputVolumeBackend(for: device.id) == .software else {
            return appGain
        }

        return appGain * deviceVolumeMonitor.outputProcessingGain(for: device.id)
    }

    /// Estimated listening level for loudness compensation: device volume × per-app slider.
    /// Does not include boost (intentional amplification beyond reference).
    /// The compensator's phon estimation clamps to [0,1] so values > 1 are treated as reference.
    private func effectiveLoudnessVolume(for tap: any ProcessTapControlling) -> Float {
        tap.currentDeviceVolume * volumeState.getVolume(for: tap.app.id)
    }

    func applyTapOutputState(to tap: any ProcessTapControlling, for pid: pid_t, deviceUIDs: [String]? = nil) {
        let resolvedUIDs = deviceUIDs ?? tap.currentDeviceUIDs
        tap.volume = effectiveVolume(for: pid, deviceUIDs: resolvedUIDs)
        tap.isMuted = volumeState.getMute(for: pid)

        if let primaryUID = resolvedUIDs.first,
           let device = deviceMonitor.device(for: primaryUID) {
            tap.currentDeviceVolume = deviceVolumeMonitor.volumes[device.id] ?? 1.0
            tap.isDeviceMuted = deviceVolumeMonitor.muteStates[device.id] ?? false
        } else {
            tap.currentDeviceVolume = 1.0
            tap.isDeviceMuted = false
        }

        // BetterTune: per-device processing follows the device set.
        if resolvedUIDs.count > 1 {
            tap.updateLaneSettings(laneSettingsMap(for: pid, deviceUIDs: resolvedUIDs))
        } else if let primaryUID = resolvedUIDs.first {
            tap.updateDeviceEQ(bypassEQ ? EQSettings(isEnabled: false) : settingsManager.deviceEQ(for: primaryUID))
        }
    }

    private func refreshAllTapOutputStates() {
        for tap in taps.values {
            applyTapOutputState(to: tap, for: tap.app.id, deviceUIDs: tap.currentDeviceUIDs)
        }
    }

    func toggleMute(for app: AudioApp) {
        let current = volumeState.getMute(for: app.id)
        setMute(for: app, to: !current)
    }

    func currentVolume(for app: AudioApp) -> Float {
        volumeState.getVolume(for: app.id)
    }

    func isMuted(for app: AudioApp) -> Bool {
        volumeState.getMute(for: app.id)
    }

    func isAudibleNow(bundleID: String) -> Bool {
        guard let app = apps.first(where: { $0.bundleID == bundleID }) else {
            return false
        }
        return app.processObjectIDs.contains { $0.readProcessIsRunning() }
    }

    func setMute(for app: AudioApp, to muted: Bool) {
        volumeState.setMute(for: app.id, to: muted, identifier: app.persistenceIdentifier)
        taps[app.id]?.isMuted = muted
        busSync()
    }

    func getMute(for app: AudioApp) -> Bool {
        volumeState.getMute(for: app.id)
    }

    /// Update EQ settings for an app
    func setEQSettings(_ settings: EQSettings, for app: AudioApp) {
        guard let tap = taps[app.id] else {
            if busHost != nil {
                settingsManager.setEQSettings(settings, for: app.persistenceIdentifier)
                busSync()
            }
            return
        }
        tap.updateEQSettings(bypassEQ ? EQSettings(isEnabled: false) : settings)
        settingsManager.setEQSettings(settings, for: app.persistenceIdentifier)
    }

    /// Get EQ settings for an app
    func getEQSettings(for app: AudioApp) -> EQSettings {
        return settingsManager.getEQSettings(for: app.persistenceIdentifier)
    }

    // MARK: - Per-Device AutoEQ

    func getAutoEQProfile(for deviceUID: String) -> AutoEQProfile? {
        guard let selection = settingsManager.getAutoEQSelection(for: deviceUID) else { return nil }
        return autoEQProfileManager.profile(for: selection.profileID)
    }

    func setAutoEQProfile(for deviceUID: String, profileID: String?) {
        if let profileID {
            settingsManager.setAutoEQSelection(for: deviceUID, to: AutoEQSelection(profileID: profileID, isEnabled: true))
        } else {
            settingsManager.setAutoEQSelection(for: deviceUID, to: nil)
        }
        applyAutoEQToTaps(for: deviceUID)
        refreshLaneAutoEQ(for: deviceUID)
    }

    func setAutoEQEnabled(for deviceUID: String, enabled: Bool) {
        guard var selection = settingsManager.getAutoEQSelection(for: deviceUID) else { return }
        selection.isEnabled = enabled
        settingsManager.setAutoEQSelection(for: deviceUID, to: selection)
        applyAutoEQToTaps(for: deviceUID)
        refreshLaneAutoEQ(for: deviceUID)
    }

    func getAutoEQSelection(for deviceUID: String) -> AutoEQSelection? {
        settingsManager.getAutoEQSelection(for: deviceUID)
    }

    var autoEQPreampEnabled: Bool {
        settingsManager.autoEQPreampEnabled
    }

    func setAutoEQPreampEnabled(_ enabled: Bool) {
        settingsManager.autoEQPreampEnabled = enabled
        for tap in taps.values {
            tap.setAutoEQPreampEnabled(enabled)
        }
        refreshAllLaneSettings()
    }

    func setLoudnessCompensationEnabled(_ enabled: Bool) {
        for tap in taps.values {
            tap.updateLoudnessCompensation(volume: effectiveLoudnessVolume(for: tap), enabled: enabled && !bypassLoudness)
        }
        refreshAllLaneSettings()
    }

    func setLoudnessEqualizationEnabled(_ enabled: Bool) {
        var settings = LoudnessEqualizerSettings()
        settings.enabled = enabled && !bypassLoudness
        for tap in taps.values {
            tap.updateLoudnessEqualization(settings)
        }
        busSync()
    }

    /// Apply AutoEQ profile to all taps currently routed to the given device.
    private func applyAutoEQToTaps(for deviceUID: String) {
        for tap in taps.values {
            guard tap.currentDeviceUID == deviceUID else { continue }
            applyAutoEQToTap(tap)
        }
    }

    /// Synchronous in-memory AutoEQ profile lookup. nil = not yet cached.
    func autoEQProfileForActivation(deviceUID: String) -> AutoEQProfile? {
        guard let device = deviceMonitor.device(for: deviceUID), device.allowsAutoEQ else { return nil }
        guard let selection = settingsManager.getAutoEQSelection(for: deviceUID), selection.isEnabled else { return nil }
        return autoEQProfileManager.profile(for: selection.profileID)
    }

    func tapInitialState(forApp app: AudioApp, deviceUIDs: [String], deviceVolume: Float) -> TapInitialState {
        let primaryDeviceUID = deviceUIDs.first ?? ""
        let bypass = bypassEQ, bypassLoud = bypassLoudness
        let off = EQSettings(isEnabled: false)
        var loudnessEqSettings = LoudnessEqualizerSettings()
        loudnessEqSettings.enabled = settingsManager.appSettings.loudnessEqualizationEnabled && !bypassLoud
        return TapInitialState(
            eqSettings: bypass ? off : settingsManager.getEQSettings(for: app.persistenceIdentifier),
            autoEQProfile: bypass ? nil : autoEQProfileForActivation(deviceUID: primaryDeviceUID),
            autoEQPreampEnabled: settingsManager.autoEQPreampEnabled,
            loudnessVolume: deviceVolume * volumeState.getVolume(for: app.id),
            loudnessCompensationEnabled: settingsManager.appSettings.loudnessCompensationEnabled && !bypassLoud,
            loudnessEqualizerSettings: loudnessEqSettings,
            masterEQ: bypass ? off : settingsManager.masterEQ,
            deviceEQ: bypass ? off : settingsManager.deviceEQ(for: primaryDeviceUID),
            laneSettings: deviceUIDs.count > 1 ? laneSettingsMap(for: app.id, deviceUIDs: deviceUIDs) : [:],
            ioBufferFrames: settingsManager.appSettings.ioBufferFrames
        )
    }

    /// Skips AutoEQ entirely for devices that don't allow it (virtual devices).
    /// If the profile isn't loaded yet, triggers an async fetch and applies when ready.
    func applyAutoEQToTap(_ tap: any ProcessTapControlling) {
        guard !bypassEQ else {
            tap.updateAutoEQProfile(nil)
            return
        }
        guard let deviceUID = tap.currentDeviceUID else { return }

        // Skip AutoEQ for non-headphone devices (or if device not found in monitor)
        guard let device = deviceMonitor.device(for: deviceUID) else {
            logger.debug("AutoEQ skip for \(tap.app.name): device \(deviceUID) not found in monitor")
            return
        }
        guard device.allowsAutoEQ else {
            tap.updateAutoEQProfile(nil)
            logger.debug("AutoEQ skip for \(tap.app.name): \(device.name) doesn't allow AutoEQ")
            return
        }

        guard let selection = settingsManager.getAutoEQSelection(for: deviceUID),
              selection.isEnabled else {
            tap.updateAutoEQProfile(nil)
            logger.debug("AutoEQ skip for \(tap.app.name): no selection or disabled for \(device.name)")
            return
        }

        // Try in-memory first (instant)
        if let profile = autoEQProfileManager.profile(for: selection.profileID) {
            tap.updateAutoEQProfile(profile)
            return
        }

        // Profile not loaded yet — fetch asynchronously
        tap.updateAutoEQProfile(nil)
        Task { @MainActor in
            guard let profile = await autoEQProfileManager.resolveProfile(for: selection.profileID) else { return }
            // Verify tap still exists and is still routed to the same device
            guard tap.currentDeviceUID == deviceUID else { return }
            guard let latestSelection = settingsManager.getAutoEQSelection(for: deviceUID),
                  latestSelection.profileID == selection.profileID,
                  latestSelection.isEnabled else { return }
            tap.updateAutoEQProfile(profile)
        }
    }

    /// Sets the system default output device, routes followsDefault apps, and registers
    /// an echo so the resulting CoreAudio callback is consumed rather than treated as
    /// an external change.
    /// UI code should call this instead of `deviceVolumeMonitor.setDefaultDevice` directly.
    @discardableResult
    func setDefaultOutputDevice(_ deviceID: AudioDeviceID) -> Bool {
        // BetterTune: choosing a single device means "play here only" — even the group's clock.
        if activeOutputGroup != nil {
            clearActiveGroup(reason: .userChoseDevice)
        }
        // HAL posts no notification for an unchanged default, so an echo registered here would
        // never be consumed and would swallow the next genuine change.
        let defaultWillChange = deviceMonitor.outputDevices.first(where: { $0.id == deviceID })
            .map { $0.uid != deviceVolumeMonitor.defaultDeviceUID } ?? true
        guard deviceVolumeMonitor.setDefaultDevice(deviceID) else {
            if let uid = deviceMonitor.outputDevices.first(where: { $0.id == deviceID })?.uid {
                routeFollowsDefaultApps(to: uid)
            }
            return false
        }
        if let uid = deviceMonitor.outputDevices.first(where: { $0.id == deviceID })?.uid {
            if defaultWillChange {
                outputEchoTracker.increment(uid)
                pendingDefaultOutputUID = uid
            }
            lastConfirmedDefaultUID = uid
            routeFollowsDefaultApps(to: uid)
        }
        return true
    }

    /// Sets the output device for an app.
    /// - Parameters:
    ///   - app: The app to route
    ///   - deviceUID: The device UID to route to, or nil to follow system default
    func setDevice(for app: AudioApp, deviceUID: String?) {
        defer { busSync() }
        // A device or System Audio choice replaces a route to an output group.
        settingsManager.setAppGroupRoute(nil, for: app.persistenceIdentifier)
        if let deviceUID = deviceUID {
            // Explicit device selection - stop following default
            followsDefault.remove(app.id)
            // Defensive: re-persist routing even if in-memory state matches,
            // to guard against settings file corruption or incomplete prior writes
            settingsManager.setDeviceRouting(for: app.persistenceIdentifier, deviceUID: deviceUID)

            // If transitioning from follows-default to explicit and tap has a stream-specific
            // source, refresh to mixdown so it won't go stale when the default changes later.
            if let tap = taps[app.id], tap.tapSourceDeviceUID != nil {
                Task {
                    do {
                        try await tap.refreshTapSource(nil)
                        self.applyTapOutputState(to: tap, for: app.id)
                    } catch {
                        self.logger.error("Failed to refresh tap source for \(app.name): \(error)")
                    }
                }
            }

            // A tap fanned out to a group can still sit on several devices while the stored
            // route already equals this UID (the group's clock): move it too.
            let tapOnTarget = taps[app.id].map { $0.plannedDeviceUIDs == [deviceUID] } ?? true
            guard appDeviceRouting[app.id] != deviceUID || !tapOnTarget else { return }
            appDeviceRouting[app.id] = deviceUID
        } else {
            // "System Audio" selected - follow default
            followsDefault.insert(app.id)
            settingsManager.setFollowDefault(for: app.persistenceIdentifier)

            // Route to current default (if available)
            guard let defaultUID = deviceVolumeMonitor.defaultDeviceUID else {
                // No default available yet - routing will happen when default becomes available
                // via handleDefaultDeviceChanged callback
                logger.warning("No default device available for \(app.name), will route when available")
                return
            }
            let wanted = followDefaultOutputUIDs(defaultUID: defaultUID)
            guard appDeviceRouting[app.id] != defaultUID || taps[app.id].map({ $0.plannedDeviceUIDs != wanted }) == true else { return }
            appDeviceRouting[app.id] = defaultUID
        }

        // Switch tap if needed
        guard let targetUID = appDeviceRouting[app.id] else { return }
        let targetUIDs = followsDefault.contains(app.id) ? followDefaultOutputUIDs(defaultUID: targetUID) : [targetUID]
        let preferredTapSourceUID = preferredTapSourceDeviceUID(forOutputUIDs: targetUIDs, isFollowsDefault: followsDefault.contains(app.id))
        if let tap = taps[app.id] {
            prepareLanes(tap, deviceUIDs: targetUIDs)
            Task {
                do {
                    try await tap.updateDevices(to: targetUIDs, preferredTapSourceDeviceUID: preferredTapSourceUID)
                    self.applyTapOutputState(to: tap, for: app.id, deviceUIDs: targetUIDs)
                    self.applyAutoEQToTap(tap)
                    self.logger.debug("Switched \(app.name) to device: \(targetUID)")
                } catch {
                    self.logger.error("Failed to switch device for \(app.name): \(error.localizedDescription)")
                }
            }
        } else {
            ensureTapExists(for: app, deviceUID: targetUID)
        }
    }

    func getDeviceUID(for app: AudioApp) -> String? {
        appDeviceRouting[app.id]
    }

    /// Returns true if the app follows system default device
    func isFollowingDefault(for app: AudioApp) -> Bool {
        followsDefault.contains(app.id)
    }

    // MARK: - Multi-Device Selection

    /// Gets the device selection mode for an app
    func getDeviceSelectionMode(for app: AudioApp) -> DeviceSelectionMode {
        volumeState.getDeviceSelectionMode(for: app.id)
    }

    /// Sets the device selection mode for an app.
    /// Triggers tap reconfiguration when mode changes.
    func setDeviceSelectionMode(for app: AudioApp, to mode: DeviceSelectionMode) {
        let previousMode = volumeState.getDeviceSelectionMode(for: app.id)
        volumeState.setDeviceSelectionMode(for: app.id, to: mode, identifier: app.persistenceIdentifier)
        defer { busSync() }
        if mode == .multi { stopFollowingDefaultForMulti(app) }

        guard previousMode != mode else { return }

        Task {
            await updateTapForCurrentMode(for: app)
        }
    }

    /// A multi-device app keeps its own device set: a later default change must not collapse it.
    private func stopFollowingDefaultForMulti(_ app: AudioApp) {
        guard followsDefault.remove(app.id) != nil else { return }
        if let uid = appDeviceRouting[app.id] {
            settingsManager.setDeviceRouting(for: app.persistenceIdentifier, deviceUID: uid)
        }
    }

    /// Gets the selected device UIDs for multi-mode
    func getSelectedDeviceUIDs(for app: AudioApp) -> Set<String> {
        volumeState.getSelectedDeviceUIDs(for: app.id)
    }

    /// Sets the selected device UIDs for multi-mode.
    /// Triggers tap reconfiguration when in multi mode.
    func setSelectedDeviceUIDs(for app: AudioApp, to uids: Set<String>) {
        let previousUIDs = volumeState.getSelectedDeviceUIDs(for: app.id)
        volumeState.setSelectedDeviceUIDs(for: app.id, to: uids, identifier: app.persistenceIdentifier)
        defer { busSync() }

        if getDeviceSelectionMode(for: app) == .multi { stopFollowingDefaultForMulti(app) }

        guard previousUIDs != uids,
              getDeviceSelectionMode(for: app) == .multi else { return }

        Task {
            await updateTapForCurrentMode(for: app)
        }
    }

    /// Updates tap configuration based on current mode and selected devices
    private func updateTapForCurrentMode(for app: AudioApp) async {
        let mode = getDeviceSelectionMode(for: app)

        let deviceUIDs: [String]
        switch mode {
        case .single:
            if isFollowingDefault(for: app), let defaultUID = deviceVolumeMonitor.defaultDeviceUID {
                deviceUIDs = followDefaultOutputUIDs(defaultUID: defaultUID)
            } else if let deviceUID = appDeviceRouting[app.id] {
                deviceUIDs = [deviceUID]
            } else if let defaultUID = deviceVolumeMonitor.defaultDeviceUID {
                deviceUIDs = [defaultUID]
            } else {
                logger.warning("No device available for \(app.name) in single mode")
                return
            }

        case .multi:
            let selectedUIDs = orderedForClock(Array(getSelectedDeviceUIDs(for: app)))
            if selectedUIDs.isEmpty {
                return
            }
            deviceUIDs = selectedUIDs
        }

        // Update or create tap with the device set
        if let tap = taps[app.id] {
            // Tap exists - update devices
            if tap.plannedDeviceUIDs != deviceUIDs {
                do {
                    let preferredTapSourceUID = preferredTapSourceDeviceUID(forOutputUIDs: deviceUIDs, isFollowsDefault: followsDefault.contains(app.id))
                    prepareLanes(tap, deviceUIDs: deviceUIDs)
                    try await tap.updateDevices(to: deviceUIDs, preferredTapSourceDeviceUID: preferredTapSourceUID)
                    applyTapOutputState(to: tap, for: app.id, deviceUIDs: deviceUIDs)
                    logger.debug("Updated \(app.name) to \(deviceUIDs.count) device(s)")
                } catch {
                    logger.error("Failed to update devices for \(app.name): \(error.localizedDescription)")
                }
            }
        } else {
            // No tap exists - create one
            ensureTapWithDevices(for: app, deviceUIDs: deviceUIDs)
        }
    }

    /// Creates a tap with the specified device UIDs
    func ensureTapWithDevices(for app: AudioApp, deviceUIDs: [String]) {
        guard !deviceUIDs.isEmpty else { return }
        guard taps[app.id] == nil else { return }
        guard permission.status == .authorized else { return }
        guard canTap(app) else { return }
        // Performance mode: never touch a device the instrument path uses.
        guard performanceProtectedUIDs.isDisjoint(with: deviceUIDs) else { return }

        let preferredTapSourceUID = preferredTapSourceDeviceUID(forOutputUIDs: deviceUIDs, isFollowsDefault: followsDefault.contains(app.id))
        do {
            let tap = try tapFactory(app, deviceUIDs, preferredTapSourceUID)
            applyTapOutputState(to: tap, for: app.id, deviceUIDs: deviceUIDs)

            let initial = tapInitialState(
                forApp: app,
                deviceUIDs: deviceUIDs,
                deviceVolume: tap.currentDeviceVolume
            )
            try tap.activate(initial: initial)
            taps[app.id] = tap

            // Catalog AutoEQ may not have been cached yet — kick off async resolve.
            if initial.autoEQProfile == nil {
                applyAutoEQToTap(tap)
            }

            logger.debug("Created tap for \(app.name) on \(deviceUIDs.count) device(s)")
        } catch {
            logger.error("Failed to create tap for \(app.name): \(error.localizedDescription)")
        }
    }

    func applyPersistedSettings() {
        defer { busSync() }
        guard permission.status == .authorized else { return }

        // BetterTune: default direct list (PS-3) and performance mode (PS-5) come first — neither
        // should ever cost an app its natural audio path.
        autoIgnoreDirectApps()

        // Warm the AutoEQ cache for every (app, device) selection so that subsequent
        // tap activations can apply correction synchronously inside activate(initial:)
        // instead of falling back to the async resolve path. Imported profiles are
        // already loaded by AutoEQProfileManager.init.
        let selectedProfileIDs: Set<String> = Set(apps.compactMap { app -> String? in
            let deviceUID = appDeviceRouting[app.id] ?? deviceVolumeMonitor.defaultDeviceUID
            guard let deviceUID, let selection = settingsManager.getAutoEQSelection(for: deviceUID) else { return nil }
            return selection.isEnabled ? selection.profileID : nil
        })
        let manager = autoEQProfileManager
        Task { @MainActor in
            for id in selectedProfileIDs where manager.profile(for: id) == nil {
                _ = await manager.resolveProfile(for: id)
            }
        }

        for app in apps {
            // A helper process that started audio after the tap was built is not in the tap's
            // process list: rebuild the tap so it is captured too.
            if appliedPIDs.contains(app.id), let tap = taps[app.id],
               tap.app.processObjectIDs != app.processObjectIDs, !processRefreshInFlight.contains(app.id) {
                processRefreshInFlight.insert(app.id)
                let pid = app.id
                Task { @MainActor in
                    await self.recreateTap(for: pid)
                    self.processRefreshInFlight.remove(pid)
                }
                continue
            }
            guard !appliedPIDs.contains(app.id) else { continue }
            guard !settingsManager.isIgnored(app.persistenceIdentifier) else { continue }
            guard !isAutoDirect(app) else { continue }  // BetterTune: PS-4

            // Load saved device selection mode (single vs multi)
            let savedMode = volumeState.loadSavedDeviceSelectionMode(for: app.id, identifier: app.persistenceIdentifier)
            let mode = savedMode ?? .single

            // Load saved volume, mute, and boost state
            let savedVolume = volumeState.loadSavedVolume(for: app.id, identifier: app.persistenceIdentifier)
            let savedMute = volumeState.loadSavedMute(for: app.id, identifier: app.persistenceIdentifier)
            _ = volumeState.loadSavedBoost(for: app.id, identifier: app.persistenceIdentifier)

            // Handle multi-device mode
            if mode == .multi {
                if let savedUIDs = volumeState.loadSavedSelectedDeviceUIDs(for: app.id, identifier: app.persistenceIdentifier),
                   !savedUIDs.isEmpty {
                    // Filter to currently available devices, maintaining deterministic order
                    // BetterTune: clock-friendly order (built-in, wired, Bluetooth) instead of UID order
                    let availableUIDs = orderedForClock(savedUIDs.filter { deviceMonitor.device(for: $0) != nil })
                    if !availableUIDs.isEmpty {
                        logger.debug("Restoring multi-device mode for \(app.name) with \(availableUIDs.count) device(s)")
                        ensureTapWithDevices(for: app, deviceUIDs: availableUIDs)

                        // Mark as applied if tap created successfully (the bus engine has no tap to wait for)
                        guard taps[app.id] != nil || busHost != nil else { continue }
                        // Set primary device routing so the UI row renders
                        appDeviceRouting[app.id] = availableUIDs[0]
                        appliedPIDs.insert(app.id)

                        // Apply volume (with boost) and mute
                        if savedVolume != nil {
                            if let tap = taps[app.id] {
                                applyTapOutputState(to: tap, for: app.id, deviceUIDs: availableUIDs)
                            }
                        }
                        if let muted = savedMute, muted {
                            taps[app.id]?.isMuted = true
                        }
                        continue  // Skip single-device path
                    }
                    // All saved devices unavailable - fall through to single-device mode
                    logger.debug("All multi-mode devices unavailable for \(app.name), falling back to single mode")
                }
            }

            // Single-device mode (or multi-mode fallback)
            let deviceUID: String
            if settingsManager.isFollowingDefault(for: app.persistenceIdentifier) {
                // App follows system default (new app or explicitly set to follow)
                followsDefault.insert(app.id)
                guard let defaultUID = deviceVolumeMonitor.defaultDeviceUID else {
                    logger.warning("No default device available for \(app.name), deferring setup")
                    continue
                }
                deviceUID = defaultUID
                logger.debug("App \(app.name) follows system default: \(deviceUID)")
            } else if let savedDeviceUID = settingsManager.getDeviceRouting(for: app.persistenceIdentifier),
                      deviceMonitor.device(for: savedDeviceUID) != nil {
                // Explicit device routing exists and device is available
                deviceUID = savedDeviceUID
                logger.debug("Applying saved device routing to \(app.name): \(deviceUID)")
            } else {
                // Saved device temporarily unavailable: fall back to system default for now
                // Don't persist - keep original device preference for when it reconnects
                followsDefault.insert(app.id)
                guard let defaultUID = deviceVolumeMonitor.defaultDeviceUID else {
                    logger.warning("No default device for \(app.name), deferring setup")
                    continue
                }
                deviceUID = defaultUID
                logger.debug("App \(app.name) device temporarily unavailable, using default: \(deviceUID)")
            }
            appDeviceRouting[app.id] = deviceUID

            // If a tap already exists but is on the wrong device (e.g., app reappeared
            // after the default changed while it was absent), switch it.
            let wantedUIDs = followsDefault.contains(app.id) ? followDefaultOutputUIDs(defaultUID: deviceUID) : [deviceUID]
            if let existingTap = taps[app.id], existingTap.plannedDeviceUIDs != wantedUIDs {
                let preferredSource = preferredTapSourceDeviceUID(forOutputUIDs: wantedUIDs, isFollowsDefault: followsDefault.contains(app.id))
                prepareLanes(existingTap, deviceUIDs: wantedUIDs)
                Task {
                    do {
                        try await existingTap.updateDevices(to: wantedUIDs, preferredTapSourceDeviceUID: preferredSource)
                        self.applyTapOutputState(to: existingTap, for: app.id, deviceUIDs: wantedUIDs)
                        self.applyAutoEQToTap(existingTap)
                    } catch {
                        self.logger.error("Failed to re-route \(app.name) to \(deviceUID): \(error.localizedDescription)")
                    }
                }
                appliedPIDs.insert(app.id)
                continue
            }

            // Always create tap for audio apps (always-on strategy)
            ensureTapExists(for: app, deviceUID: deviceUID)

            // Only mark as applied if tap was successfully created
            // This allows retry on next applyPersistedSettings() call if tap failed
            guard taps[app.id] != nil else { continue }
            appliedPIDs.insert(app.id)

            if savedVolume != nil {
                let effective = effectiveVolume(for: app.id, deviceUIDs: taps[app.id]?.currentDeviceUIDs ?? [deviceUID])
                let displayPercent = Int(effective * 100)
                logger.debug("Applying saved volume \(displayPercent)% (with boost) to \(app.name)")
                taps[app.id]?.volume = effective
            }

            if let muted = savedMute, muted {
                logger.debug("Applying saved mute state to \(app.name)")
                taps[app.id]?.isMuted = true
            }
        }
        syncAlertTap()
    }

    func ensureTapExists(for app: AudioApp, deviceUID: String) {
        guard taps[app.id] == nil else { return }
        guard permission.status == .authorized else { return }
        guard canTap(app) else { return }
        guard !performanceProtectedUIDs.contains(deviceUID) else { return }

        // BetterTune: a follow-default app on an engaged output group plays on every member.
        if followsDefault.contains(app.id), deviceUID == deviceVolumeMonitor.defaultDeviceUID {
            let groupUIDs = followDefaultOutputUIDs(defaultUID: deviceUID)
            if groupUIDs.count > 1 {
                ensureTapWithDevices(for: app, deviceUIDs: groupUIDs)
                return
            }
        }

        let preferredTapSourceUID = preferredTapSourceDeviceUID(forOutputUIDs: [deviceUID], isFollowsDefault: followsDefault.contains(app.id))
        do {
            let tap = try tapFactory(app, [deviceUID], preferredTapSourceUID)
            applyTapOutputState(to: tap, for: app.id, deviceUIDs: [deviceUID])

            let initial = tapInitialState(
                forApp: app,
                deviceUIDs: [deviceUID],
                deviceVolume: tap.currentDeviceVolume
            )
            try tap.activate(initial: initial)
            taps[app.id] = tap

            // Catalog AutoEQ may not have been cached yet — kick off async resolve.
            // Imported profiles always hit the synchronous path above.
            if initial.autoEQProfile == nil {
                applyAutoEQToTap(tap)
            }

            logger.debug("Created tap for \(app.name)")
        } catch {
            logger.error("Failed to create tap for \(app.name): \(error.localizedDescription)")
        }
    }

    /// Restores the default to `lastConfirmedDefaultUID` (what the user/FineTune intended).
    /// Falls back to highest-priority device if the confirmed device is gone.
    private func restoreConfirmedDefault() {
        if let restoreUID = lastConfirmedDefaultUID,
           let device = deviceMonitor.device(for: restoreUID),
           isAliveCheck(device.id) {
            if deviceVolumeMonitor.defaultDeviceUID != restoreUID {
                if deviceVolumeMonitor.setDefaultDevice(device.id) {
                    outputEchoTracker.increment(restoreUID)
                    pendingDefaultOutputUID = restoreUID
                    logger.info("Restored default → \(device.name)")
                }
            }
            routeFollowsDefaultApps(to: restoreUID)
        } else {
            reEvaluateOutputDefault()
        }
    }

    /// Ensures system default matches highest-priority alive connected device.
    /// Routes followsDefault apps and switches their taps if default changes.
    /// Returns the resolved target UID.
    @discardableResult
    private func reEvaluateOutputDefault(excluding: String? = nil) -> String? {
        guard let resolved = resolveOutputTarget(excluding: excluding) else { return nil }

        let target: AudioDevice
        switch resolved {
        case .group(let group):
            // The group owns the output: its clock becomes the default.
            if !(isOutputGroupEngaged && activeOutputGroup?.id == group.id) { activateOutputGroup(group.id) }
            guard let clock = resolvedClockUID(for: group) else { return nil }
            return clock
        case .device(let device):
            target = device
        }

        let currentDefault = deviceVolumeMonitor.defaultDeviceUID
        if target.uid != currentDefault {
            if deviceVolumeMonitor.setDefaultDevice(target.id) {
                outputEchoTracker.increment(target.uid)
                pendingDefaultOutputUID = target.uid
                logger.info("System default → \(target.name)")
            }
        }

        lastConfirmedDefaultUID = target.uid
        routeFollowsDefaultApps(to: target.uid)
        return target.uid
    }

    /// Ensures system default input matches highest-priority alive connected input device.
    /// Returns the resolved target UID.
    @discardableResult
    private func reEvaluateInputDefault(excluding: String? = nil) -> String? {
        guard let target = Self.resolveHighestPriority(
            priorityOrder: settingsManager.inputDevicePriorityOrder,
            connectedDevices: inputDevices,
            excluding: excluding,
            isAlive: isAliveCheck,
            isEligible: { [settingsManager] in !settingsManager.isInputDeviceHidden($0.uid) }
        ) else { return nil }

        if target.uid != deviceVolumeMonitor.defaultInputDeviceUID {
            if deviceVolumeMonitor.setDefaultInputDevice(target.id) {
                inputEchoTracker.increment(target.uid)
                logger.info("Default input → \(target.name)")
            }
        }
        return target.uid
    }

    /// Routes all followsDefault apps to the given device UID and switches their taps.
    /// Early-exits if all apps are already routed to the target (avoids unnecessary tap switches).
    private func routeFollowsDefaultApps(to targetUID: String, sourceDeviceDead: Bool = false) {
        defer { busSync() }
        // Alerts join or leave the group's fan-out with the group itself.
        defer { syncAlertTap() }
        // BetterTune: following anything other than the active group's clock device means the
        // user (or macOS, or priority fallback) moved away from the group — turn it off. This is
        // the single place that enforces GR-2/GR-8, so every default change path agrees.
        if let group = activeOutputGroup, resolvedClockUID(for: group) != targetUID {
            clearActiveGroup(reason: .defaultMoved)
        }

        let targetUIDs = followDefaultOutputUIDs(defaultUID: targetUID)
        let routingChanged = !followsDefault.allSatisfy({ appDeviceRouting[$0] == targetUID })
        let devicesChanged = followsDefault.contains { taps[$0].map { $0.plannedDeviceUIDs != targetUIDs } ?? false }
        guard routingChanged || devicesChanged else { return }

        for pid in followsDefault {
            appDeviceRouting[pid] = targetUID
        }

        var tapsToSwitch: [(app: AudioApp, tap: any ProcessTapControlling)] = []
        // Walk the taps, not the running-app list: a paused app keeps its tap for a grace period.
        for pid in followsDefault {
            guard let tap = taps[pid], tap.plannedDeviceUIDs != targetUIDs else { continue }
            tapsToSwitch.append((tap.app, tap))
        }
        guard !tapsToSwitch.isEmpty else { return }

        for (app, tap) in tapsToSwitch {
            prepareLanes(tap, deviceUIDs: targetUIDs, pid: app.id)
        }
        Task {
            for (app, tap) in tapsToSwitch {
                do {
                    let preferredTapSourceUID = self.preferredTapSourceDeviceUID(forOutputUIDs: targetUIDs, isFollowsDefault: true)
                    try await tap.updateDevices(to: targetUIDs, preferredTapSourceDeviceUID: preferredTapSourceUID, sourceDeviceDead: sourceDeviceDead)
                    self.applyTapOutputState(to: tap, for: app.id, deviceUIDs: targetUIDs)
                    self.applyAutoEQToTap(tap)
                } catch {
                    self.logger.error("Failed to switch \(app.name) to \(targetUIDs): \(error.localizedDescription)")
                }
            }
        }
    }

    /// Called when device disappears - updates routing and switches taps immediately
    private func handleDeviceDisconnected(_ deviceUID: String, name deviceName: String) {
        defer { refreshPerformanceWatchers(); evaluatePerformanceConditions() }
        defer { busSync() }
        // Clean up alive watcher — use UID lookup since device is already removed from monitor
        removeAliveWatcher(forUID: deviceUID)

        // If we were waiting for macOS to auto-switch to this device, cancel — it's gone
        if case .pendingAutoSwitch(let uid, let task) = outputPriorityState, uid == deviceUID {
            task.cancel()
            outputPriorityState = .stable
        }

        // Snapshot before async callbacks can update it
        let wasDefaultOutput = deviceUID == deviceVolumeMonitor.defaultDeviceUID

        // BetterTune: output-group members are handled first; their taps are skipped below.
        let groupOutcome = handleGroupMemberDisconnected(deviceUID, name: deviceName, wasDefaultOutput: wasDefaultOutput)

        // Use priority-based fallback (resolve checks isDeviceAlive internally)
        let fallbackDevice = Self.resolveHighestPriority(
            priorityOrder: settingsManager.devicePriorityOrder,
            connectedDevices: outputDevices,
            excluding: deviceUID,
            isAlive: isAliveCheck,
            isEligible: { [settingsManager] in !settingsManager.isOutputDeviceHidden($0.uid) }
        ) ?? Self.resolveHighestPriority(
            // Only hidden devices are left: the displaced taps still need somewhere to play.
            priorityOrder: settingsManager.devicePriorityOrder,
            connectedDevices: outputDevices,
            excluding: deviceUID,
            isAlive: isAliveCheck
        )

        // A device that is not the default left: displaced apps join the output the user is on,
        // not the top of the priority list (which the default may legitimately differ from).
        let displacedTargetUID: String? = {
            guard !wasDefaultOutput, let current = deviceVolumeMonitor.defaultDeviceUID, current != deviceUID,
                  let device = deviceMonitor.device(for: current), isAliveCheck(device.id) else { return nil }
            return current
        }()

        var affectedApps: [AudioApp] = []
        var singleModeTapsToSwitch: [(tap: any ProcessTapControlling, fallbackUID: String)] = []
        var multiModeTapsToUpdate: [(tap: any ProcessTapControlling, remainingUIDs: [String])] = []

        // Iterate over taps instead of apps - apps list may be empty if disconnected device
        // was the system default (CoreAudio removes app from process list when output disappears)
        for tap in taps.values {
            let app = tap.app
            let mode = getDeviceSelectionMode(for: app)

            // Check if this tap uses the disconnected device
            guard tap.currentDeviceUIDs.contains(deviceUID) else { continue }
            guard !groupOutcome.handledPIDs.contains(app.id) else { continue }

            affectedApps.append(app)

            if mode == .multi && tap.currentDeviceUIDs.count > 1 {
                // Multi-device mode: remove disconnected device, keep others (clock order kept)
                let remainingUIDs = orderedForClock(tap.currentDeviceUIDs.filter { $0 != deviceUID })
                if !remainingUIDs.isEmpty {
                    multiModeTapsToUpdate.append((tap: tap, remainingUIDs: remainingUIDs))
                    // Update in-memory selection to remove disconnected device (don't persist)
                    var currentSelection = volumeState.getSelectedDeviceUIDs(for: app.id)
                    currentSelection.remove(deviceUID)
                    volumeState.setSelectedDeviceUIDs(for: app.id, to: currentSelection, identifier: nil)
                    continue
                }
                // All devices gone in multi-mode, fall through to single-device fallback
            }

            // Single-device mode (or multi-mode with no remaining devices): switch to fallback
            if let fallbackUID = displacedTargetUID ?? fallbackDevice?.uid {
                appDeviceRouting[app.id] = fallbackUID
                // Set to follow default in-memory (UI shows "System Audio")
                // Don't persist - original device preference stays in settings for reconnection
                followsDefault.insert(app.id)
                singleModeTapsToSwitch.append((tap: tap, fallbackUID: fallbackUID))
            } else {
                logger.error("No fallback device available for \(app.name)")
            }
        }

        // Execute device switches
        if !singleModeTapsToSwitch.isEmpty || !multiModeTapsToUpdate.isEmpty {
            Task {
                // Handle single-mode switches — source device is dead, skip crossfade
                for (tap, fallbackUID) in singleModeTapsToSwitch {
                    do {
                        // On the default, a group anchored there keeps the app on every member.
                        let targetUIDs = displacedTargetUID != nil ? self.followDefaultOutputUIDs(defaultUID: fallbackUID) : [fallbackUID]
                        let preferredTapSourceUID = self.preferredTapSourceDeviceUID(forOutputUIDs: targetUIDs, isFollowsDefault: true)
                        try await tap.updateDevices(to: targetUIDs, preferredTapSourceDeviceUID: preferredTapSourceUID, sourceDeviceDead: true)
                        self.applyTapOutputState(to: tap, for: tap.app.id, deviceUIDs: targetUIDs)
                        self.applyAutoEQToTap(tap)
                    } catch {
                        self.logger.error("Failed to switch \(tap.app.name) to fallback: \(error.localizedDescription)")
                    }
                }

                // Handle multi-mode updates (remove disconnected device from aggregate)
                // Source device is dead, skip crossfade
                for (tap, remainingUIDs) in multiModeTapsToUpdate {
                    do {
                        let preferredTapSourceUID = self.preferredTapSourceDeviceUID(forOutputUIDs: remainingUIDs, isFollowsDefault: self.followsDefault.contains(tap.app.id))
                        try await tap.updateDevices(to: remainingUIDs, preferredTapSourceDeviceUID: preferredTapSourceUID, sourceDeviceDead: true)
                        self.applyTapOutputState(to: tap, for: tap.app.id, deviceUIDs: remainingUIDs)
                        self.logger.debug("Removed \(deviceName) from \(tap.app.name) multi-device output")
                    } catch {
                        self.logger.error("Failed to update \(tap.app.name) devices: \(error.localizedDescription)")
                    }
                }
            }
        }

        if !affectedApps.isEmpty {
            let fallbackName = fallbackDevice?.name ?? "none"
            logger.info("\(deviceName) disconnected, \(affectedApps.count) app(s) affected")
            if settingsManager.appSettings.showDeviceDisconnectAlerts {
                showDisconnectNotification(deviceName: deviceName, fallbackName: fallbackName, affectedApps: affectedApps)
            }
        }

        // If the disconnected device was the system default, override to priority fallback
        // (unless the output group already moved the default to its new clock device).
        if wasDefaultOutput && !groupOutcome.groupKeptDefault {
            reEvaluateOutputDefault(excluding: deviceUID)
        }
    }

    /// Called when a device appears - switches pinned apps back to their preferred device
    private func handleDeviceConnected(_ deviceUID: String, name deviceName: String) {
        defer { refreshPerformanceWatchers(); evaluatePerformanceConditions() }
        defer { busSync() }
        // DeviceVolumeMonitor only learns the new device on a later main-actor turn; sync its
        // state now so taps and lanes built below don't fall back to a gain of 1.0.
        deviceVolumeMonitor.refreshOutputDeviceStates()
        // Register newly connected device in priority list
        if let device = deviceMonitor.device(for: deviceUID) {
            registerOutputDeviceInPriority(device)
        } else {
            settingsManager.ensureDeviceInPriority(deviceUID)
        }

        var affectedApps: [AudioApp] = []
        var tapsToSwitch: [any ProcessTapControlling] = []

        // Iterate over taps for consistency with handleDeviceDisconnected
        for tap in taps.values {
            let app = tap.app

            // Skip apps that are PERSISTED as following default - they don't have explicit device preferences
            // Note: in-memory followsDefault may include temporarily displaced apps, so check persisted state
            guard !settingsManager.isFollowingDefault(for: app.persistenceIdentifier) else { continue }

            // Check if this app was pinned to the reconnected device (from persisted settings)
            let persistedUID = settingsManager.getDeviceRouting(for: app.persistenceIdentifier)
            guard persistedUID == deviceUID else { continue }

            // App was pinned to this device - switch it back
            guard appDeviceRouting[app.id] != deviceUID else { continue }

            affectedApps.append(app)
            appDeviceRouting[app.id] = deviceUID
            // Remove from followsDefault since we're restoring explicit routing
            followsDefault.remove(app.id)
            tapsToSwitch.append(tap)
        }

        if !tapsToSwitch.isEmpty {
            Task {
                for tap in tapsToSwitch {
                    do {
                        let preferredTapSourceUID = self.preferredTapSourceDeviceUID(forOutputUIDs: [deviceUID], isFollowsDefault: false)
                        try await tap.switchDevice(to: deviceUID, preferredTapSourceDeviceUID: preferredTapSourceUID)
                        self.applyTapOutputState(to: tap, for: tap.app.id, deviceUIDs: [deviceUID])
                        self.applyAutoEQToTap(tap)
                    } catch {
                        self.logger.error("Failed to switch \(tap.app.name) back to \(deviceName): \(error.localizedDescription)")
                    }
                }
            }
        }

        // Second pass: restore multi-device apps that had this device in their selection
        // BetterTune (FineTune #127): decide from the live tap, not only the in-memory selection. The
        // first connect event for a Bluetooth device often fires before it accepts an aggregate; the
        // selection was already updated then, so the alive-watcher retry used to skip the restore.
        var multiModeTapsToUpdate: [any ProcessTapControlling] = []
        var needsFullApply = false
        let reconnectedIsAlive = deviceMonitor.device(for: deviceUID).map { isAliveCheck($0.id) } ?? false
        for app in apps {
            guard !settingsManager.isIgnored(app.persistenceIdentifier), !isAutoDirect(app) else { continue }
            guard settingsManager.getDeviceSelectionMode(for: app.persistenceIdentifier) == .multi else { continue }
            let tap = taps[app.id]
            guard MultiDeviceRestore.needsRestore(
                persistedSelection: settingsManager.getSelectedDeviceUIDs(for: app.persistenceIdentifier),
                liveTapDeviceUIDs: tap?.currentDeviceUIDs,
                deviceUID: deviceUID,
                isAlive: reconnectedIsAlive
            ) else { continue }
            guard let tap else {
                needsFullApply = true  // no tap yet: the regular apply path builds it
                continue
            }

            // Add the reconnected device back to in-memory selection
            var updatedUIDs = volumeState.getSelectedDeviceUIDs(for: app.id)
            if !updatedUIDs.contains(deviceUID) {
                updatedUIDs.insert(deviceUID)
                volumeState.setSelectedDeviceUIDs(for: app.id, to: updatedUIDs, identifier: app.persistenceIdentifier)
            }
            multiModeTapsToUpdate.append(tap)
        }
        if needsFullApply { applyPersistedSettings() }

        if !multiModeTapsToUpdate.isEmpty {
            Task {
                for tap in multiModeTapsToUpdate {
                    await self.updateTapForCurrentMode(for: tap.app)
                }
            }
            logger.info("\(deviceName) reconnected, restored to \(multiModeTapsToUpdate.count) multi-device app(s)")
        }

        if !affectedApps.isEmpty {
            logger.info("\(deviceName) reconnected, switched \(affectedApps.count) app(s) back")
            if settingsManager.appSettings.showDeviceDisconnectAlerts {
                showReconnectNotification(deviceName: deviceName, affectedApps: affectedApps)
            }
        }

        // Only override the default if the newly connected device IS the highest-priority
        // device (i.e., a higher-priority device just came back). If a lower-priority device
        // connects while the user is on a higher-priority device, respect the current default —
        // the user chose it. We still enter PENDING_AUTOSWITCH to guard against macOS
        // auto-switching to the new device.
        let currentDefault = deviceVolumeMonitor.defaultDeviceUID
        let outputTarget = resolveOutputTarget()
        let isNewDeviceHigherPriority: Bool = {
            if case .device(let top)? = outputTarget { return top.uid == deviceUID }
            return false
        }()

        // If this device is present but not alive, watch for it to become alive
        if let device = deviceMonitor.device(for: deviceUID),
           !isAliveCheck(device.id) {
            installAliveWatcher(deviceID: device.id, uid: deviceUID, name: deviceName)
        }

        // BetterTune: a member of the active group rejoins, or a group with auto-activate becomes
        // complete. Either way the group owns the default output, so skip the priority switch.
        let groupClaimsDevice = handleGroupDeviceConnected(deviceUID, name: deviceName, target: outputTarget)

        if groupClaimsDevice {
            // Default already points at the group's clock device.
        } else if isNewDeviceHigherPriority, deviceUID != currentDefault {
            // A higher-priority device reconnected — switch to it
            reEvaluateOutputDefault()
        } else if !isNewDeviceHigherPriority, currentDefault == deviceUID {
            // macOS already auto-switched to the lower-priority device — restore
            // what the user was on (not highest priority — they may have chosen a mid-priority device)
            restoreConfirmedDefault()
        } else if isNewDeviceHigherPriority, deviceUID == currentDefault,
                  let device = deviceMonitor.device(for: deviceUID), isAliveCheck(device.id) {
            // The default moved here before the device list knew the device, so the default-change
            // handler deferred and nothing routed the follow-default apps.
            lastConfirmedDefaultUID = deviceUID
            routeFollowsDefaultApps(to: deviceUID)
        }

        // Cancel any existing PENDING_AUTOSWITCH before entering a new one.
        if case .pendingAutoSwitch(_, let oldTask) = outputPriorityState {
            oldTask.cancel()
            outputPriorityState = .stable
        }

        // Always enter PENDING_AUTOSWITCH for the newly connected device.
        // macOS may auto-switch to it multiple times during BT firmware handshake.
        // Without this grace period, auto-switches would be treated as "genuine user change".
        let transport = deviceMonitor.device(for: deviceUID)?.id.readTransportType()
        let timeout = (transport == .bluetooth || transport == .bluetoothLE)
            ? btAutoSwitchGracePeriod
            : autoSwitchGracePeriod

        let timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard let self, !Task.isCancelled else { return }
            self.outputPriorityState = .stable
            self.logger.debug("Auto-switch grace period expired, no macOS switch detected")
        }

        lastAutoSwitchOverrideTime = nil
        outputPriorityState = .pendingAutoSwitch(
            connectedDeviceUID: deviceUID,
            timeoutTask: timeoutTask
        )
        logger.debug("Entered PENDING_AUTOSWITCH for \(deviceName) (\(timeout)s grace)")
    }

    // MARK: - Alive Watchers

    /// Installs a one-shot HAL listener for kAudioDevicePropertyDeviceIsAlive on a device
    /// that is present but not yet alive. When the device becomes alive, re-runs
    /// handleDeviceConnected so priority is re-evaluated. Self-removes after firing or timeout.
    private func installAliveWatcher(deviceID: AudioDeviceID, uid: String, name: String) {
        guard aliveWatchers[deviceID] == nil else { return }

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self, self.isAliveCheck(deviceID) else { return }
                self.logger.info("Device became alive: \(name) (\(uid)), re-evaluating priority")
                self.removeAliveWatcher(deviceID)
                self.handleDeviceConnected(uid, name: name)
            }
        }

        let status = AudioObjectAddPropertyListenerBlock(deviceID, &address, .main, block)
        guard status == noErr else {
            logger.warning("Failed to install alive watcher for \(name) (\(deviceID)): \(status)")
            return
        }

        let timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard let self, !Task.isCancelled else { return }
            self.logger.debug("Alive watcher timed out for \(name) (\(uid))")
            self.removeAliveWatcher(deviceID)
        }

        aliveWatchers[deviceID] = (uid: uid, block: block, timeout: timeoutTask)
        logger.debug("Installed alive watcher for \(name) (\(uid))")
    }

    /// Removes a one-shot alive watcher by device ID, cleaning up the HAL listener and timeout.
    private func removeAliveWatcher(_ deviceID: AudioDeviceID) {
        guard let watcher = aliveWatchers.removeValue(forKey: deviceID) else { return }
        watcher.timeout.cancel()

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectRemovePropertyListenerBlock(deviceID, &address, .main, watcher.block)
        if status != noErr && status != OSStatus(kAudioHardwareBadObjectError) {
            logger.warning("Failed to remove alive watcher for device \(deviceID): \(status)")
        }
    }

    /// Removes a one-shot alive watcher by device UID. Used during disconnect when the
    /// device is already removed from the monitor's list and device(for:) returns nil.
    private func removeAliveWatcher(forUID uid: String) {
        guard let (deviceID, _) = aliveWatchers.first(where: { $0.value.uid == uid }) else { return }
        removeAliveWatcher(deviceID)
    }

    private func showReconnectNotification(deviceName: String, affectedApps: [AudioApp]) {
        let content = UNMutableNotificationContent()
        content.title = l10n("Audio Device Reconnected")
        content.body = l10n("\"\(deviceName)\" is back. \(affectedApps.count) apps switched back.")
        content.sound = nil

        let request = UNNotificationRequest(
            identifier: "device-reconnect-\(deviceName)",
            content: content,
            trigger: nil
        )

        UNUserNotificationCenter.current().add(request) { [weak self] error in
            if let error {
                self?.logger.error("Failed to show notification: \(error.localizedDescription)")
            }
        }
    }

    private func showDisconnectNotification(deviceName: String, fallbackName: String, affectedApps: [AudioApp]) {
        let content = UNMutableNotificationContent()
        content.title = l10n("Audio Device Disconnected")
        content.body = l10n("\"\(deviceName)\" disconnected. \(affectedApps.count) apps switched to \(fallbackName)")
        content.sound = nil

        let request = UNNotificationRequest(
            identifier: "device-disconnect-\(deviceName)",
            content: content,
            trigger: nil
        )

        UNUserNotificationCenter.current().add(request) { [weak self] error in
            if let error {
                self?.logger.error("Failed to show notification: \(error.localizedDescription)")
            }
        }
    }

    /// Called when system default output device changes - switches apps that follow default
    private func handleDefaultDeviceChanged(_ newDefaultUID: String) {
        defer { busSync() }
        pendingDefaultOutputUID = nil
        // State machine: if we're waiting for macOS to auto-switch after a device connect,
        // check whether this change is the expected auto-switch or user intent.
        if case .pendingAutoSwitch(let pendingUID, let timeoutTask) = outputPriorityState {
            // Check echoes FIRST — FineTune's own changes (UI, restoreConfirmedDefault)
            // create echoes. Consuming before Case 1 ensures FineTune UI changes aren't
            // mistaken for macOS auto-switches.
            if outputEchoTracker.consume(newDefaultUID) {
                return
            }

            if newDefaultUID == pendingUID {
                // Settling heuristic: if >1s since last override, BT auto-switches have
                // settled. This is likely the user changing via System Settings — accept it.
                // BT auto-switches happen within ms; user actions take >1s.
                if let lastOverride = lastAutoSwitchOverrideTime,
                   Date().timeIntervalSince(lastOverride) > 1.0 {
                    timeoutTask.cancel()
                    outputPriorityState = .stable
                    lastConfirmedDefaultUID = newDefaultUID
                    lastAutoSwitchOverrideTime = nil
                    routeFollowsDefaultApps(to: newDefaultUID)
                    let deviceName = deviceMonitor.device(for: newDefaultUID)?.name ?? newDefaultUID
                    logger.info("Accepted user change to \(deviceName) (settled >1s)")
                    return
                }

                // Case 1: macOS auto-switched to the newly connected device — restore what
                // the user was on. Re-enter PENDING_AUTOSWITCH for further auto-switches.
                timeoutTask.cancel()
                restoreConfirmedDefault()
                lastAutoSwitchOverrideTime = Date()
                let transport = deviceMonitor.device(for: pendingUID)?.id.readTransportType()
                let timeout = (transport == .bluetooth || transport == .bluetoothLE)
                    ? btAutoSwitchGracePeriod
                    : autoSwitchGracePeriod
                let newTimeoutTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(timeout))
                    guard let self, !Task.isCancelled else { return }
                    self.outputPriorityState = .stable
                    self.lastAutoSwitchOverrideTime = nil
                    self.logger.debug("Auto-switch grace period expired after override")
                }
                outputPriorityState = .pendingAutoSwitch(
                    connectedDeviceUID: pendingUID,
                    timeoutTask: newTimeoutTask
                )
                return
            }

            // Case 3: Genuine user intent (different device, not our echo) — respect it.
            timeoutTask.cancel()
            outputPriorityState = .stable
            lastAutoSwitchOverrideTime = nil
        }

        // Suppress echo from our own priority-based override (when not in pendingAutoSwitch)
        if outputEchoTracker.consume(newDefaultUID) {
            return
        }

        // If any echo counter is pending, another override is in flight — skip interim routing
        if outputEchoTracker.hasPending {
            logger.debug("Skipping followsDefault routing — echo pending")
            return
        }

        // Check if the new default device is known and alive.
        guard let newDevice = deviceMonitor.device(for: newDefaultUID) else {
            // Device not yet in monitor's list (e.g., BT device default-changed before device-list
            // notification). Defer — the upcoming handleDeviceConnected will enforce priority.
            logger.debug("Default changed to unknown device \(newDefaultUID), deferring to device list refresh")
            return
        }

        let newDeviceIsAlive = isAliveCheck(newDevice.id)

        if !newDeviceIsAlive {
            // Dead device became default (race with disconnect) — override to priority fallback
            reEvaluateOutputDefault()
        } else {
            // Genuine change to a live device — route followsDefault apps
            lastConfirmedDefaultUID = newDefaultUID
            routeFollowsDefaultApps(to: newDefaultUID)

            let affectedApps = apps.filter { followsDefault.contains($0.id) }
            if !affectedApps.isEmpty {
                let deviceName = deviceMonitor.device(for: newDefaultUID)?.name ?? l10n("Default Output")
                logger.info("Default changed to \(deviceName), \(affectedApps.count) app(s) following")
                if settingsManager.appSettings.showDeviceDisconnectAlerts {
                    showDefaultChangedNotification(newDeviceName: deviceName, affectedApps: affectedApps)
                }
            }
        }
    }

    private func showDefaultChangedNotification(newDeviceName: String, affectedApps: [AudioApp]) {
        let content = UNMutableNotificationContent()
        content.title = l10n("Default Audio Device Changed")
        content.body = l10n("\(affectedApps.count) apps switched to \"\(newDeviceName)\"")
        content.sound = nil

        let request = UNNotificationRequest(
            identifier: "default-device-changed",
            content: content,
            trigger: nil
        )

        UNUserNotificationCenter.current().add(request) { [weak self] error in
            if let error {
                self?.logger.error("Failed to show notification: \(error.localizedDescription)")
            }
        }
    }

    /// Returns the preferred tap source device UID for stream-specific capture.
    /// Only follows-default apps use stream-specific taps (multichannel preserved, tap always
    /// valid because the app switches device when default changes). Explicitly-routed apps
    /// always use stereo mixdown (nil) — their tap never goes stale when the default changes.
    func preferredTapSourceDeviceUID(forOutputUIDs outputUIDs: [String], isFollowsDefault: Bool) -> String? {
        guard isFollowsDefault else { return nil }
        // A group's follow-default set is [clock, members…] and the clock is the macOS
        // default by construction. The default-device listener may still report the
        // previous device here (right after a group turns on), and tapping that device's
        // stream captures nothing while the app's audio leaks to the clock untapped.
        if outputUIDs.count > 1 { return outputUIDs[0] }
        guard let defaultUID = deviceVolumeMonitor.defaultDeviceUID else { return nil }
        return outputUIDs.contains(defaultUID) ? defaultUID : nil
    }

    private func cleanupStaleTaps() {
        let activePIDs = Set(tapApps.map { $0.id })
        let stalePIDs = Set(taps.keys).subtracting(activePIDs)

        // Cancel cleanup for PIDs that reappeared — but only if bundleID matches.
        // PID reuse by a different app should not rescue the old tap.

        var needsReapply = false
        for pid in activePIDs {
            if let reappearedApp = tapApps.first(where: { $0.id == pid }), let existingTap = taps[pid],
               reappearedApp.bundleID != existingTap.app.bundleID {
                // PID was reused by a different app: the old tap serves a dead process. Release it
                // now (a pending grace-period task would otherwise see the pid alive and leave it).
                logger.debug("PID \(pid) reused by different app (\(reappearedApp.bundleID ?? "nil") vs \(existingTap.app.bundleID ?? "nil")), releasing the old tap")
                pendingCleanup.removeValue(forKey: pid)?.cancel()
                taps.removeValue(forKey: pid)?.invalidate()
                appDeviceRouting.removeValue(forKey: pid)
                followsDefault.remove(pid)
                appliedPIDs.remove(pid)
                needsReapply = true
                continue
            }
            guard let task = pendingCleanup[pid] else { continue }

            pendingCleanup.removeValue(forKey: pid)
            task.cancel()
            // Don't remove from appliedPIDs — the tap is still alive and the aggregate
            // device is still running. The process just transiently stopped audio I/O
            // during a device change (kAudioProcessPropertyIsRunning flicker).
            // Device routing is already handled by routeFollowsDefaultApps (follows-default)
            // or stays put (explicit routing). Re-processing would cause an unnecessary
            // crossfade that interrupts audio.
            logger.debug("Cancelled pending cleanup for PID \(pid) - app reappeared")
        }

        // Schedule cleanup for newly stale PIDs (with grace period)
        for pid in stalePIDs {
            guard pendingCleanup[pid] == nil else { continue }  // Already pending

            pendingCleanup[pid] = Task { @MainActor in
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled else { return }

                // Double-check still stale
                let currentPIDs = Set(self.tapApps.map { $0.id })
                guard !currentPIDs.contains(pid) else {
                    self.pendingCleanup.removeValue(forKey: pid)
                    return
                }

                // Now safe to cleanup
                if let tap = self.taps.removeValue(forKey: pid) {
                    tap.invalidate()
                    self.logger.debug("Cleaned up stale tap for PID \(pid)")
                }
                self.appDeviceRouting.removeValue(forKey: pid)
                self.followsDefault.remove(pid)
                self.appliedPIDs.remove(pid)  // Allow re-initialization if app resumes
                self.pendingCleanup.removeValue(forKey: pid)
            }
        }

        // Include pending PIDs in cleanup exclusion to avoid premature state cleanup
        let pidsToKeep = activePIDs.union(Set(pendingCleanup.keys))
        appliedPIDs = appliedPIDs.intersection(pidsToKeep)
        followsDefault = followsDefault.intersection(pidsToKeep)
        volumeState.cleanup(keeping: pidsToKeep)
        if needsReapply { applyPersistedSettings() }
    }

    /// Debounced stale tap cleanup — coalesces rapid app-list changes into a single cleanup pass.
    private func scheduleStaleCleanup() {
        staleCleanupTask?.cancel()
        staleCleanupTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            self.cleanupStaleTaps()
        }
    }

    // MARK: - Tap Health Monitor

    /// Starts a periodic health check that recreates unresponsive taps.
    /// Checks every 2 seconds; after 3 consecutive misses (~6s), the tap is presumed dead.
    func startHealthMonitor() {
        guard healthMonitorTask == nil else { return }
        startIdleMonitor()
        healthMonitorTask = Task { @MainActor [weak self] in
            var consecutiveMisses: [pid_t: Int] = [:]
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self else { return }

                // Skip entirely when no taps exist — avoids unnecessary work at idle (#176)
                guard !self.taps.isEmpty else { continue }

                let now = Date()

                for (pid, tap) in self.taps {
                    // A tap paused on purpose has no callbacks; one that failed to resume is rebuilt.
                    if tap.idleNeedsRebuild {
                        self.logger.warning("Tap for PID \(pid) did not resume after idle, recreating")
                        await self.recreateTap(for: pid)
                        continue
                    }
                    guard !tap.isIdleSuspended else {
                        consecutiveMisses[pid] = 0
                        continue
                    }

                    // Skip muted apps — no callbacks while muted isn't a health signal
                    guard !tap.isMuted else { continue }

                    // Skip PIDs in recovery cooldown to prevent recreation thrashing
                    if let cooldownEnd = self.tapRecoveryCooldownUntil[pid], now < cooldownEnd {
                        continue
                    }

                    guard tap.isHealthCheckEligible(minActiveSeconds: 5.0) else { continue }

                    // Only health-check apps that are actively streaming (isRunning=true).
                    // Paused apps have no callbacks, which is normal — not a health signal.
                    let isActivelyStreaming = self.processMonitor.activeApps.contains { $0.id == pid }
                    guard isActivelyStreaming else {
                        consecutiveMisses[pid] = 0
                        continue
                    }

                    if tap.hasRecentAudioCallback(within: 3.0) {
                        consecutiveMisses[pid] = 0
                    } else {
                        let misses = (consecutiveMisses[pid] ?? 0) + 1
                        consecutiveMisses[pid] = misses

                        if misses >= 3 {
                            self.logger.warning("Tap for PID \(pid) unresponsive (\(misses) misses), recreating")
                            consecutiveMisses[pid] = 0
                            await self.recreateTap(for: pid)
                        }
                    }
                }

                // Prune entries for PIDs no longer tracked
                consecutiveMisses = consecutiveMisses.filter { self.taps[$0.key] != nil }
                self.tapRecoveryCooldownUntil = self.tapRecoveryCooldownUntil.filter { self.taps[$0.key] != nil }
            }
        }
    }

    func stopHealthMonitor() {
        healthMonitorTask?.cancel()
        healthMonitorTask = nil
        idleMonitorTask?.cancel()
        idleMonitorTask = nil
    }

    // MARK: Idle suspension (legacy engine)

    /// Once a second: legacy taps whose apps have been silent for 10 s stop their IO so the Mac
    /// can idle-sleep. The bus engine does the same in `BusController`.
    private func startIdleMonitor() {
        guard idleMonitorTask == nil else { return }
        idleMonitorTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                self.idleSweep(now: ProcessInfo.processInfo.systemUptime)
            }
        }
    }

    /// One idle pass over every legacy tap (tests call it with an explicit clock).
    func idleSweep(now: TimeInterval) {
        let enabled = settingsManager.appSettings.pauseWhenIdle
        for tap in taps.values { tap.idleTick(enabled: enabled, now: now) }
    }

    /// Call after `appSettings.pauseWhenIdle` changes. Off resumes every paused tap now.
    func idleSuspensionChanged() {
        let enabled = settingsManager.appSettings.pauseWhenIdle
        busHost?.setIdleSuspension(enabled)
        if !enabled { idleSweep(now: ProcessInfo.processInfo.systemUptime) }
    }

    /// Tears down and recreates a tap for a given PID, preserving routing and settings.
    /// Async: awaits full CoreAudio resource teardown before creating the replacement tap
    /// to prevent orphaned IO procs from accumulating (issue #176).
    private func recreateTap(for pid: pid_t) async {
        guard let oldTap = taps.removeValue(forKey: pid) else { return }
        var deviceUIDs = oldTap.currentDeviceUIDs
        await oldTap.invalidateAsync()

        // Routing may have moved during the teardown (the pid had no tap, so nothing switched it).
        if followsDefault.contains(pid), let defaultUID = deviceVolumeMonitor.defaultDeviceUID {
            deviceUIDs = followDefaultOutputUIDs(defaultUID: defaultUID)
        } else {
            deviceUIDs = deviceUIDs.filter { deviceMonitor.device(for: $0) != nil }
        }
        guard !deviceUIDs.isEmpty else {
            appliedPIDs.remove(pid)
            return
        }

        // Set cooldown to prevent thrashing
        tapRecoveryCooldownUntil[pid] = Date().addingTimeInterval(20)

        // Find the current AudioApp entry for this PID
        guard let app = tapApps.first(where: { $0.id == pid }) else {
            logger.debug("No active app for PID \(pid), skipping tap recreation")
            appliedPIDs.remove(pid)
            return
        }

        // Allow re-initialization
        appliedPIDs.remove(pid)

        // Re-route to the same device(s), preserving multi-device routing
        if deviceUIDs.count > 1 {
            ensureTapWithDevices(for: app, deviceUIDs: deviceUIDs)
            if taps[app.id] != nil {
                appDeviceRouting[app.id] = deviceUIDs[0]
            }
        } else if let deviceUID = deviceUIDs.first {
            ensureTapExists(for: app, deviceUID: deviceUID)
        }

        // Mark as applied to avoid redundant re-processing in applyPersistedSettings
        if taps[pid] != nil {
            appliedPIDs.insert(pid)
        }

        // Restore mute state
        if let muted = volumeState.loadSavedMute(for: pid, identifier: app.persistenceIdentifier), muted {
            taps[pid]?.isMuted = true
        }
    }

    /// Recreates the aggregate at the device's new rate for every tap that plays through an output
    /// device whose nominal rate changed (Bluetooth A2DP↔SCO, USB interface rate switches; FineTune
    /// #463), so each tap's IOProc re-rates to match. Falls back to a full tap recreate if the
    /// in-controller recreation throws. A rate change that lands while a tap is already being
    /// recreated queues exactly one more recreation.
    func handleOutputDeviceSampleRateChanged(uid: String, newRate: Double) async {
        let pids = SampleRateChangePlanner.affectedPIDs(
            tapDevices: taps.mapValues(\.currentDeviceUIDs),
            deviceUID: uid
        )
        guard !pids.isEmpty else { return }
        logger.info("[RATE] Output \(uid, privacy: .public) now \(newRate, format: .fixed(precision: 0)) Hz, recreating \(pids.count) affected tap(s)")
        for pid in pids {
            if rateRecreationInFlight.contains(pid) {
                rateRecreationPending.insert(pid)
                continue
            }
            rateRecreationInFlight.insert(pid)
            repeat {
                rateRecreationPending.remove(pid)
                guard let tap = taps[pid] else { break }
                do {
                    logger.info("[RATE] Recreating tap for PID \(pid)")
                    try await tap.recreateForOutputRateChange()
                } catch {
                    logger.error("[RATE] Recreate failed for PID \(pid): \(error.localizedDescription), falling back to full recreate")
                    await recreateTap(for: pid)
                }
            } while rateRecreationPending.contains(pid)
            rateRecreationInFlight.remove(pid)
        }
    }

    // MARK: - BetterTune: Output Groups

    /// Why the active group was turned off (drives the notification text).
    enum GroupDeactivationReason {
        case userTurnedOff, userChoseDevice, defaultMoved, memberLost, unavailable, deleted
    }

    var outputGroups: [OutputGroup] { settingsManager.outputGroups }

    /// The group the user turned on (may be momentarily disengaged while devices settle).
    var activeOutputGroup: OutputGroup? {
        settingsManager.activeOutputGroupID.flatMap { settingsManager.outputGroup(id: $0) }
    }

    /// True when the active group is anchored on the current macOS default output.
    var isOutputGroupEngaged: Bool {
        guard let group = activeOutputGroup,
              let clock = resolvedClockUID(for: group) else { return false }
        return clock == displayedDefaultOutputUID
    }

    /// The output BetterTune just asked macOS to make the default, until macOS reports a
    /// default change. Without it the UI kept showing the previous default (the group's
    /// clock) for a moment, so leaving a group lit the clock device row on the way.
    private(set) var pendingDefaultOutputUID: String?

    /// Default output as the UI should show it: the pending request, else what macOS reports.
    var displayedDefaultOutputUID: String? { pendingDefaultOutputUID ?? deviceVolumeMonitor.defaultDeviceUID }

    var groupMasterGain: Float {
        (settingsManager.isMasterMuted || isDuckedForTestTone) ? 0 : settingsManager.masterVolume
    }

    /// Transient silence of the group while alignment test tones play. Never persisted, so a
    /// crash mid-test cannot leave the group muted.
    private(set) var isDuckedForTestTone = false

    func setDuckedForTestTone(_ ducked: Bool) {
        guard ducked != isDuckedForTestTone else { return }
        isDuckedForTestTone = ducked
        refreshFollowDefaultVolumes()
    }

    /// Display name for a device UID: live name, else the name stored with a group member.
    func deviceDisplayName(for uid: String) -> String? {
        if let device = deviceMonitor.device(for: uid) { return device.name }
        for group in settingsManager.outputGroups {
            if let name = group.member(for: uid)?.deviceName, !name.isEmpty { return name }
        }
        return nil
    }

    func isDeviceConnected(_ uid: String) -> Bool {
        guard let device = deviceMonitor.device(for: uid) else { return false }
        return isAliveCheck(device.id)
    }

    func isBuiltInDevice(_ uid: String) -> Bool {
        deviceMonitor.device(for: uid)?.id.readTransportType() == .builtIn
    }

    func isBluetoothDevice(_ uid: String) -> Bool {
        let transport = deviceMonitor.device(for: uid)?.id.readTransportType()
        return transport == .bluetooth || transport == .bluetoothLE
    }

    func resolvedClockUID(for group: OutputGroup) -> String? {
        group.resolvedClockUID(isConnected: isDeviceConnected, isBuiltIn: isBuiltInDevice, isBluetooth: isBluetoothDevice)
    }

    func isOutputGroupAvailable(_ group: OutputGroup) -> Bool {
        group.isAvailable(isConnected: isDeviceConnected)
    }

    /// Devices a follow-default app plays on, given the macOS default output: every connected
    /// member (clock first) when the active group is anchored on that default, else the default.
    func followDefaultOutputUIDs(defaultUID: String) -> [String] {
        guard let group = activeOutputGroup else { return [defaultUID] }
        let uids = group.resolvedOutputUIDs(isConnected: isDeviceConnected, isBuiltIn: isBuiltInDevice, isBluetooth: isBluetoothDevice)
        guard uids.count > 1, uids.first == defaultUID else { return [defaultUID] }
        return uids
    }

    /// Clock-friendly order for ad-hoc multi-device sets: built-in, then wired, then Bluetooth.
    /// FineTune used UID order, which could make a Bluetooth device the clock (discussion #469).
    func orderedForClock(_ uids: [String]) -> [String] {
        func rank(_ uid: String) -> Int {
            if isBuiltInDevice(uid) { return 0 }
            if isBluetoothDevice(uid) { return 2 }
            return 1
        }
        return uids.sorted { (rank($0), $0) < (rank($1), $1) }
    }

    // MARK: Group members share one volume

    /// The engaged group's clock while member volumes are linked; nil when no group is on.
    /// Every member's hardware volume (and mute) is kept equal: moving any member, or the
    /// clock through the macOS volume keys, moves all of them. Level differences between
    /// devices are the members' trims.
    private var groupVolumeAnchorUID: String?
    /// Last group turned on this session, so the toggle shortcut re-enables it even when the
    /// group was switched through the popup or a URL.
    private(set) var lastActiveOutputGroupID: UUID?
    /// Volumes BetterTune just wrote, so their listener echoes are not taken as user moves.
    /// Entries expire: a hardware write whose listener echo is deduped never consumes its
    /// entry, and a stale one must not swallow a real external change later.
    private var pendingGroupVolumeEchoes: [String: (volume: Float, at: TimeInterval)] = [:]
    private static let groupVolumeEchoWindow: TimeInterval = 0.5
    private var isMirroringGroupVolume = false

    /// Called when a group turns on or its members change: links the members and aligns
    /// them to the clock's current volume.
    private func resetGroupVolumeBaseline() {
        pendingGroupVolumeEchoes = [:]
        guard isOutputGroupEngaged, let group = activeOutputGroup, let clock = resolvedClockUID(for: group) else {
            groupVolumeAnchorUID = nil
            return
        }
        groupVolumeAnchorUID = clock
        if let clockDevice = deviceMonitor.device(for: clock), let volume = deviceVolumeMonitor.volumes[clockDevice.id] {
            syncGroupVolume(to: volume, except: clock)
        }
        // The group's volume is hardware: keep the software master out of the way so
        // the members can reach their real maximum.
        if settingsManager.masterVolume != 1 { setMasterVolume(1) }
        if settingsManager.isMasterMuted { setMasterMuted(false) }
    }

    // MARK: Group volume is hardware volume

    private func groupClockDeviceID() -> AudioDeviceID? {
        guard isOutputGroupEngaged, let group = activeOutputGroup, let clock = resolvedClockUID(for: group) else { return nil }
        return deviceMonitor.device(for: clock)?.id
    }

    /// The group's volume: its members' shared hardware volume (read from the clock), in
    /// the clock's own units. 100 % is every member's real maximum, 0 % real silence; the
    /// software master stays at 100 % while a group is on.
    var groupVolume: Float {
        activeOutputGroup.map { groupVolume(for: $0) } ?? 1
    }

    var isGroupMuted: Bool {
        activeOutputGroup.map { isGroupMuted(for: $0) } ?? false
    }

    /// Volume backend of the group's clock, for slider ↔ value mapping.
    var groupVolumeBackend: VolumeControlTier {
        activeOutputGroup.map { groupVolumeBackend(for: $0) } ?? .hardware
    }

    /// The device whose hardware volume stands for `group`: its clock, active or not.
    private func groupVolumeDeviceID(for group: OutputGroup) -> AudioDeviceID? {
        resolvedClockUID(for: group).flatMap { deviceMonitor.device(for: $0)?.id }
    }

    /// A group's volume read live from its members' hardware, whether or not the group is on
    /// (an idle group used to show the 100 % fallback). Read from the clock like the active
    /// group; only when the clock reports nothing does another connected member stand in.
    func groupVolume(for group: OutputGroup) -> Float {
        if let id = groupVolumeDeviceID(for: group), let v = deviceVolumeMonitor.volumes[id] { return v }
        for uid in group.memberUIDs {
            if let id = deviceMonitor.device(for: uid)?.id, let v = deviceVolumeMonitor.volumes[id] { return v }
        }
        return 1
    }

    func isGroupMuted(for group: OutputGroup) -> Bool {
        groupVolumeDeviceID(for: group).flatMap { deviceVolumeMonitor.muteStates[$0] } ?? false
    }

    func groupVolumeBackend(for group: OutputGroup) -> VolumeControlTier {
        groupVolumeDeviceID(for: group).map { deviceVolumeMonitor.outputVolumeBackend(for: $0) } ?? .hardware
    }

    /// Sets every member's hardware volume to `value` (clock units).
    func setGroupVolume(_ value: Float) {
        guard let clockID = groupClockDeviceID(), let group = activeOutputGroup, let clock = resolvedClockUID(for: group) else { return }
        if groupVolumeAnchorUID == nil { groupVolumeAnchorUID = clock }
        let clamped = min(max(value, 0), 1)
        pendingGroupVolumeEchoes[clock] = (clamped, ProcessInfo.processInfo.systemUptime)
        deviceVolumeMonitor.setVolume(for: clockID, to: clamped)
        applyDeviceVolumeChange(deviceID: clockID, newVolume: deviceVolumeMonitor.volumes[clockID] ?? clamped)
        syncGroupVolume(to: clamped, except: clock)
    }

    func setGroupMuted(_ muted: Bool) {
        guard let clockID = groupClockDeviceID(), let group = activeOutputGroup, let clock = resolvedClockUID(for: group) else { return }
        if groupVolumeAnchorUID == nil { groupVolumeAnchorUID = clock }
        deviceVolumeMonitor.setMute(for: clockID, to: muted)
        mirrorGroupMuteChange(deviceUID: clock, isMuted: muted)
    }

    /// Keyboard volume step (signed `delta`) on the engaged group, in the app-slider scale the group row
    /// shows. Moves the members' hardware volume, never the software master.
    func stepGroupVolume(direction: Int, delta: Double) {
        let tier = groupVolumeBackend
        let shown = VolumeMapping.sliderToGain(VolumeMapping.sliderFraction(forSystemGain: groupVolume, tier: tier))
        let step = VolumeMapping.stepAppGain(currentGain: shown, currentMute: isGroupMuted, direction: direction, delta: delta)
        if let mute = step.mute { setGroupMuted(mute) }
        setGroupVolume(VolumeMapping.systemGain(forSliderFraction: VolumeMapping.gainToSlider(step.gain), tier: tier))
    }

    func toggleGroupMute() {
        setGroupMuted(!isGroupMuted)
    }

    private func groupMemberUIDs() -> [String] {
        guard let anchor = groupVolumeAnchorUID else { return [] }
        return followDefaultOutputUIDs(defaultUID: anchor)
    }

    private func syncGroupVolume(to volume: Float, except source: String) {
        isMirroringGroupVolume = true
        defer { isMirroringGroupVolume = false }
        for uid in groupMemberUIDs() where uid != source {
            guard let device = deviceMonitor.device(for: uid) else { continue }
            guard abs((deviceVolumeMonitor.volumes[device.id] ?? -1) - volume) > 0.0005 else { continue }
            pendingGroupVolumeEchoes[uid] = (volume, ProcessInfo.processInfo.systemUptime)
            deviceVolumeMonitor.setVolume(for: device.id, to: volume)
            applyDeviceVolumeChange(deviceID: device.id, newVolume: deviceVolumeMonitor.volumes[device.id] ?? volume)
        }
    }

    private func handleGroupVolumeChange(deviceUID: String, newVolume: Float) {
        if isMirroringGroupVolume {
            // Synchronous echo of a volume BetterTune is writing right now.
            pendingGroupVolumeEchoes[deviceUID] = nil
            return
        }
        guard isOutputGroupEngaged else { return }
        if let echo = pendingGroupVolumeEchoes.removeValue(forKey: deviceUID),
           abs(echo.volume - newVolume) < 0.02,
           ProcessInfo.processInfo.systemUptime - echo.at < Self.groupVolumeEchoWindow { return }
        if groupVolumeAnchorUID == nil, let group = activeOutputGroup { groupVolumeAnchorUID = resolvedClockUID(for: group) }
        guard groupMemberUIDs().contains(deviceUID) else { return }
        syncGroupVolume(to: newVolume, except: deviceUID)
    }

    private func mirrorGroupMuteChange(deviceUID: String, isMuted: Bool) {
        guard !isMirroringGroupVolume, isOutputGroupEngaged, groupMemberUIDs().contains(deviceUID) else { return }
        isMirroringGroupVolume = true
        defer { isMirroringGroupVolume = false }
        for uid in groupMemberUIDs() where uid != deviceUID {
            guard let device = deviceMonitor.device(for: uid) else { continue }
            if (deviceVolumeMonitor.muteStates[device.id] ?? false) != isMuted {
                deviceVolumeMonitor.setMute(for: device.id, to: isMuted)
            }
        }
    }

    /// Turns a group on: the clock becomes the macOS default and follow-default apps fan out.
    @discardableResult
    func activateOutputGroup(_ id: UUID) -> Bool {
        defer { busSync() }
        guard let group = settingsManager.outputGroup(id: id),
              isOutputGroupAvailable(group),
              let clock = resolvedClockUID(for: group),
              let clockDevice = deviceMonitor.device(for: clock) else {
            logger.warning("Output group \(id) is not available")
            return false
        }
        settingsManager.setActiveOutputGroupID(id)
        lastActiveOutputGroupID = id
        soloedDeviceUID = nil
        if deviceVolumeMonitor.defaultDeviceUID != clock {
            if deviceVolumeMonitor.setDefaultDevice(clockDevice.id) {
                outputEchoTracker.increment(clock)
                pendingDefaultOutputUID = clock
            }
        }
        lastConfirmedDefaultUID = clock
        routeFollowsDefaultApps(to: clock)
        refreshFollowDefaultVolumes()
        resetGroupVolumeBaseline()
        logger.info("Output group on: \(group.name, privacy: .public) (\(group.members.count) devices)")
        showGroupNotification(title: l10n("Output Group On"), body: l10n("Playing on \(group.members.count) devices in \"\(group.name)\""))
        return true
    }

    /// Turns the active group off; follow-default apps return to the current default only.
    func deactivateOutputGroup() {
        defer { busSync() }
        guard activeOutputGroup != nil else { return }
        clearActiveGroup(reason: .userTurnedOff)
        if let current = deviceVolumeMonitor.defaultDeviceUID {
            routeFollowsDefaultApps(to: current)
        }
        refreshFollowDefaultVolumes()
    }

    /// Popup click/Return on a group row: like picking a device, it only turns the group on.
    /// An engaged group stays on until another device is chosen.
    @discardableResult
    func selectOutputGroup(_ id: UUID) -> Bool {
        if settingsManager.activeOutputGroupID == id { return true }
        return activateOutputGroup(id)
    }

    func toggleOutputGroup(_ id: UUID) {
        if settingsManager.activeOutputGroupID == id {
            deactivateOutputGroup()
        } else {
            activateOutputGroup(id)
        }
    }

    /// State-only deactivation (no rerouting). Callers decide where apps go next.
    private func clearActiveGroup(reason: GroupDeactivationReason) {
        defer { busSync() }
        guard let group = activeOutputGroup else { return }
        settingsManager.setActiveOutputGroupID(nil)
        soloedDeviceUID = nil
        groupVolumeAnchorUID = nil
        logger.info("Output group off: \(group.name, privacy: .public) (\(String(describing: reason)))")
        switch reason {
        case .userTurnedOff, .userChoseDevice, .deleted:
            break
        case .defaultMoved:
            showGroupNotification(title: l10n("Output Group Off"), body: l10n("\"\(group.name)\" turned off because the output device changed"))
        case .memberLost, .unavailable:
            showGroupNotification(title: l10n("Output Group Off"), body: l10n("\"\(group.name)\" turned off because a device disconnected"))
        }
        // Follow-default taps lose the master gain once the group disengages.
        Task { @MainActor [weak self] in self?.refreshFollowDefaultVolumes() }
    }

    /// On launch with no group on: a group at the top of the priority order turns on.
    private func activateTopPriorityGroup() {
        guard settingsManager.activeOutputGroupID == nil,
              case .group(let group)? = resolveOutputTarget() else { return }
        activateOutputGroup(group.id)
    }

    /// On launch, re-engage the group the user left on if its devices are present.
    private func restoreActiveOutputGroup() {
        guard let id = settingsManager.activeOutputGroupID else { return }
        if let group = settingsManager.outputGroup(id: id), isOutputGroupAvailable(group),
           let clock = resolvedClockUID(for: group), let device = deviceMonitor.device(for: clock) {
            if deviceVolumeMonitor.defaultDeviceUID != clock, deviceVolumeMonitor.setDefaultDevice(device.id) {
                outputEchoTracker.increment(clock)
                pendingDefaultOutputUID = clock
            }
            lastConfirmedDefaultUID = clock
            resetGroupVolumeBaseline()
        } else {
            settingsManager.setActiveOutputGroupID(nil)
        }
    }

    /// Creates or replaces a group. If it is the active group, its devices are re-routed.
    /// Reported output latency of a device in ms (device + safety offset + stream).
    /// Tests replace it; the test host never touches the real HAL.
    @ObservationIgnored var reportedOutputLatencyMs: (AudioDeviceID) -> Double? = { deviceID in
        RuntimeEnvironment.isHostingTests ? nil : deviceID.readOutputLatencyReport()?.totalMs
    }

    /// Delays that line the connected members up by their reported latency, or nil when
    /// fewer than two members can be measured.
    func reportedAlignmentDelays(for group: OutputGroup) -> [String: Double]? {
        var latencies: [String: Double] = [:]
        for uid in group.memberUIDs {
            guard let device = deviceMonitor.device(for: uid), let ms = reportedOutputLatencyMs(device.id) else { continue }
            latencies[uid] = ms
        }
        guard latencies.count >= 2 else { return nil }
        return OutputGroup.alignmentDelays(reportedLatencyMs: latencies)
    }

    /// Sets each connected member's delay from the reported latencies (Auto align).
    /// Members that are not connected keep their delay.
    @discardableResult
    func autoAlignOutputGroup(_ id: UUID) -> Bool {
        guard var group = settingsManager.outputGroups.first(where: { $0.id == id }),
              let delays = reportedAlignmentDelays(for: group) else { return false }
        for index in group.members.indices {
            if let delay = delays[group.members[index].deviceUID] { group.members[index].delayMs = delay }
        }
        saveOutputGroup(group)
        return true
    }

    func saveOutputGroup(_ group: OutputGroup) {
        defer { syncAlertTap() }  // the "include system sounds" choice may have changed
        var group = group
        // A new group with no delays set starts aligned by what the devices report
        // (built-in speakers vs. the headphone jack differ by ~19 ms on a MacBook Air).
        let isNew = !settingsManager.outputGroups.contains { $0.id == group.id }
        if isNew, group.members.allSatisfy({ $0.delayMs == 0 }), let delays = reportedAlignmentDelays(for: group) {
            for index in group.members.indices {
                if let delay = delays[group.members[index].deviceUID] { group.members[index].delayMs = delay }
            }
        }
        // Remember member names so a disconnected device still shows its name.
        for index in group.members.indices {
            if let name = deviceMonitor.device(for: group.members[index].deviceUID)?.name {
                group.members[index].deviceName = name
            }
        }
        settingsManager.upsertOutputGroup(group)
        guard settingsManager.activeOutputGroupID == group.id else {
            refreshAllLaneSettings()
            return
        }
        if let clock = resolvedClockUID(for: group), isOutputGroupAvailable(group) {
            if deviceVolumeMonitor.defaultDeviceUID != clock, let device = deviceMonitor.device(for: clock),
               deviceVolumeMonitor.setDefaultDevice(device.id) {
                outputEchoTracker.increment(clock)
                pendingDefaultOutputUID = clock
            }
            lastConfirmedDefaultUID = clock
            routeFollowsDefaultApps(to: clock)
            // A new clock or member must join the shared hardware volume link.
            resetGroupVolumeBaseline()
        } else {
            clearActiveGroup(reason: .unavailable)
            if let current = deviceVolumeMonitor.defaultDeviceUID { routeFollowsDefaultApps(to: current) }
        }
        refreshAllLaneSettings()
    }

    func deleteOutputGroup(_ id: UUID) {
        defer { busSync() }
        let wasActive = settingsManager.activeOutputGroupID == id
        if wasActive { clearActiveGroup(reason: .deleted) }
        settingsManager.deleteOutputGroup(id: id)
        if wasActive, let current = deviceVolumeMonitor.defaultDeviceUID {
            routeFollowsDefaultApps(to: current)
        }
    }

    /// Live member edits (delay/trim/channel/polarity/mute) — cheap enough for slider drags.
    /// The engaged group's volume as a slider fraction, the axis of the balance points.
    /// nil while no group is on.
    var groupBalanceLevel: Double? {
        guard isOutputGroupEngaged, groupClockDeviceID() != nil else { return nil }
        return VolumeMapping.sliderFraction(forSystemGain: groupVolume, tier: groupVolumeBackend)
    }

    /// A member's trim at the current group volume (its flat trim when the group is off).
    func effectiveMemberTrim(groupID: UUID, deviceUID: String) -> Float {
        guard let member = settingsManager.outputGroup(id: groupID)?.member(for: deviceUID) else { return 0 }
        guard activeOutputGroup?.id == groupID, let level = groupBalanceLevel else { return member.trimDB }
        return member.effectiveTrimDB(atLevel: level)
    }

    /// Edits a member's trim: auto-keys a balance point at the current group volume while
    /// the group is on, else sets the flat trim.
    func setMemberTrim(groupID: UUID, deviceUID: String, db: Float) {
        guard var member = settingsManager.outputGroup(id: groupID)?.member(for: deviceUID) else { return }
        if activeOutputGroup?.id == groupID, let level = groupBalanceLevel {
            member.setTrim(db, atLevel: level)
        } else {
            member.trimDB = GroupMember.clampTrim(db)
        }
        updateGroupMember(groupID: groupID, member: member)
    }

    /// Number of balance points on the busiest member.
    func balancePointCount(groupID: UUID) -> Int {
        settingsManager.outputGroup(id: groupID)?.members.map(\.trimPoints.count).max() ?? 0
    }

    /// Clears every member's balance points, keeping today's effective trims as flat values.
    func resetGroupBalance(groupID: UUID) {
        guard let group = settingsManager.outputGroup(id: groupID) else { return }
        let level = activeOutputGroup?.id == groupID ? (groupBalanceLevel ?? 1) : 1
        for var m in group.members {
            m.resetTrimPoints(keepingLevel: level)
            settingsManager.updateGroupMember(groupID: groupID, member: m)
        }
        refreshAllLaneSettings()
    }

    func updateGroupMember(groupID: UUID, member: GroupMember) {
        settingsManager.updateGroupMember(groupID: groupID, member: member)
        refreshAllLaneSettings()
    }

    /// Solo one member of the active group (nil clears). Transient.
    func setSoloedDevice(_ uid: String?) {
        soloedDeviceUID = uid
        refreshAllLaneSettings()
    }

    // MARK: Master bus

    var masterVolume: Float { settingsManager.masterVolume }
    var isMasterMuted: Bool { settingsManager.isMasterMuted }
    var masterEQ: EQSettings { settingsManager.masterEQ }

    func setMasterVolume(_ volume: Float) {
        settingsManager.setMasterVolume(volume)
        refreshFollowDefaultVolumes()
    }

    func setMasterMuted(_ muted: Bool) {
        settingsManager.setMasterMuted(muted)
        refreshFollowDefaultVolumes()
    }

    func setMasterEQ(_ eq: EQSettings) {
        settingsManager.setMasterEQ(eq)
        for tap in taps.values { tap.updateMasterEQ(bypassEQ ? EQSettings(isEnabled: false) : eq) }
        busSync()
    }

    // MARK: Device EQ

    func deviceEQ(for deviceUID: String) -> EQSettings {
        settingsManager.deviceEQ(for: deviceUID)
    }

    /// The EQ a member of `groupID` applies while that group plays (off until set).
    func groupMemberEQ(groupID: UUID, deviceUID: String) -> EQSettings {
        settingsManager.outputGroup(id: groupID)?.member(for: deviceUID)?.eq ?? EQSettings(isEnabled: false)
    }

    /// Sets a member's group EQ. Single-device playback keeps the device's own EQ.
    func setGroupMemberEQ(_ eq: EQSettings, groupID: UUID, deviceUID: String) {
        guard var member = settingsManager.outputGroup(id: groupID)?.member(for: deviceUID) else { return }
        member.eq = eq
        updateGroupMember(groupID: groupID, member: member)
    }

    func setDeviceEQ(_ eq: EQSettings, for deviceUID: String) {
        settingsManager.setDeviceEQ(eq, for: deviceUID)
        for tap in taps.values where tap.currentDeviceUIDs == [deviceUID] {
            tap.updateDeviceEQ(bypassEQ ? EQSettings(isEnabled: false) : eq)
        }
        refreshLaneSettings(containing: deviceUID)
        busSync()
    }

    func setIOBufferFrames(_ frames: Int) {
        var settings = settingsManager.appSettings
        settings.ioBufferFrames = frames
        settingsManager.appSettings = settings
        for tap in taps.values { tap.setIOBufferFrames(frames) }
        // Lane aggregates pick the new size up when they are rebuilt.
        let lanePIDs = taps.filter { $0.value.currentDeviceUIDs.count > 1 }.map(\.key)
        Task { @MainActor [weak self] in
            for pid in lanePIDs { await self?.recreateTap(for: pid) }
        }
    }

    // MARK: Lane settings

    /// The group whose member settings apply to a tap playing on `deviceUIDs`: the active
    /// group for follow-default apps, else a saved group with exactly that device set.
    private func laneGroup(for pid: pid_t, deviceUIDs: [String]) -> OutputGroup? {
        if followsDefault.contains(pid), isOutputGroupEngaged, let active = activeOutputGroup {
            return active
        }
        let set = Set(deviceUIDs)
        return settingsManager.outputGroups.first { Set($0.memberUIDs.filter(isDeviceConnected)) == set }
    }

    /// `group` names the group explicitly (test tones); without it the group is inferred from
    /// the tap, which is ambiguous when saved groups share a device set.
    func laneSettingsMap(for pid: pid_t, deviceUIDs: [String], group explicit: OutputGroup? = nil) -> [String: LaneSettings] {
        let group = explicit.flatMap { given in settingsManager.outputGroup(id: given.id) ?? given }
            ?? laneGroup(for: pid, deviceUIDs: deviceUIDs)
        let isActiveGroup = group != nil && group?.id == settingsManager.activeOutputGroupID
        let appVolume = volumeState.getVolume(for: pid)
        let master: Float = (followsDefault.contains(pid) && isActiveGroup) ? groupMasterGain : 1
        let bypass = bypassEQ
        let loudnessOn = settingsManager.appSettings.loudnessCompensationEnabled && !bypassLoudness
        var map: [String: LaneSettings] = [:]
        for uid in deviceUIDs {
            let member = group?.member(for: uid)
            var lane = LaneSettings()
            lane.delayMs = member?.delayMs ?? 0
            lane.channelMode = member?.channelMode ?? .stereo
            lane.invertPolarity = member?.invertPolarity ?? false
            var gain = member?.trimGain(atLevel: isActiveGroup ? groupBalanceLevel : nil) ?? 1
            if member?.isMuted == true { gain = 0 }
            if isActiveGroup, let solo = soloedDeviceUID, deviceUIDs.contains(solo), solo != uid { gain = 0 }
            var deviceVolume: Float = 1
            if let device = deviceMonitor.device(for: uid) {
                deviceVolume = deviceVolumeMonitor.volumes[device.id] ?? 1
                if outputVolumeBackend(for: device.id) == .software {
                    gain *= deviceVolumeMonitor.outputProcessingGain(for: device.id)
                }
            }
            lane.gain = gain
            lane.deviceEQ = bypass ? EQSettings(isEnabled: false) : (isActiveGroup ? member?.eq : nil) ?? settingsManager.deviceEQ(for: uid)
            lane.autoEQProfile = bypass ? nil : autoEQProfileForActivation(deviceUID: uid)
            lane.autoEQPreampEnabled = settingsManager.autoEQPreampEnabled
            lane.loudnessCompensationEnabled = loudnessOn
            lane.loudnessVolume = deviceVolume * appVolume * master
            map[uid] = lane
        }
        return map
    }

    /// Pushes lane settings for an upcoming device set before the switch starts, so new lanes
    /// begin with the right delay instead of correcting mid-crossfade.
    func prepareLanes(_ tap: any ProcessTapControlling, deviceUIDs: [String], pid: pid_t? = nil) {
        guard deviceUIDs.count > 1 else { return }
        tap.updateLaneSettings(laneSettingsMap(for: pid ?? tap.app.id, deviceUIDs: deviceUIDs))
    }

    func refreshAllLaneSettings() {
        defer { busSync() }
        for (pid, tap) in taps where tap.currentDeviceUIDs.count > 1 {
            tap.updateLaneSettings(laneSettingsMap(for: pid, deviceUIDs: tap.currentDeviceUIDs))
        }
    }

    private func refreshLaneSettings(containing deviceUID: String) {
        defer { busSync() }
        for (pid, tap) in taps where tap.currentDeviceUIDs.count > 1 && tap.currentDeviceUIDs.contains(deviceUID) {
            tap.updateLaneSettings(laneSettingsMap(for: pid, deviceUIDs: tap.currentDeviceUIDs))
        }
    }

    /// AutoEQ for lanes: apply what is cached now, then resolve and re-apply if needed.
    private func refreshLaneAutoEQ(for deviceUID: String) {
        refreshLaneSettings(containing: deviceUID)
        guard let selection = settingsManager.getAutoEQSelection(for: deviceUID), selection.isEnabled,
              autoEQProfileManager.profile(for: selection.profileID) == nil else { return }
        Task { @MainActor [weak self] in
            guard let self, await self.autoEQProfileManager.resolveProfile(for: selection.profileID) != nil else { return }
            self.refreshLaneSettings(containing: deviceUID)
        }
    }

    /// Re-applies volume (master gain) and lane levels to follow-default taps.
    func refreshFollowDefaultVolumes() {
        defer { busSync() }
        for (pid, tap) in taps where followsDefault.contains(pid) {
            tap.volume = effectiveVolume(for: pid, deviceUIDs: tap.currentDeviceUIDs)
            if tap.currentDeviceUIDs.count > 1 {
                tap.updateLaneSettings(laneSettingsMap(for: pid, deviceUIDs: tap.currentDeviceUIDs))
            }
        }
    }

    // MARK: Device events

    /// Result of the group's own disconnect handling.
    private struct GroupDisconnectOutcome {
        var handledPIDs: Set<pid_t> = []
        /// The group stayed on and moved the default to its (possibly new) clock.
        var groupKeptDefault = false
    }

    private func handleGroupMemberDisconnected(_ deviceUID: String, name deviceName: String, wasDefaultOutput: Bool) -> GroupDisconnectOutcome {
        guard let group = activeOutputGroup, group.memberUIDs.contains(deviceUID) else { return GroupDisconnectOutcome() }

        var outcome = GroupDisconnectOutcome()
        outcome.handledPIDs = Set(taps.filter { followsDefault.contains($0.key) && $0.value.currentDeviceUIDs.count > 1 }.map(\.key))

        let stillConnected: (String) -> Bool = { [weak self] uid in uid != deviceUID && (self?.isDeviceConnected(uid) ?? false) }
        // A required member leaving always turns the group off (it is no longer available).
        // The policy only decides what happens when an optional member leaves.
        let lostRequired = group.member(for: deviceUID)?.isRequired != false || group.onMemberLoss == .deactivate
        let newClock = group.resolvedClockUID(isConnected: stillConnected, isBuiltIn: isBuiltInDevice, isBluetooth: isBluetoothDevice)

        if lostRequired || newClock == nil {
            clearActiveGroup(reason: .memberLost)
            if wasDefaultOutput {
                // reEvaluateOutputDefault (caller) picks the fallback and moves these taps.
            } else if let current = deviceVolumeMonitor.defaultDeviceUID {
                routeFollowsDefaultApps(to: current, sourceDeviceDead: true)
            }
            return outcome
        }

        guard let clock = newClock else { return outcome }
        if deviceVolumeMonitor.defaultDeviceUID != clock, let device = deviceMonitor.device(for: clock),
           deviceVolumeMonitor.setDefaultDevice(device.id) {
            outputEchoTracker.increment(clock)
            pendingDefaultOutputUID = clock
        }
        lastConfirmedDefaultUID = clock
        routeFollowsDefaultApps(to: clock, sourceDeviceDead: true)
        resetGroupVolumeBaseline()
        outcome.groupKeptDefault = true
        if soloedDeviceUID == deviceUID { soloedDeviceUID = nil }
        showGroupNotification(title: l10n("Output Group"), body: l10n("\"\(deviceName)\" left \"\(group.name)\". Still playing on the other devices."))
        return outcome
    }

    /// Returns true when an output group took ownership of the default output.
    private func handleGroupDeviceConnected(_ deviceUID: String, name deviceName: String, target: OutputTarget?) -> Bool {
        if let group = activeOutputGroup {
            guard group.memberUIDs.contains(deviceUID), let clock = resolvedClockUID(for: group) else { return false }
            if deviceVolumeMonitor.defaultDeviceUID != clock, let device = deviceMonitor.device(for: clock),
               deviceVolumeMonitor.setDefaultDevice(device.id) {
                outputEchoTracker.increment(clock)
                pendingDefaultOutputUID = clock
            }
            lastConfirmedDefaultUID = clock
            routeFollowsDefaultApps(to: clock)
            resetGroupVolumeBaseline()
            showGroupNotification(title: l10n("Output Group"), body: l10n("\"\(deviceName)\" joined \"\(group.name)\""))
            return true
        }
        // Priority order decides: when the top entry is a group that the new device completes,
        // it turns on (S1: plug in → both play). A group with auto-activate off is skipped.
        guard case .group(let candidate)? = target, candidate.memberUIDs.contains(deviceUID) else { return false }
        return activateOutputGroup(candidate.id)
    }

    private func showGroupNotification(title: String, body: String) {
        guard settingsManager.appSettings.showDeviceDisconnectAlerts else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = nil
        let request = UNNotificationRequest(identifier: "output-group", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { [weak self] error in
            if let error { self?.logger.error("Failed to show notification: \(error.localizedDescription)") }
        }
    }

    // MARK: - Input Device Lock

    /// Handles changes to the default input device.
    /// Uses state machine to distinguish auto-switch (from device connection) vs user action.
    private func handleDefaultInputDeviceChanged(_ newDefaultInputUID: String) {
        // State machine: if we're waiting for macOS to auto-switch after input device connect,
        // check whether this change is the expected auto-switch or user intent.
        if case .pendingAutoSwitch(let pendingUID, let timeoutTask) = inputPriorityState {
            if newDefaultInputUID == pendingUID, settingsManager.appSettings.lockInputDevice {
                // Case 1: macOS auto-switched to the newly connected device — restore locked device.
                // Re-enter PENDING_AUTOSWITCH because macOS may auto-switch multiple times.
                timeoutTask.cancel()
                restoreLockedInputDevice()
                let transport = deviceMonitor.inputDevice(for: pendingUID)?.id.readTransportType()
                let timeout = (transport == .bluetooth || transport == .bluetoothLE)
                    ? btAutoSwitchGracePeriod
                    : autoSwitchGracePeriod
                let newTimeoutTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(timeout))
                    guard let self, !Task.isCancelled else { return }
                    self.inputPriorityState = .stable
                    self.logger.debug("Input auto-switch grace period expired after override")
                }
                inputPriorityState = .pendingAutoSwitch(
                    connectedDeviceUID: pendingUID,
                    timeoutTask: newTimeoutTask
                )
                return
            }
            // Case 2: Our own echo from the override. Consume without disrupting state machine.
            if inputEchoTracker.consume(newDefaultInputUID) {
                return
            }
            // Case 3: Genuine user intent — respect it.
            timeoutTask.cancel()
            inputPriorityState = .stable
        }

        // Suppress echo from our own input device override (when not in pendingAutoSwitch)
        if inputEchoTracker.consume(newDefaultInputUID) {
            return
        }

        // If any input echo counter is pending, skip routing
        if inputEchoTracker.hasPending {
            logger.debug("Skipping input routing — echo pending")
            return
        }

        // If lock is disabled, let system control input freely
        guard settingsManager.appSettings.lockInputDevice else { return }

        // Restore the locked device — any change outside FineTune's UI is either
        // macOS auto-switch or System Settings, and the lock should hold either way.
        // Users change the lock via FineTune's UI (setLockedInputDevice).
        guard let lockedUID = settingsManager.lockedInputDeviceUID else { return }
        if newDefaultInputUID != lockedUID {
            restoreLockedInputDevice()
        }
    }

    /// Restores the locked input device, or falls back to built-in mic if unavailable.
    private func restoreLockedInputDevice() {
        guard let lockedUID = settingsManager.lockedInputDeviceUID,
              let lockedDevice = deviceMonitor.inputDevice(for: lockedUID) else {
            // No locked device or it's unavailable - fall back to built-in
            lockToBuiltInMicrophone()
            return
        }

        // Don't restore if already on the locked device
        guard deviceVolumeMonitor.defaultInputDeviceUID != lockedUID else { return }

        logger.info("Restoring locked input device: \(lockedDevice.name)")
        if deviceVolumeMonitor.setDefaultInputDevice(lockedDevice.id) {
            inputEchoTracker.increment(lockedDevice.uid)
        }
    }

    /// Locks the input device to the built-in microphone.
    /// This is a fallback — does NOT update preferredInputDeviceUID.
    private func lockToBuiltInMicrophone() {
        guard let builtInMic = deviceMonitor.inputDevices.first(where: {
            $0.id.readTransportType() == .builtIn
        }) else {
            logger.warning("No built-in microphone found")
            return
        }

        applyInputDeviceLock(builtInMic)
    }

    /// Applies input device lock without changing the user's preferred device.
    /// Used for fallback scenarios (disconnect, built-in mic recovery).
    private func applyInputDeviceLock(_ device: AudioDevice) {
        logger.info("Locking input device to: \(device.name)")
        settingsManager.setLockedInputDeviceUID(device.uid)
        if deviceVolumeMonitor.setDefaultInputDevice(device.id) {
            inputEchoTracker.increment(device.uid)
        }
    }

    /// Called when the user toggles lockInputDevice ON in settings.
    /// Captures the current default input device as the locked and preferred device.
    func handleInputLockEnabled() {
        guard let currentUID = deviceVolumeMonitor.defaultInputDeviceUID,
              let device = deviceMonitor.inputDevice(for: currentUID) else {
            return
        }
        logger.info("Input lock enabled, locking to current default: \(device.name)")
        settingsManager.setLockedInputDeviceUID(device.uid)
        settingsManager.setPreferredInputDeviceUID(device.uid)
    }

    /// Called when user explicitly selects an input device (via FineTune UI).
    /// Persists the choice and applies the change.
    func setLockedInputDevice(_ device: AudioDevice) {
        logger.info("User locked input device to: \(device.name)")

        // Persist the choice — both current lock and preferred (user intent)
        settingsManager.setLockedInputDeviceUID(device.uid)
        settingsManager.setPreferredInputDeviceUID(device.uid)

        // Apply the change
        if deviceVolumeMonitor.setDefaultInputDevice(device.id) {
            inputEchoTracker.increment(device.uid)
        }
    }

    /// Called when an input device connects — restores locked/preferred device and guards against auto-switch.
    private func handleInputDeviceConnected(_ deviceUID: String, name deviceName: String) {
        guard settingsManager.appSettings.lockInputDevice else { return }

        // If the reconnected device is the user's preferred device, restore the lock to it
        if let preferredUID = settingsManager.preferredInputDeviceUID,
           deviceUID == preferredUID,
           settingsManager.lockedInputDeviceUID != preferredUID,
           let device = deviceMonitor.inputDevice(for: deviceUID) {
            logger.info("Preferred input device reconnected: \(deviceName), restoring lock")
            settingsManager.setLockedInputDeviceUID(device.uid)
        }

        // Restore the user's locked device (not priority-based — lock overrides priority)
        restoreLockedInputDevice()

        // Cancel any existing PENDING_AUTOSWITCH before entering a new one
        if case .pendingAutoSwitch(_, let oldTask) = inputPriorityState {
            oldTask.cancel()
        }

        // Always enter PENDING_AUTOSWITCH — macOS may auto-switch to the newly connected
        // device multiple times during BT handshake, even if we just restored the lock.
        let transport = deviceMonitor.inputDevice(for: deviceUID)?.id.readTransportType()
        let timeout = (transport == .bluetooth || transport == .bluetoothLE)
            ? btAutoSwitchGracePeriod
            : autoSwitchGracePeriod

        let timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard let self, !Task.isCancelled else { return }
            self.inputPriorityState = .stable
            self.logger.debug("Input auto-switch grace period expired, no macOS switch detected")
        }

        inputPriorityState = .pendingAutoSwitch(
            connectedDeviceUID: deviceUID,
            timeoutTask: timeoutTask
        )
    }

    /// Handles input device disconnect — uses priority fallback, then built-in mic.
    private func handleInputDeviceDisconnected(_ deviceUID: String) {
        // If we were waiting for macOS to auto-switch to this device, cancel — it's gone
        if case .pendingAutoSwitch(let uid, let task) = inputPriorityState, uid == deviceUID {
            task.cancel()
            inputPriorityState = .stable
        }

        // Snapshot before async callbacks can update it
        let wasDefaultInput = deviceUID == deviceVolumeMonitor.defaultInputDeviceUID

        let priorityFallback = Self.resolveHighestPriority(
            priorityOrder: settingsManager.inputDevicePriorityOrder,
            connectedDevices: inputDevices,
            excluding: deviceUID,
            isAlive: isAliveCheck,
            isEligible: { [settingsManager] in !settingsManager.isInputDeviceHidden($0.uid) }
        )

        // If the disconnected device was the default input, override to priority fallback
        // With the lock off, macOS picks the new default input itself.
        if wasDefaultInput && settingsManager.appSettings.lockInputDevice {
            reEvaluateInputDefault(excluding: deviceUID)
        }

        // If the locked device disconnected, update the lock to the fallback (or built-in mic)
        guard settingsManager.appSettings.lockInputDevice,
              settingsManager.lockedInputDeviceUID == deviceUID else { return }

        if let fallbackDevice = priorityFallback {
            logger.info("Locked input device disconnected, falling back to priority: \(fallbackDevice.name)")
            if wasDefaultInput {
                // Default already switched above, just update the lock setting
                settingsManager.setLockedInputDeviceUID(fallbackDevice.uid)
            } else {
                applyInputDeviceLock(fallbackDevice)
            }
        } else {
            logger.info("Locked input device disconnected, falling back to built-in mic")
            lockToBuiltInMicrophone()
        }
    }
}

// MARK: - BetterTune: Performance safety

/// BetterTune must never add latency or interfere with instrument, DAW or call audio (PS-3..PS-5).
/// Two mechanisms keep taps away from such audio: the default direct list, and performance mode,
/// which (as configured in Settings) releases input apps and protected devices and bypasses DSP.
extension AudioEngine {
    // MARK: Tap eligibility

    /// True when BetterTune may create a tap for `app` right now.
    fileprivate func canTap(_ app: AudioApp) -> Bool {
        !settingsManager.isIgnored(app.persistenceIdentifier) && !isAutoDirect(app) && legacyTapsAllowed(for: app.id)
    }

    // MARK: Direct list (PS-3)

    /// Ignores every running app that matches a default direct rule and is not opted out. The
    /// app's settings stay in place so un-ignoring restores them.
    fileprivate func autoIgnoreDirectApps() {
        for app in apps where appListCoordinator.autoIgnoreIfDirect(app, performanceActive: performanceState.isActive) {
            releaseTap(forPID: app.id)
        }
    }

    /// Apps on the direct list (hidden from taps), sorted by name.
    var directAppInfos: [IgnoredAppInfo] {
        settingsManager.getIgnoredAppInfo().sorted {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
    }

    /// True when a default rule covers this app (UI marks these "Default").
    func isDefaultDirectApp(identifier: String) -> Bool {
        appListCoordinator.directRules.matches(bundleID: identifier)
    }

    /// Removes the app's tap and per-PID routing so its audio returns to the natural path.
    fileprivate func releaseTap(forPID pid: pid_t) {
        if let tap = taps.removeValue(forKey: pid) {
            tap.invalidate()
        }
        appDeviceRouting.removeValue(forKey: pid)
        followsDefault.remove(pid)
        appliedPIDs.remove(pid)
    }

    // MARK: Input apps in performance mode (PS-4)

    fileprivate var inputActivity: (any AudioInputActivityProviding)? {
        processMonitor as? any AudioInputActivityProviding
    }

    /// True when any process of `app` is capturing input.
    func isUsingInput(_ app: AudioApp) -> Bool {
        app.id != ownProcessID && (inputActivity?.inputRunningPIDs.contains(app.id) ?? false)
    }

    /// True while `app` is held direct because it captures input (or stopped less than the
    /// re-tap delay ago). Drives UI badges.
    func isAutoDirect(_ app: AudioApp) -> Bool {
        AutoDirectPolicy.isHeldDirect(
            performanceActive: inputAppsDirectNow,
            pid: app.id,
            ownPID: ownProcessID,
            inputPIDs: inputActivity?.inputRunningPIDs ?? [],
            debouncingPIDs: Set(autoDirectRetapTasks.keys),
            sendToGroups: settingsManager.sendsToGroupsWhileInput(app.persistenceIdentifier)
        )
    }

    /// True when the app's panel offers "Send to groups while using input": it is held direct
    /// for input right now, or a built-in direct rule covers it.
    func offersSendToGroupsOverride(_ app: AudioApp) -> Bool {
        app.id != ownProcessID
            && (isUsingInput(app) || sendsToGroupsWhileInput(app)
                || appListCoordinator.directRules.matches(bundleID: app.bundleID))
    }

    func sendsToGroupsWhileInput(_ app: AudioApp) -> Bool {
        settingsManager.sendsToGroupsWhileInput(app.persistenceIdentifier)
    }

    /// Per-app exception for performance mode. On: the app is tapped and routed like any other, even
    /// while it records input in performance mode (or a built-in rule matches). Off: it goes direct
    /// again while it uses input in performance mode.
    /// Only this app's tap changes; other apps' taps are left running.
    func setSendsToGroupsWhileInput(_ on: Bool, for app: AudioApp) {
        guard sendsToGroupsWhileInput(app) != on else { return }
        defer { busSync() }
        settingsManager.setSendsToGroupsWhileInput(app.persistenceIdentifier, on)
        if on {
            autoDirectRetapTasks.removeValue(forKey: app.id)?.cancel()
            if settingsManager.isIgnored(app.persistenceIdentifier),
               appListCoordinator.directRules.matches(bundleID: app.bundleID) {
                appListCoordinator.clearIgnore(app.persistenceIdentifier)
            }
            applyPersistedSettings()  // creates only the missing tap
        } else if isAutoDirect(app) {
            releaseTap(forPID: app.id)
        }
    }

    /// Input started: drop the tap immediately. Input stopped: tap again after a short debounce.
    fileprivate func handleInputActivityChanged(_ pids: Set<pid_t>) {
        defer { busSync() }
        let change = AutoDirectPolicy.diff(old: lastInputPIDs, new: pids)
        lastInputPIDs = pids
        guard inputAppsDirectNow else { return }

        for pid in change.started where pid != ownProcessID {
            autoDirectRetapTasks.removeValue(forKey: pid)?.cancel()
            // The per-app override keeps this app tapped while it records.
            if let app = apps.first(where: { $0.id == pid }), !isAutoDirect(app) { continue }
            if taps[pid] != nil {
                logger.info("PID \(pid) started capturing input, releasing its tap")
            }
            releaseTap(forPID: pid)
        }
        for pid in change.stopped where pid != ownProcessID {
            scheduleAutoDirectRetap(for: pid)
        }
    }

    private func scheduleAutoDirectRetap(for pid: pid_t) {
        autoDirectRetapTasks[pid]?.cancel()
        autoDirectRetapTasks[pid] = scheduler.schedule(after: autoDirectRetapDelay) { [weak self] in
            guard let self else { return }
            self.autoDirectRetapTasks.removeValue(forKey: pid)
            self.applyPersistedSettings()
        }
    }

    // MARK: Performance mode (PS-5)

    var isPerformanceModeActive: Bool { performanceState.isActive }

    /// True when the user (not an auto condition) turned performance mode on.
    var isPerformanceModeManual: Bool { performanceState.manual }

    /// Manual switch. Auto conditions can keep performance mode active after it is turned off here.
    func setPerformanceMode(_ enabled: Bool) {
        guard performanceState.manual != enabled else { return }
        var next = performanceState
        next.manual = enabled
        applyPerformanceState(next)
    }

    func togglePerformanceMode() {
        // An auto condition (DAW running, device in use) holds the mode on: a click must not latch
        // manual, which would keep it on after the condition clears.
        if performanceState.isActive, !performanceState.manual { return }
        setPerformanceMode(!performanceState.manual)
    }

    /// Call after the auto-condition lists in `appSettings` change.
    func performanceSettingsChanged() {
        refreshPerformanceWatchers()
        evaluatePerformanceConditions(applyExitImmediately: true)
    }

    fileprivate func startPerformanceSafety() {
        performanceSource.start()
        refreshPerformanceWatchers()
        evaluatePerformanceConditions(applyExitImmediately: true)
    }

    fileprivate func stopPerformanceSafety() {
        performanceExitTask?.cancel()
        performanceExitTask = nil
        autoDirectRetapTasks.values.forEach { $0.cancel() }
        autoDirectRetapTasks.removeAll()
        performanceSource.stop()
    }

    /// Watches running state of the configured devices that are currently present.
    fileprivate func refreshPerformanceWatchers() {
        let ids = Set(settingsManager.appSettings.performanceModeAutoDeviceUIDs.compactMap {
            deviceMonitor.device(for: $0)?.id
        })
        performanceSource.watch(deviceIDs: ids)
    }

    /// Recomputes the auto conditions. Entering is immediate; leaving waits `performanceExitDelay`
    /// of continuous quiet so a DAW restarting its audio engine does not flap taps on and off.
    fileprivate func evaluatePerformanceConditions(applyExitImmediately: Bool = false) {
        let configured = settingsManager.appSettings
        let devices = PerformanceModeState.externallyUsedDevices(
            configured: configured.performanceModeAutoDeviceUIDs,
            isRunningSomewhere: { [performanceSource, deviceMonitor] uid in
                deviceMonitor.device(for: uid).map {
                    performanceSource.externalClientRunning(deviceID: $0.id, bundleIDs: Set(configured.performanceModeAutoBundleIDs))
                } ?? false
            },
            // The per-process check already ignores BetterTune and plain output apps, so own
            // taps no longer hide the device (and protected devices no longer latch it on).
            usedByOwnTaps: []
        )
        let bundles = PerformanceModeState.runningConfiguredBundles(
            configured: configured.performanceModeAutoBundleIDs,
            running: configured.performanceModeAutoBundleIDs.isEmpty ? [] : performanceSource.runningBundleIDs()
        )

        var next = performanceState
        next.autoDeviceUIDs = devices
        next.autoBundleIDs = bundles

        let autoJustCleared = performanceState.hasAutoCondition && !next.hasAutoCondition
        if autoJustCleared, !performanceState.manual, !applyExitImmediately {
            guard performanceExitTask == nil else { return }
            performanceExitTask = scheduler.schedule(after: performanceExitDelay) { [weak self] in
                guard let self else { return }
                self.performanceExitTask = nil
                self.evaluatePerformanceConditions(applyExitImmediately: true)
            }
            return
        }
        performanceExitTask?.cancel()
        performanceExitTask = nil
        applyPerformanceState(next)
    }

    private func applyPerformanceState(_ next: PerformanceModeState) {
        let previous = performanceState
        guard next != previous else { return }
        performanceState = next
        directMeterSweep()  // performance mode promises untouched apps: meters go away at once
        switch PerformanceModeState.transition(from: previous, to: next) {
        case .entered: enterPerformanceMode()
        case .exited: exitPerformanceMode()
        case nil: break
        }
    }

    /// Performance mode keeps playback: only input apps and protected devices lose their taps,
    /// and tonal/heavy DSP is bypassed on the rest.
    private func enterPerformanceMode() {
        logger.info("Performance mode on")
        lastInputPIDs = inputActivity?.inputRunningPIDs ?? []
        let protectedUIDs = performanceProtectedUIDs
        for (pid, tap) in taps where isAutoDirect(tap.app) || !protectedUIDs.isDisjoint(with: tap.currentDeviceUIDs) {
            releaseTap(forPID: pid)
        }
        reapplyDSPForPerformance()
        busSync()
        notifyPerformanceMode(entered: true)
    }

    /// Restores DSP exactly and re-applies settings so released apps are tapped again.
    private func exitPerformanceMode() {
        logger.info("Performance mode off")
        autoDirectRetapTasks.values.forEach { $0.cancel() }
        autoDirectRetapTasks.removeAll()
        reapplyDSPForPerformance()
        applyPersistedSettings()
        busSync()
        notifyPerformanceMode(entered: false)
    }

    /// Pushes the effective (bypassed or stored) tonal DSP to every live tap.
    private func reapplyDSPForPerformance() {
        let bypass = bypassEQ
        let off = EQSettings(isEnabled: false)
        var leveler = LoudnessEqualizerSettings()
        leveler.enabled = settingsManager.appSettings.loudnessEqualizationEnabled && !bypassLoudness
        let loudness = settingsManager.appSettings.loudnessCompensationEnabled && !bypassLoudness
        for (pid, tap) in taps {
            tap.updateEQSettings(bypass ? off : settingsManager.getEQSettings(for: tap.app.persistenceIdentifier))
            tap.updateMasterEQ(bypass ? off : settingsManager.masterEQ)
            let uids = tap.currentDeviceUIDs
            if uids.count > 1 {
                tap.updateLaneSettings(laneSettingsMap(for: pid, deviceUIDs: uids))
            } else if let uid = uids.first {
                tap.updateDeviceEQ(bypass ? off : settingsManager.deviceEQ(for: uid))
            }
            tap.updateLoudnessCompensation(volume: effectiveLoudnessVolume(for: tap), enabled: loudness)
            tap.updateLoudnessEqualization(leveler)
            applyAutoEQToTap(tap)
        }
    }

    /// Devices that performance mode keeps clear of every tap and aggregate: the configured
    /// instrument interfaces (and any currently seen in use elsewhere). Empty when inactive.
    var performanceProtectedUIDs: Set<String> {
        guard performanceState.isActive else { return [] }
        return Set(settingsManager.appSettings.performanceModeAutoDeviceUIDs).union(performanceState.autoDeviceUIDs)
    }

    /// Input apps are held direct only while performance mode is active and that choice is on.
    var inputAppsDirectNow: Bool {
        performanceState.isActive && settingsManager.appSettings.performanceDirectInputApps
    }

    /// EQ, AutoEQ and Audio Unit effects are bypassed while performance mode is active and that choice is on.
    var bypassEQ: Bool {
        performanceState.isActive && settingsManager.appSettings.performanceBypassEffects
    }

    /// Loudness compensation and the leveler are bypassed while performance mode is active and that choice is on.
    var bypassLoudness: Bool {
        performanceState.isActive && settingsManager.appSettings.performanceBypassLoudness
    }

    /// Call after one of the performance-mode behaviour switches changes. While performance mode is
    /// active it re-applies the choices live: input apps lose or regain their tap, DSP is bypassed
    /// or restored. Other apps' taps keep running.
    func performanceBehaviorChanged() {
        guard performanceState.isActive else { return }
        defer { busSync() }
        autoDirectRetapTasks.values.forEach { $0.cancel() }
        autoDirectRetapTasks.removeAll()
        lastInputPIDs = inputActivity?.inputRunningPIDs ?? []
        for (pid, tap) in taps where isAutoDirect(tap.app) {
            releaseTap(forPID: pid)
        }
        reapplyDSPForPerformance()
        applyPersistedSettings()  // creates only the taps that are missing
    }

    /// What performance mode does right now, from the user's three choices.
    private var performanceSummary: String {
        let c = settingsManager.appSettings
        var parts: [String] = []
        if c.performanceDirectInputApps { parts.append(l10n("Input apps play directly.")) }
        if c.performanceBypassEffects { parts.append(l10n("EQ and effects are off.")) }
        if c.performanceBypassLoudness { parts.append(l10n("Loudness and leveler are off.")) }
        return parts.isEmpty ? l10n("Processing is unchanged except for protected devices.") : parts.joined(separator: " ")
    }

    private func notifyPerformanceMode(entered: Bool) {
        guard settingsManager.appSettings.showDeviceDisconnectAlerts else { return }
        let title = entered ? l10n("Performance Mode On") : l10n("Performance Mode Off")
        let body: String
        if !entered {
            body = l10n("Normal processing is back on.")
        } else if performanceState.manual {
            body = performanceSummary
        } else if let uid = performanceState.autoDeviceUIDs.sorted().first {
            let name = deviceMonitor.device(for: uid)?.name ?? uid
            body = l10n("\"\(name)\" is in use by another app.") + " " + performanceSummary
        } else if let bundleID = performanceState.autoBundleIDs.sorted().first {
            let name = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.localizedName ?? bundleID
            body = l10n("\(name) is running.") + " " + performanceSummary
        } else {
            body = performanceSummary
        }
        if let performanceNotifier {
            performanceNotifier(title, body)
            return
        }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = nil
        let request = UNNotificationRequest(identifier: "performance-mode", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { [logger] error in
            if let error {
                logger.error("Failed to show notification: \(error.localizedDescription)")
            }
        }
    }
}

// MARK: - URLHandlerEngine Conformance

extension AudioEngine: URLHandlerEngine {}

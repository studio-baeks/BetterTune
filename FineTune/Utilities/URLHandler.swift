// FineTune/Utilities/URLHandler.swift
import Foundation
import os

/// Protocol for the AudioEngine surface that URLHandler depends on.
/// Extracted for testability (allows mock injection).
@MainActor
protocol URLHandlerEngine {
    var apps: [AudioApp] { get }
    var settingsManager: SettingsManager { get }
    func setVolume(for app: AudioApp, to volume: Float)
    func getVolume(for app: AudioApp) -> Float
    func setMute(for app: AudioApp, to muted: Bool)
    func getMute(for app: AudioApp) -> Bool
    func setDevice(for app: AudioApp, deviceUID: String?)
    func setVolumeForInactive(identifier: String, to volume: Float)
    func setMuteForInactive(identifier: String, to muted: Bool)
    func getMuteForInactive(identifier: String) -> Bool
    func setBoost(for app: AudioApp, to boost: BoostLevel)
    func setBoostForInactive(identifier: String, to boost: BoostLevel)

    // BetterTune: output groups and system output
    var outputGroups: [OutputGroup] { get }
    var activeOutputGroup: OutputGroup? { get }
    func isOutputGroupAvailable(_ group: OutputGroup) -> Bool
    func activateOutputGroup(_ id: UUID) -> Bool
    func deactivateOutputGroup()
    func toggleOutputGroup(_ id: UUID)
    func updateGroupMember(groupID: UUID, member: GroupMember)
    func setMasterVolume(_ volume: Float)
    /// Makes one output device the macOS default (and turns an active group off). False when the
    /// device is unknown or not connected.
    func setSystemOutput(deviceUID: String) -> Bool
    /// Turns the active group off and picks the highest-priority connected output device.
    func setSystemOutputToPriorityDefault() -> Bool
    /// True when an output device with this UID is currently connected.
    func isOutputDeviceConnected(uid: String) -> Bool
}

/// How a `set-volumes` percentage maps onto app gain and boost tier.
nonisolated enum URLVolumeMapping {
    /// Highest accepted percentage: 4x boost at full gain.
    static let maxPercent = 400

    /// 0...100 sets gain with no boost. Above 100 picks the smallest boost tier that reaches the
    /// target and scales gain to land exactly on it (150 -> 2x at gain 0.75).
    static func resolve(percent: Int) -> (gain: Float, boost: BoostLevel)? {
        guard (0...maxPercent).contains(percent) else { return nil }
        if percent <= 100 { return (Float(percent) / 100, .x1) }
        let boost = BoostLevel.allCases.first { Int($0.rawValue) * 100 >= percent } ?? .x4
        return (Float(percent) / (boost.rawValue * 100), boost)
    }
}

extension AudioEngine {
    func setSystemOutput(deviceUID: String) -> Bool {
        guard let device = deviceMonitor.device(for: deviceUID), device.id.isDeviceAlive() else { return false }
        return setDefaultOutputDevice(device.id)
    }

    func isOutputDeviceConnected(uid: String) -> Bool {
        deviceMonitor.device(for: uid) != nil
    }

    func setSystemOutputToPriorityDefault() -> Bool {
        guard let device = AudioEngine.resolveHighestPriority(
            priorityOrder: settingsManager.devicePriorityOrder,
            connectedDevices: outputDevices,
            isEligible: { [settingsManager] in !settingsManager.isOutputDeviceHidden($0.uid) }
        ) else { return false }
        return setDefaultOutputDevice(device.id)
    }
}

/// Handles URL scheme actions for BetterTune (bettertune://...)
@MainActor
final class URLHandler {
    private let audioEngine: any URLHandlerEngine
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "BetterTune", category: "URLHandler")

    init(audioEngine: any URLHandlerEngine) {
        self.audioEngine = audioEngine
    }
    
    func handleURL(_ url: URL) {
        logger.info("Received URL: \(url.absoluteString)")
        
        guard url.scheme?.lowercased() == "bettertune" else {
            logger.warning("Unknown URL scheme: \(url.scheme ?? "nil")")
            return
        }
        
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let host = components?.host
        let queryItems = components?.queryItems ?? []
      
        switch host?.lowercased() {
        // Volume actions
        case "set-volumes":
            handleSetVolumes(queryItems: queryItems)
        case "step-volume":
            handleStepVolume(queryItems: queryItems)
        // Mute actions
        case "set-mute":
            handleSetMute(queryItems: queryItems)
        case "toggle-mute":
            handleToggleMute(queryItems: queryItems)
        // Other actions
        case "set-device":
            handleSetDevice(queryItems: queryItems)
        case "reset":
            handleReset(queryItems: queryItems)
        // Output group actions
        case "set-output":
            handleSetOutput(queryItems: queryItems)
        case "set-delay":
            handleSetDelay(queryItems: queryItems)
        case "set-master-volume":
            handleSetMasterVolume(queryItems: queryItems)
        case "toggle-group":
            handleToggleGroup(queryItems: queryItems)
        case "metronome":
            handleMetronome(queryItems: queryItems)
        case "performance-mode":
            handlePerformanceMode(queryItems: queryItems)
        default:
            logger.warning("Unknown URL action: \(host ?? "nil")")
        }
    }
    
    // MARK: - Volume Actions

    /// Set volumes for one or more apps
    /// URL format: bettertune://set-volumes?app=com.a&volume=100&app=com.b&volume=50
    /// Volume is a percentage: 0-100 is plain gain; 101-400 also picks the smallest boost tier
    /// that reaches it (see `URLVolumeMapping`).
    private func handleSetVolumes(queryItems: [URLQueryItem]) {
        var pairs: [(identifier: String, volume: Int)] = []
        var currentApp: String?

        // Parse app/volume pairs in order
        for item in queryItems {
            switch item.name.lowercased() {
            case "app":
                currentApp = item.value
            case "volume":
                guard let app = currentApp else {
                    logger.warning("set-volumes: volume parameter without preceding app")
                    continue
                }
                guard let volumeStr = item.value,
                      let volume = Int(volumeStr),
                      (0...URLVolumeMapping.maxPercent).contains(volume) else {
                    logger.warning("set-volumes: invalid volume '\(item.value ?? "nil")' for app \(app) (valid range: 0-\(URLVolumeMapping.maxPercent))")
                    currentApp = nil
                    continue
                }
                pairs.append((app, volume))
                currentApp = nil
            default:
                continue
            }
        }

        // Warn about trailing app without volume
        if let trailing = currentApp {
            logger.warning("set-volumes: trailing app '\(trailing)' without volume parameter")
        }

        guard !pairs.isEmpty else {
            logger.error("set-volumes: No valid app/volume pairs found")
            return
        }

        for (identifier, volumePercent) in pairs {
            guard let target = URLVolumeMapping.resolve(percent: volumePercent) else { continue }
            let gain = target.gain

            if let app = findApp(by: identifier) {
                audioEngine.setBoost(for: app, to: target.boost)
                audioEngine.setVolume(for: app, to: gain)
                logger.info("Set volume for \(app.name) to \(volumePercent)%")
            } else {
                // App not active - persist for when it launches
                audioEngine.setBoostForInactive(identifier: identifier, to: target.boost)
                audioEngine.setVolumeForInactive(identifier: identifier, to: gain)
                logger.info("Set volume for inactive app \(identifier) to \(volumePercent)%")
            }
        }
    }

    /// Step volume up or down for an app
    /// URL format: bettertune://step-volume?app=com.a&direction=up (or down)
    /// Steps by 5% slider position
    private func handleStepVolume(queryItems: [URLQueryItem]) {
        guard let appIdentifier = queryItems.first(where: { $0.name == "app" })?.value else {
            logger.error("step-volume: missing app parameter")
            return
        }

        guard let direction = queryItems.first(where: { $0.name == "direction" })?.value else {
            logger.error("step-volume: missing direction parameter (use 'up' or 'down')")
            return
        }

        guard let app = findApp(by: appIdentifier) else {
            logger.warning("step-volume: app not found '\(appIdentifier)'")
            return
        }

        let currentGain = audioEngine.getVolume(for: app)
        let stepAmount: Double = 0.05 // 5% slider position
        var sliderPosition = VolumeMapping.gainToSlider(currentGain)

        switch direction.lowercased() {
        case "up", "+":
            sliderPosition = min(1.0, sliderPosition + stepAmount)
        case "down", "-":
            sliderPosition = max(0.0, sliderPosition - stepAmount)
        default:
            logger.error("step-volume: invalid direction '\(direction)'. Use 'up' or 'down'")
            return
        }

        let newGain = VolumeMapping.sliderToGain(sliderPosition)
        audioEngine.setVolume(for: app, to: newGain)
        let newPercent = Int(round(newGain * 100))
        logger.info("Stepped volume \(direction) for \(app.name) to \(newPercent)%")
    }

    // MARK: - Mute Actions

    /// Set mute state for one or more apps
    /// URL format: bettertune://set-mute?app=com.a&muted=true&app=com.b&muted=false
    private func handleSetMute(queryItems: [URLQueryItem]) {
        var pairs: [(identifier: String, muted: Bool)] = []
        var currentApp: String?

        for item in queryItems {
            switch item.name.lowercased() {
            case "app":
                currentApp = item.value
            case "muted":
                guard let app = currentApp else {
                    logger.warning("set-mute: muted parameter without preceding app")
                    continue
                }
                guard let mutedStr = item.value,
                      let muted = parseBool(mutedStr) else {
                    logger.warning("set-mute: invalid muted value '\(item.value ?? "nil")' for app \(app)")
                    currentApp = nil
                    continue
                }
                pairs.append((app, muted))
                currentApp = nil
            default:
                continue
            }
        }

        // Warn about trailing app without muted value
        if let trailing = currentApp {
            logger.warning("set-mute: trailing app '\(trailing)' without muted parameter")
        }

        guard !pairs.isEmpty else {
            logger.error("set-mute: No valid app/muted pairs found")
            return
        }

        for (identifier, muted) in pairs {
            if let app = findApp(by: identifier) {
                audioEngine.setMute(for: app, to: muted)
                logger.info("Set mute for \(app.name) to \(muted)")
            } else {
                audioEngine.setMuteForInactive(identifier: identifier, to: muted)
                logger.info("Set mute for inactive app \(identifier) to \(muted)")
            }
        }
    }

    /// Toggle mute state for apps
    /// URL format: bettertune://toggle-mute?app=com.a&app=com.b
    private func handleToggleMute(queryItems: [URLQueryItem]) {
        let identifiers = queryItems
            .filter { $0.name.lowercased() == "app" }
            .compactMap { $0.value }

        guard !identifiers.isEmpty else {
            logger.error("toggle-mute: No app identifiers provided")
            return
        }

        for identifier in identifiers {
            if let app = findApp(by: identifier) {
                let current = audioEngine.getMute(for: app)
                audioEngine.setMute(for: app, to: !current)
                logger.info("Toggled mute for \(app.name) to \(!current)")
            } else {
                let current = audioEngine.getMuteForInactive(identifier: identifier)
                audioEngine.setMuteForInactive(identifier: identifier, to: !current)
                logger.info("Toggled mute for inactive app \(identifier) to \(!current)")
            }
        }
    }

    // MARK: - Other Actions

    /// Set output device for an app
    /// URL format: bettertune://set-device?app=com.a&device=<deviceUID>
    private func handleSetDevice(queryItems: [URLQueryItem]) {
        guard let appIdentifier = value(of: "app", in: queryItems) else {
            logger.error("set-device: missing app parameter")
            return
        }

        guard let deviceUID = value(of: "device", in: queryItems) else {
            logger.error("set-device: missing device parameter")
            return
        }

        // A route to a device that is not connected would be persisted and shown as pinned
        // while the tap stays where it was.
        guard audioEngine.isOutputDeviceConnected(uid: deviceUID) else {
            logger.warning("set-device: device not connected '\(deviceUID)'")
            return
        }

        guard let app = findApp(by: appIdentifier) else {
            logger.warning("set-device: app not found '\(appIdentifier)'")
            return
        }

        audioEngine.setDevice(for: app, deviceUID: deviceUID)
        logger.info("Routed \(app.name) to device \(deviceUID)")
    }

    /// Reset apps to 100% volume and unmute
    /// URL format: bettertune://reset?app=com.a&app=com.b or bettertune://reset (all apps)
    private func handleReset(queryItems: [URLQueryItem]) {
        let identifiers = queryItems
            .filter { $0.name.lowercased() == "app" }
            .compactMap { $0.value }

        if identifiers.isEmpty {
            // Reset all active apps to 100% and unmute
            let apps = audioEngine.apps
            for app in apps {
                audioEngine.setBoost(for: app, to: .x1)
                audioEngine.setVolume(for: app, to: 1.0)
                audioEngine.setMute(for: app, to: false)
            }
            logger.info("Reset all \(apps.count) apps to 100% (unmuted)")
        } else {
            for identifier in identifiers {
                if let app = findApp(by: identifier) {
                    audioEngine.setBoost(for: app, to: .x1)
                    audioEngine.setVolume(for: app, to: 1.0)
                    audioEngine.setMute(for: app, to: false)
                    logger.info("Reset \(app.name) to 100% (unmuted)")
                } else {
                    audioEngine.setBoostForInactive(identifier: identifier, to: .x1)
                    audioEngine.setVolumeForInactive(identifier: identifier, to: 1.0)
                    audioEngine.setMuteForInactive(identifier: identifier, to: false)
                    logger.info("Reset inactive app \(identifier) to 100% (unmuted)")
                }
            }
        }
    }

    // MARK: - Output Group Actions

    /// Set the system output to a group or a single device.
    /// URL format: bettertune://set-output?group=<name|id>, ?device=<deviceUID>, or ?default
    /// `default` turns any group off and picks the highest-priority connected device.
    private func handleSetOutput(queryItems: [URLQueryItem]) {
        let groupRef = value(of: "group", in: queryItems)
        let deviceUID = value(of: "device", in: queryItems)
        let wantsDefault = flag("default", in: queryItems)

        let given = [groupRef != nil, deviceUID != nil, wantsDefault].filter { $0 }.count
        guard given == 1 else {
            logger.error("set-output: pass exactly one of group, device or default")
            return
        }

        if let groupRef {
            guard let group = resolveGroup(groupRef, action: "set-output") else { return }
            if audioEngine.activeOutputGroup?.id == group.id { return }
            guard audioEngine.isOutputGroupAvailable(group) else {
                logger.warning("set-output: group '\(group.name)' is not available")
                return
            }
            if audioEngine.activateOutputGroup(group.id) {
                logger.info("Output set to group \(group.name)")
            }
        } else if let deviceUID {
            if audioEngine.setSystemOutput(deviceUID: deviceUID) {
                logger.info("Output set to device \(deviceUID)")
            } else {
                logger.warning("set-output: device not found or not connected '\(deviceUID)'")
            }
        } else if audioEngine.setSystemOutputToPriorityDefault() {
            logger.info("Output set to the highest-priority device")
        } else {
            logger.warning("set-output: no output device available")
        }
    }

    /// Set the delay of one group member.
    /// URL format: bettertune://set-delay?group=<name|id>&device=<deviceUID>&ms=<0-1000>
    /// `group` may be left out to use the active group.
    private func handleSetDelay(queryItems: [URLQueryItem]) {
        guard let deviceUID = value(of: "device", in: queryItems) else {
            logger.error("set-delay: missing device parameter")
            return
        }
        guard let msString = value(of: "ms", in: queryItems),
              let ms = Double(msString), ms.isFinite,
              (0...GroupMember.maxDelayMs).contains(ms) else {
            logger.error("set-delay: invalid ms '\(self.value(of: "ms", in: queryItems) ?? "nil")' (valid range: 0-\(Int(GroupMember.maxDelayMs)))")
            return
        }

        let group: OutputGroup
        if let groupRef = value(of: "group", in: queryItems) {
            guard let found = resolveGroup(groupRef, action: "set-delay") else { return }
            group = found
        } else if let active = audioEngine.activeOutputGroup {
            group = active
        } else {
            logger.warning("set-delay: no group given and no group is active")
            return
        }

        guard var member = group.member(for: deviceUID) else {
            logger.warning("set-delay: device '\(deviceUID)' is not a member of '\(group.name)'")
            return
        }
        member.delayMs = GroupMember.clampDelay(ms)
        audioEngine.updateGroupMember(groupID: group.id, member: member)
        logger.info("Set delay of \(deviceUID) in \(group.name) to \(ms) ms")
    }

    /// Set the output group master volume.
    /// URL format: bettertune://set-master-volume?volume=<0-100>
    /// Percentage of full gain (linear, like set-volumes).
    private func handleSetMasterVolume(queryItems: [URLQueryItem]) {
        guard let volumeString = value(of: "volume", in: queryItems),
              let volume = Int(volumeString),
              (0...100).contains(volume) else {
            logger.error("set-master-volume: invalid volume '\(self.value(of: "volume", in: queryItems) ?? "nil")' (valid range: 0-100)")
            return
        }
        audioEngine.setMasterVolume(Float(volume) / 100)
        logger.info("Set master volume to \(volume)%")
    }

    /// Turn an output group on or off.
    /// URL format: bettertune://toggle-group?group=<name|id>
    private func handleToggleGroup(queryItems: [URLQueryItem]) {
        guard let groupRef = value(of: "group", in: queryItems) else {
            logger.error("toggle-group: missing group parameter")
            return
        }
        guard let group = resolveGroup(groupRef, action: "toggle-group") else { return }
        let isOn = audioEngine.activeOutputGroup?.id == group.id
        if !isOn && !audioEngine.isOutputGroupAvailable(group) {
            logger.warning("toggle-group: group '\(group.name)' is not available")
            return
        }
        audioEngine.toggleOutputGroup(group.id)
        logger.info("Toggled group \(group.name) \(isOn ? "off" : "on")")
    }

    /// bettertune://performance-mode?on=true|false|toggle (no parameter = toggle)
    private func handlePerformanceMode(queryItems: [URLQueryItem]) {
        guard let controller = audioEngine as? any PerformanceModeControlling else {
            logger.error("performance-mode: engine does not support performance mode")
            return
        }
        let raw = value(of: "on", in: queryItems)?.lowercased() ?? "toggle"
        switch raw {
        case "toggle":
            controller.togglePerformanceMode()
        case "true", "1", "yes":
            controller.setPerformanceMode(true)
        case "false", "0", "no":
            controller.setPerformanceMode(false)
        default:
            logger.error("performance-mode: invalid on=\(raw)")
            return
        }
        logger.info("Performance mode \(controller.isPerformanceModeActive ? "on" : "off")")
    }

    /// bettertune://metronome?on=true|false|toggle&bpm=30-300 (no parameters = toggle)
    private func handleMetronome(queryItems: [URLQueryItem]) {
        guard let provider = audioEngine as? any MetronomeProviding else {
            logger.error("metronome: engine does not support the metronome")
            return
        }
        guard let command = MetronomeURLCommand.parse(queryItems) else {
            logger.error("metronome: invalid parameters (on=true|false|toggle, bpm=30-300)")
            return
        }
        provider.metronome.apply(command)
    }

    // MARK: - Helpers

    /// Find an app by bundle ID or persistence identifier
    private func findApp(by identifier: String) -> AudioApp? {
        audioEngine.apps.first { $0.persistenceIdentifier == identifier }
    }

    /// First non-empty value for a parameter name (case-insensitive).
    private func value(of name: String, in queryItems: [URLQueryItem]) -> String? {
        queryItems.first { $0.name.lowercased() == name && !($0.value ?? "").isEmpty }?.value
    }

    /// True for a bare `name`, or `name=true|1|yes`.
    private func flag(_ name: String, in queryItems: [URLQueryItem]) -> Bool {
        guard let item = queryItems.first(where: { $0.name.lowercased() == name }) else { return false }
        guard let raw = item.value, !raw.isEmpty else { return true }
        return parseBool(raw) ?? false
    }

    /// Finds a group by id, then by name (case-insensitive, `+` read as a space). A name shared by
    /// several groups is ambiguous and matches none.
    private func resolveGroup(_ reference: String, action: String) -> OutputGroup? {
        let groups = audioEngine.outputGroups
        if let id = UUID(uuidString: reference), let group = groups.first(where: { $0.id == id }) {
            return group
        }
        for candidate in [reference, reference.replacingOccurrences(of: "+", with: " ")] {
            let wanted = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            let matches = groups.filter {
                $0.name.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(wanted) == .orderedSame
            }
            if matches.count == 1 { return matches[0] }
            if matches.count > 1 {
                logger.warning("\(action): several groups are named '\(reference)'; use the group id")
                return nil
            }
        }
        logger.warning("\(action): group not found '\(reference)'")
        return nil
    }

    /// Parse boolean from string (supports true/false, 1/0, yes/no)
    private func parseBool(_ value: String) -> Bool? {
        switch value.lowercased() {
        case "true", "1", "yes": return true
        case "false", "0", "no": return false
        default: return nil
        }
    }
}

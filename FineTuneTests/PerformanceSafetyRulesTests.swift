// Pure-logic tests for BetterTune's performance safety rules (PS-3, PS-4, PS-5, #127, #463).

import Testing
import Foundation
import AppKit
@testable import FineTune

@Suite("Direct app rules (PS-3)")
struct DirectAppRulesTests {
    private let rules = DirectAppRules.default

    @Test("The verified AmpliTube 5 bundle ID matches")
    func ampliTube() {
        #expect(rules.matches(bundleID: "com.ikmultimedia.AmpliTube5"))
        #expect(rules.rule(for: "com.ikmultimedia.AmpliTube5")?.category == .instrument)
    }

    @Test("Prefix rules cover versioned bundle IDs",
          arguments: [
            "com.apple.logic10", "com.apple.garageband10", "com.apple.mainstage3",
            "com.ableton.live", "com.avid.ProTools", "com.steinberg.cubase13",
            "com.steinberg.nuendo12", "com.presonus.studioone6", "com.cockos.reaper",
            "com.bitwig.BitwigStudio", "com.image-line.flstudio",
            "com.native-instruments.GuitarRig7", "com.positivegrid.BIAS-FX2",
            "com.neuraldsp.ArchetypeGojira", "us.zoom.xos", "com.microsoft.teams2",
            "com.microsoft.teams", "com.hnc.Discord",
          ])
    func prefixes(bundleID: String) {
        #expect(rules.matches(bundleID: bundleID))
    }

    @Test("FaceTime is an exact rule")
    func faceTimeExact() {
        #expect(rules.matches(bundleID: "com.apple.FaceTime"))
        #expect(!rules.matches(bundleID: "com.apple.FaceTimeHelper"))
    }

    @Test("Matching ignores case")
    func caseInsensitive() {
        #expect(rules.matches(bundleID: "COM.IKMULTIMEDIA.AMPLITUBE5"))
        #expect(rules.matches(bundleID: "com.apple.facetime"))
    }

    @Test("Ordinary apps and missing bundle IDs do not match",
          arguments: ["com.apple.Safari", "com.spotify.client", "com.google.Chrome", "", "org.videolan.vlc"])
    func nonMatches(bundleID: String) {
        #expect(!rules.matches(bundleID: bundleID))
    }

    @Test("nil bundle ID never matches")
    func nilBundle() {
        #expect(!rules.matches(bundleID: nil))
    }

    @Test("Custom rule sets use exact and prefix matching")
    func customRules() {
        let custom = DirectAppRules(rules: [
            DirectAppRule(name: "X", category: .daw, match: .exact("com.x.app")),
            DirectAppRule(name: "Y", category: .call, match: .prefix("com.y.")),
        ])
        #expect(custom.matches(bundleID: "com.x.app"))
        #expect(!custom.matches(bundleID: "com.x.app2"))
        #expect(custom.matches(bundleID: "com.y.anything"))
        #expect(!custom.matches(bundleID: "com.z.app"))
    }

    @Test("Auto-ignore applies only to matching apps that are neither ignored nor opted out")
    func autoIgnoreDecision() {
        let id = "com.ikmultimedia.AmpliTube5"
        #expect(rules.shouldAutoIgnore(bundleID: id, isIgnored: false, isOptedOut: false))
        #expect(!rules.shouldAutoIgnore(bundleID: id, isIgnored: true, isOptedOut: false))
        #expect(!rules.shouldAutoIgnore(bundleID: id, isIgnored: false, isOptedOut: true))
        #expect(!rules.shouldAutoIgnore(bundleID: "com.apple.Safari", isIgnored: false, isOptedOut: false))
        #expect(!rules.shouldAutoIgnore(bundleID: nil, isIgnored: false, isOptedOut: false))
    }
}

@Suite("Direct app list persistence (PS-3)")
@MainActor
struct DirectAppListCoordinatorTests {
    private func makeCoordinator() -> (AppListCoordinator, SettingsManager) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let settings = SettingsManager(directory: dir)
        return (AppListCoordinator(settingsManager: settings), settings)
    }

    private func app(_ bundleID: String?, name: String = "App") -> AudioApp {
        AudioApp(id: 100, processObjectIDs: [], name: name, icon: NSImage(), bundleID: bundleID)
    }

    @Test("A matching app is ignored once and its settings survive")
    func autoIgnoreKeepsSettings() {
        let (coordinator, settings) = makeCoordinator()
        let amp = app("com.ikmultimedia.AmpliTube5", name: "AmpliTube 5")
        settings.setVolume(for: amp.persistenceIdentifier, to: 0.4)

        #expect(coordinator.autoIgnoreIfDirect(amp))
        #expect(settings.isIgnored(amp.persistenceIdentifier))
        #expect(settings.getVolume(for: amp.persistenceIdentifier) == 0.4)
        #expect(!coordinator.autoIgnoreIfDirect(amp), "already ignored: nothing new to do")
    }

    @Test("Non-matching apps are left alone")
    func nonMatching() {
        let (coordinator, settings) = makeCoordinator()
        let safari = app("com.apple.Safari")
        #expect(!coordinator.autoIgnoreIfDirect(safari))
        #expect(!settings.isIgnored(safari.persistenceIdentifier))
    }

    @Test("Un-ignoring a rule match records an opt-out that blocks re-adding")
    func optOutBlocksReAdd() {
        let (coordinator, settings) = makeCoordinator()
        let amp = app("com.ikmultimedia.AmpliTube5")
        coordinator.autoIgnoreIfDirect(amp)

        coordinator.clearIgnore(amp.persistenceIdentifier)

        #expect(!settings.isIgnored(amp.persistenceIdentifier))
        #expect(settings.isDirectAppOptOut(amp.persistenceIdentifier))
        #expect(!coordinator.autoIgnoreIfDirect(amp), "an opted-out app must never be re-added")
        #expect(!settings.isIgnored(amp.persistenceIdentifier))
    }

    @Test("Un-ignoring a non-rule app records no opt-out")
    func noOptOutForOrdinaryApp() {
        let (coordinator, settings) = makeCoordinator()
        let safari = app("com.apple.Safari")
        coordinator.recordIgnore(safari)
        coordinator.clearIgnore(safari.persistenceIdentifier)
        #expect(!settings.isDirectAppOptOut(safari.persistenceIdentifier))
    }

    @Test("Ignoring an app by hand again clears its opt-out")
    func manualIgnoreClearsOptOut() {
        let (coordinator, settings) = makeCoordinator()
        let amp = app("com.ikmultimedia.AmpliTube5")
        coordinator.autoIgnoreIfDirect(amp)
        coordinator.clearIgnore(amp.persistenceIdentifier)
        coordinator.recordIgnore(amp)
        #expect(settings.isIgnored(amp.persistenceIdentifier))
        #expect(!settings.isDirectAppOptOut(amp.persistenceIdentifier))
    }
}

@Suite("Auto-direct policy (PS-4)")
struct AutoDirectPolicyTests {
    @Test("Held direct while input runs or during the re-tap debounce, in performance mode")
    func held() {
        #expect(AutoDirectPolicy.isHeldDirect(performanceActive: true, pid: 5, ownPID: 1, inputPIDs: [5], debouncingPIDs: []))
        #expect(AutoDirectPolicy.isHeldDirect(performanceActive: true, pid: 5, ownPID: 1, inputPIDs: [], debouncingPIDs: [5]))
        #expect(!AutoDirectPolicy.isHeldDirect(performanceActive: true, pid: 5, ownPID: 1, inputPIDs: [6], debouncingPIDs: [7]))
    }

    @Test("Outside performance mode nothing is held")
    func inactive() {
        #expect(!AutoDirectPolicy.isHeldDirect(performanceActive: false, pid: 5, ownPID: 1, inputPIDs: [5], debouncingPIDs: [5]))
    }

    @Test("BetterTune itself is never held")
    func excludesSelf() {
        #expect(!AutoDirectPolicy.isHeldDirect(performanceActive: true, pid: 1, ownPID: 1, inputPIDs: [1], debouncingPIDs: [1]))
    }

    @Test("Diff separates started and stopped PIDs")
    func diff() {
        let change = AutoDirectPolicy.diff(old: [1, 2], new: [2, 3])
        #expect(change.started == [3])
        #expect(change.stopped == [1])
        let none = AutoDirectPolicy.diff(old: [1], new: [1])
        #expect(none.started.isEmpty && none.stopped.isEmpty)
    }

    @Test("Held direct: performance mode x input x per-app exception")
    func sendToGroupsMatrix() {
        for perf in [true, false] {
            for input in [true, false] {
                for override in [true, false] {
                    let held = AutoDirectPolicy.isHeldDirect(
                        performanceActive: perf, pid: 5, ownPID: 1,
                        inputPIDs: input ? [5] : [], debouncingPIDs: [], sendToGroups: override)
                    #expect(held == (perf && input && !override), "perf=\(perf) input=\(input) override=\(override)")
                }
            }
        }
    }

    @Test("Exception also skips the re-tap debounce hold")
    func overrideSkipsDebounce() {
        #expect(!AutoDirectPolicy.isHeldDirect(performanceActive: true, pid: 5, ownPID: 1, inputPIDs: [], debouncingPIDs: [5], sendToGroups: true))
    }

    @Test("Built-in rule x override x performance mode decides auto-ignore")
    func ruleOverrideMatrix() {
        let rules = DirectAppRules.default
        for matched in [true, false] {
            for override in [true, false] {
                for perf in [true, false] {
                    let r = rules.shouldAutoIgnore(
                        bundleID: matched ? "com.ikmultimedia.AmpliTube5" : "com.test.player",
                        isIgnored: false, isOptedOut: false, sendToGroups: override, performanceActive: perf)
                    #expect(r == (matched && (!override || perf)), "matched=\(matched) override=\(override) perf=\(perf)")
                }
            }
        }
    }

    @Test("Re-tap delay is the specified 2 seconds")
    func delay() {
        #expect(AutoDirectPolicy.retapDelay == 2.0)
    }
}

@Suite("Performance mode state (PS-5)")
struct PerformanceModeStateTests {
    @Test("Active when manual or any auto condition holds")
    func activeFlag() {
        var state = PerformanceModeState()
        #expect(!state.isActive)
        state.manual = true
        #expect(state.isActive)
        state.manual = false
        state.autoDeviceUIDs = ["uid"]
        #expect(state.isActive)
        state.autoDeviceUIDs = []
        state.autoBundleIDs = ["com.x"]
        #expect(state.isActive)
        #expect(state.hasAutoCondition)
    }

    @Test("Transitions fire only when the active flag changes")
    func transitions() {
        var off = PerformanceModeState()
        var on = off
        on.manual = true
        #expect(PerformanceModeState.transition(from: off, to: on) == .entered)
        #expect(PerformanceModeState.transition(from: on, to: off) == .exited)

        // Manual on while an auto condition already holds: still one continuous session.
        var autoOn = off
        autoOn.autoBundleIDs = ["com.x"]
        var both = autoOn
        both.manual = true
        #expect(PerformanceModeState.transition(from: autoOn, to: both) == nil)
        // Auto clears while manual stays: no exit.
        var manualOnly = both
        manualOnly.autoBundleIDs = []
        #expect(PerformanceModeState.transition(from: both, to: manualOnly) == nil)
        off.manual = false
        #expect(PerformanceModeState.transition(from: off, to: off) == nil)
    }

    @Test("Devices used by BetterTune's own taps are not 'in use elsewhere'")
    func ownTapsSuppress() {
        let result = PerformanceModeState.externallyUsedDevices(
            configured: ["umc", "speakers", "bt"],
            isRunningSomewhere: { $0 != "bt" },
            usedByOwnTaps: ["speakers"]
        )
        #expect(result == ["umc"])
    }

    @Test("Only configured bundle IDs that are running count")
    func runningBundles() {
        let result = PerformanceModeState.runningConfiguredBundles(
            configured: ["com.a", "com.b"],
            running: ["com.b", "com.c"]
        )
        #expect(result == ["com.b"])
    }
}

@Suite("Sample-rate handling (#463) and multi-device restore (#127)")
struct SampleRateAndRestoreTests {
    @Test("Every tap that uses the device is affected, in PID order")
    func affectedPIDs() {
        let taps: [pid_t: [String]] = [30: ["a", "b"], 10: ["a"], 20: ["b"]]
        #expect(SampleRateChangePlanner.affectedPIDs(tapDevices: taps, deviceUID: "a") == [10, 30])
        #expect(SampleRateChangePlanner.affectedPIDs(tapDevices: taps, deviceUID: "b") == [20, 30])
        #expect(SampleRateChangePlanner.affectedPIDs(tapDevices: taps, deviceUID: "zzz").isEmpty)
    }

    @Test("BetterTune's own aggregates are not observed; user aggregates and hardware are")
    func observation() {
        #expect(!SampleRateChangePlanner.shouldObserve(deviceName: "BetterTune-Lane-1", isAggregate: true))
        #expect(SampleRateChangePlanner.shouldObserve(deviceName: "Multi-Output Device", isAggregate: true))
        #expect(SampleRateChangePlanner.shouldObserve(deviceName: "UMC202HD 192k", isAggregate: false))
        // A hardware device that merely has the prefix is still observed.
        #expect(SampleRateChangePlanner.shouldObserve(deviceName: "BetterTune-Like", isAggregate: false))
    }

    @Test("Reconnected device is restored when the live tap lacks it")
    func restoreWhenMissing() {
        #expect(MultiDeviceRestore.needsRestore(
            persistedSelection: ["a", "bt"], liveTapDeviceUIDs: ["a"], deviceUID: "bt", isAlive: true))
    }

    @Test("A retry after an earlier failed attempt still restores (selection already updated)")
    func retryAfterFailure() {
        // In-memory selection already contains the device, but the tap never got it.
        #expect(MultiDeviceRestore.needsRestore(
            persistedSelection: ["a", "bt"], liveTapDeviceUIDs: ["a"], deviceUID: "bt", isAlive: true))
    }

    @Test("No restore when already playing there, not saved, or not alive yet")
    func noRestore() {
        #expect(!MultiDeviceRestore.needsRestore(
            persistedSelection: ["a", "bt"], liveTapDeviceUIDs: ["a", "bt"], deviceUID: "bt", isAlive: true))
        #expect(!MultiDeviceRestore.needsRestore(
            persistedSelection: ["a"], liveTapDeviceUIDs: ["a"], deviceUID: "bt", isAlive: true))
        #expect(!MultiDeviceRestore.needsRestore(
            persistedSelection: ["a", "bt"], liveTapDeviceUIDs: ["a"], deviceUID: "bt", isAlive: false))
        #expect(!MultiDeviceRestore.needsRestore(
            persistedSelection: nil, liveTapDeviceUIDs: ["a"], deviceUID: "bt", isAlive: true))
    }

    @Test("An app without a tap needs a restore (tap gets built)")
    func noTapYet() {
        #expect(MultiDeviceRestore.needsRestore(
            persistedSelection: ["a", "bt"], liveTapDeviceUIDs: nil, deviceUID: "bt", isAlive: true))
    }
}

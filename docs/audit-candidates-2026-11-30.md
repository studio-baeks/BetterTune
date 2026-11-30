# Bug audit candidates (unverified)

Found by the first audit round on 2026-11-30 (stopped before verification finished). Verify each before fixing.

## [high] Launch applies taps before performance conditions are evaluated, and the tap masks the device condition

- File: `FineTune/Audio/Engine/AudioEngine.swift:613`
- Category: performance-mode
- Description: start() and the init path call applyPersistedSettings() before startPerformanceSafety(). Every app is tapped first. evaluatePerformanceConditions then computes ownDevices from the new taps and excludes those devices from externallyUsedDevices. A configured interface that a DAW is already using is therefore masked by BetterTune's own fresh taps, and the device condition never triggers. Only the bundle-ID condition can still enter performance mode, and only after taps have been created and torn down.
- Scenario: The audio interface is the default output and is configured as an auto device. A DAW is already running and using it, and the user launches BetterTune (or it starts at login). Aggregates and taps are created on the interface under the running DAW, which can glitch it. Performance mode is not entered, because the interface is in usedByOwnTaps.
- Suggested fix: Call startPerformanceSafety() (evaluate conditions) before applyPersistedSettings() in both start() paths. Snapshot the device running state before BetterTune creates any tap.

## [high] Quick toggle during an in-flight device switch leaves the tap on the wrong device set (lost update)

- File: `FineTune/Audio/Engine/AudioEngine.swift:1407`
- Category: routing-race
- Description: routeFollowsDefaultApps, setDevice and activateOutputGroup/deactivateOutputGroup decide whether to switch by comparing tap.currentDeviceUIDs with the wanted set. ProcessTapController.updateDevices only assigns currentDeviceUIDs after the crossfade finishes (ProcessTapController.swift:912-913), and the crossfade needs a warmup plus the crossfade duration, a few hundred ms and more on Bluetooth. During that window currentDeviceUIDs still holds the old set. A second request back to the old set is therefore dropped twice. The engine filters the tap out (`tap.currentDeviceUIDs != targetUIDs` is false). Even if it were issued, updateDevices returns early at line 876 (`newDeviceUIDs != currentDeviceUIDs` is false) and never cancels the pending crossfade. The first switch then completes and overwrites the state. appDeviceRouting already holds the new target, so the engine and UI believe the app is on one device while the tap is on another. The early guard in routeFollowsDefaultApps (`routingChanged || devicesChanged`) can also return without doing anything.
- Scenario: Group G=[A,B] is available and the default is A. The user clicks 'group on' (follow-default taps start crossfading [A] to [A,B]) and clicks 'group off' within about half a second. deactivateOutputGroup runs routeFollowsDefaultApps(to: A). The tap's currentDeviceUIDs is still [A], so no switch is queued. The first crossfade then completes and the tap ends on [A,B] with the group shown as off, so audio keeps playing on both devices until the next default change. The same happens for a default change A to B to A within the crossfade window, for example a user flipping devices or a priority override right after a manual change. The mirror case also occurs: group off then on quickly leaves the tap on [A] while the group shows on.
- Suggested fix: Track the pending target in the tap. For example, expose targetDeviceUIDs as 'desired' and set it at the start of updateDevices. Compare against the desired set in the engine (routeFollowsDefaultApps, setDevice, updateTapForCurrentMode) and in the early return of updateDevices. When a new request arrives mid-switch, cancel the in-flight crossfade and switch to the new target. Alternatively serialize switches per tap and re-evaluate the desired set after each one completes.

## [high] URL set-device creates a tap for apps on the direct list, bypassing the guitar-safety direct rules

- File: `FineTune/Audio/Engine/AudioEngine.swift:2795`
- Category: safety-bypass
- Description: canTap(_:) checks only performanceState.isActive and isAutoDirect(app). It does not check settingsManager.isIgnored(app.persistenceIdentifier). The direct-list check exists only in applyPersistedSettings (line 1188) and routeFollowsDefaultApps (line 1615). URLHandler.findApp searches engine.apps, which is processMonitor.activeApps and includes ignored/direct apps. setDevice(for:deviceUID:) writes appDeviceRouting[app.id] and then reaches ensureTapExists, which only checks canTap. So the URL path creates a process tap and aggregate on the app.
- Scenario: A DAW or amp sim (for example Logic or GarageBand) is on the default direct list and has been released with releaseTap. A Shortcuts or Stream Deck action runs bettertune://set-device?app=com.apple.logic10&device=<uid>. setDevice stores the routing and ensureTapExists builds a tap for Logic. The instrument path now has tap latency and the app's output is muted at the source, which is exactly what the direct list is meant to prevent. It persists until the next release or relaunch.
- Suggested fix: Add !settingsManager.isIgnored(app.persistenceIdentifier) to canTap(_:). Optionally also make URLHandler.findApp skip ignored apps for set-device.

## [high] Failed destructive device switch leaves the old tap alive but permanently silent (mutedWhenTapped), invisible to the health monitor

- File: `FineTune/Audio/Engine/ProcessTapController.swift:1395`
- Category: stuck-state
- Description: performDeviceSwitch publishes `_primaryCallbackID = nextCallbackID` (and replaces `primaryLanes`, `_primaryPreferredStereo*`) before the new IO proc is created and started. If AudioDeviceCreateIOProcIDWithBlock or AudioDeviceStart then fails, only `newResources.destroy()` runs and the error is thrown. Nothing restores the previous callback ID, lanes or stereo channels. The old primary aggregate and IO proc stay running with a stale callbackID, so processAudioCallback hits the 'stale callback' guard and memsets the output to zero on every cycle. The old tap is still `.mutedWhenTapped`, so the app's real output is muted and its tapped output is zeros. `activated` is still true and `currentDeviceUIDs` is unchanged. The stale callback still updates `_lastRenderHostTime` before the guard, so the health monitor sees a live tap and never recreates it. The engine only logs 'Failed to switch device'.
- Scenario: A crossfade to a Bluetooth or USB device fails (for example `deviceNotReady` or `secondaryTapFailed`). updateDevices falls back to performDestructiveDeviceSwitch. The new aggregate is created and ready, but AudioDeviceStart or CreateIOProc returns an error because the device is not yet accepting a client. The thrown error is logged and the app (Spotify, say) is silent until the user toggles something that recreates the tap.
- Suggested fix: Assign `_primaryCallbackID`, `primaryLanes` and the preferred stereo channels only after AudioDeviceStart succeeds, immediately before `primaryResources.destroy()`. Alternatively snapshot the old values and restore them in every failure path. Also destroy the new `primaryLanes` set on failure.

## [high] EQ, AutoEQ, master/device EQ and loudness are silently skipped for stereo taps on outputs with more than 2 channels

- File: `FineTune/Audio/Engine/ProcessTapController.swift:1575`
- Category: dsp-correctness
- Description: eqCanProcessStereoInterleaved is (inputChannels == 2 && outputChannels == 2). The common non-stacked case is a stereo tap rendered onto a multichannel device, for example an interface whose preferred stereo pair is channels 3/4. That case goes through the `inputChannels == 2 && outputChannels > 2` branch, and every stereo-only processor is skipped there: per-app EQ, master EQ, device EQ, AutoEQ, loudness leveler and loudness compensation. Only the SoftLimiter still runs. maybeLogEQBypass only logs when the tap itself is not 2 channels, so this case is never reported.
- Scenario: A user sets a headphone AutoEQ profile and a per-app EQ on a 4-channel or 8-channel USB interface whose preferred stereo pair is 3/4. The sliders and profile show as applied, but the output is unprocessed and no log line says so.
- Suggested fix: For the stereo-in, multichannel-out branches, apply the stereo processors on a stereo staging buffer. Either write the gained L/R into a preallocated stereo scratch, run EQ, AutoEQ, loudness and the limiter on it, then scatter it to safeLeft/safeRight. Or run the processors on the channel-pair view with a stride. Also extend the bypass log to cover outputChannels != 2.

## [high] One undecodable field makes loadFromDisk discard the entire settings file

- File: `FineTune/Settings/SettingsManager.swift:1172`
- Category: data-loss
- Description: loadFromDisk decodes the whole Settings struct in a single try. Most nested decoders are strict. AppSettings uses decodeIfPresent on enums (hudStyle, menuBarIconStyle, popupSize, appearance, volumeHotkeyStep), and decodeIfPresent throws when the raw value is unknown. GroupMember requires deviceUID, and appEQSettings, userEQPresets and deviceAutoEQ are decoded without per-entry tolerance. Any one failure falls into the catch block, which sets settings = Settings() (all defaults). The next scheduleSave or flushSync then overwrites settings.json with those defaults. The only copy of the old data is settings.backup.json, and the backup path deletes any previous backup before copying, so a second failure replaces the first backup with the already-reset file.
- Scenario: The user runs a later or experimental build that adds a new HUDStyle case, then goes back to this build. AppSettings decoding throws, so every per-app volume, EQ, group, preset and pin is replaced by defaults. The same happens if a hand-edited file or a partial write gives one OutputGroup member no deviceUID. On the next launch after a second such failure, the backup holds the reset defaults, not the user's real data.
- Suggested fix: Decode the risky leaf fields with try? and a default, as already done for EngineMode, channelMode and appBalance. Decode the arrays and dictionaries (outputGroups, userEQPresets, appEQSettings, deviceAutoEQ) element by element so a bad entry is skipped. Never overwrite an existing backup: use a timestamped backup name, or keep the first one. Do not save over the file until the user has made a real change after a failed load.

## [medium] Catalog refresh can replace a good cached catalog with an empty one and never rebuilds the search index

- File: `FineTune/Audio/AutoEQ/AutoEQFetcher.swift:71`
- Category: data-loss
- Description: refreshCatalogFromGitHub accepts any HTTP 200 response. It parses the text, assigns catalog = entries, and calls saveCatalogToCache without checking that entries is non-empty. If INDEX.md changes format, or a proxy or captive portal returns a 200 page, parseIndexMarkdown returns [], the in-memory catalog is emptied, and the good disk cache is overwritten with []. The cache file now has a fresh mtime, so it will not be refreshed for 7 days. Separately, when the cache is stale, loadCatalog starts the refresh in a detached Task and returns at once. AutoEQProfileManager rebuilds the search index right after that return, so the refreshed catalog is never indexed until the next launch. After a failed first fetch there is also no retry path, because nothing calls refreshCatalogFromGitHub again.
- Scenario: The app is on a captive-portal Wi-Fi with a stale cache. The portal returns a 200 HTML page, the catalog becomes empty, and the search stays empty for a week even after the user reconnects. In the normal stale-cache case, a catalog refresh succeeds but new headphones do not show up in search.
- Suggested fix: Reject empty or implausibly small parse results before assigning or caching. Make the stale-refresh path call rebuildSearchIndex when it finishes (a callback, or an observed catalog change). Give a failed first fetch a retry.

## [medium] AutoEQ catalog ids come from slugify, but entries are deduplicated by lowercased name, so distinct headphones can share an id

- File: `FineTune/Audio/AutoEQ/AutoEQFetcher.swift:244`
- Category: data-integrity
- Description: parseIndexMarkdown deduplicates on entry.name.lowercased(). The id is slugify(name), which turns spaces into '-' and drops all other punctuation. Names that differ only in punctuation or separators therefore stay as separate catalog entries with the same id, for example 'Audio-Technica ATH-M50x' and 'Audio Technica ATH-M50x', or 'X (2020)' and 'X 2020'. Everything downstream is keyed by id. These are profiles[id], catalogEntry(for:) and resolveProfile(for: id), which return the first match. The on-disk cache file fetched/<id>.txt and the stored AutoEQSelection.profileID are keyed the same way.
- Scenario: INDEX.md lists two entries whose names differ only in a hyphen versus a space. The user picks the second. The fetch is cached as <id>.txt. The next lookup by id, or loadCachedProfile, returns whichever profile was cached or resolved first. A device then gets the correction curve of a different measurement or product, and the search results contain duplicate ids.
- Suggested fix: Deduplicate on the slug (the id) rather than on the lowercased name. Alternatively, disambiguate ids by appending a suffix or a hash of relativePath, and keep the cache filename tied to that unique id.

## [medium] A single unreadable imported AutoEQ file stops all later imported profiles from loading

- File: `FineTune/Audio/AutoEQ/AutoEQProfileLoader.swift:22`
- Category: data-loss
- Description: In loadImportedProfiles, the `try String(contentsOf: file, encoding: .utf8)` call sits inside one do/catch that wraps the whole for loop. If any .txt file is unreadable or not valid UTF-8 (a partial copy, or a profile with a Latin-1 byte), the throw leaves the loop. Every profile after it in directory order is skipped, and the function returns only the ones loaded so far. The affected profiles do not appear in search or in per-device selections, and the user gets no error.
- Scenario: The AutoEQ folder holds 10 imported profiles and the 3rd file has a bad byte. Profiles 3 to 10 are missing after every launch. The devices that use them silently lose their correction because resolveProfile cannot find them.
- Suggested fix: Wrap the per-file read and parse in its own do/catch (or use try?) and continue to the next file.

## [medium] Initial device priority list is alphabetical and includes virtual devices, so fallback and reconnect pick the wrong device

- File: `FineTune/Audio/Engine/AudioEngine.swift:163`
- Category: wrong device resolution
- Description: registerNewDevicesInPriority() runs once at startup and appends every output device in deviceMonitor.outputDevices order. That order is sorted by name, and it includes virtual and aggregate devices (BlackHole, Loopback, Teams/Zoom audio, user Multi-Output). On a fresh install the priority list is therefore alphabetical rather than a sensible hardware-first order. resolveHighestPriority then returns the first alive device in that list.
- Scenario: A user has 'BlackHole 2ch', 'MacBook Pro Speakers' and 'Scarlett 2i2', and plays through the Scarlett. When the interface is unplugged or loses power, handleDeviceDisconnected calls reEvaluateOutputDefault(excluding:), which picks 'BlackHole 2ch' (alphabetically first) as the new default, so audio goes into a silent virtual device instead of the speakers. When the interface is plugged back in, macOS auto-switches to it. handleDeviceConnected sees that it is not the 'highest priority' (BlackHole is higher), enters the `!isNewDeviceHigherPriority, currentDefault == deviceUID` branch and calls restoreConfirmedDefault(). That switches back to BlackHole, so BetterTune fights the interface the user just reconnected. The user must open edit mode and reorder to fix it.
- Suggested fix: Seed the priority list in a sensible order. Put the current default first, then physical devices by transport (built-in, USB, Bluetooth, HDMI), with virtual and aggregate devices last. Exclude virtual devices from the automatic fallback in resolveHighestPriority unless the user placed them explicitly.

## [medium] Settings reset leaves performance mode, watchers and input-app taps out of sync with the reset settings

- File: `FineTune/Audio/Engine/AudioEngine.swift:653`
- Category: performance-mode
- Description: handleSettingsReset() calls resetAllSettings(), which replaces appSettings with defaults. That empties performanceModeAutoDeviceUIDs and performanceModeAutoBundleIDs and sets autoDirectInputApps back to true. The handler never calls performanceSettingsChanged() or autoDirectInputAppsChanged(). performanceState keeps its old autoDeviceUIDs and autoBundleIDs. The device listeners from refreshPerformanceWatchers stay on the old devices. The final applyPersistedSettings() returns immediately because performanceState.isActive is still true, so no app is re-tapped. Nothing re-evaluates until some unrelated app-list change or device event fires. If autoDirectInputApps was off before the reset and is now on, taps that already exist on apps capturing input are never released.
- Scenario: The user has a DAW bundle ID in the auto list and performance mode is active because that DAW runs. The user resets all settings. The configuration is now empty, but performance mode stays 'on' and every app stays untapped, with the 'Performance mode · not processed' note, until the DAW quits or another app-list change calls evaluatePerformanceConditions. Separately, with auto-direct previously off, a video-call app that is capturing the mic keeps its live tap after the reset. The setting is now on, but no release happens.
- Suggested fix: At the end of handleSettingsReset, before applyPersistedSettings, call refreshPerformanceWatchers() and evaluatePerformanceConditions(applyExitImmediately: true). Also run the autoDirectInputAppsChanged() on-path so existing taps of input-running apps are released.

## [medium] Setting an app to the group's clock device explicitly returns early and leaves its tap on all group devices

- File: `FineTune/Audio/Engine/AudioEngine.swift:998`
- Category: routing
- Description: In setDevice(for:deviceUID:) the explicit-device branch removes the app from followsDefault and persists the routing. It then does `guard appDeviceRouting[app.id] != deviceUID else { return }`. For a follow-default app on an engaged group, routeFollowsDefaultApps stores appDeviceRouting[pid] = clockUID while the tap is on [clock, other...]. Choosing the clock device explicitly therefore matches the stored routing and returns before any tap update. The tap stays on the whole group set, and the app is no longer in followsDefault.
- Scenario: A group {Speakers, Headphones} is active with the clock on the speakers. The user opens Spotify's device picker and selects 'Speakers' to make it play on the speakers only. The persisted routing and the UI now say Speakers, but the tap keeps playing on both devices. Turning the group off later does not move the app either, since it is not in followsDefault. It keeps playing on the group's devices until the tap is recreated or the app restarts. The same early return applies in any case where the stored routing equals the chosen UID but the tap's device set differs.
- Suggested fix: Only early-return when the tap already plays exactly [deviceUID]. Compare taps[app.id]?.currentDeviceUIDs against [deviceUID], as the follow-default branch already does with `wanted`, instead of comparing only appDeviceRouting.

## [medium] Tap creation paths do not check the ignored/direct list, so URL set-device or multi-device selection can tap a DAW or instrument app

- File: `FineTune/Audio/Engine/AudioEngine.swift:1304`
- Category: direct-list
- Description: Only applyPersistedSettings checks settingsManager.isIgnored. canTap(), used by ensureTapExists and ensureTapWithDevices, checks performance mode and auto-direct but not the ignored (direct) list. setDevice(for:deviceUID:) falls through to ensureTapExists when no tap exists. updateTapForCurrentMode, reached from setDeviceSelectionMode and setSelectedDeviceUIDs, goes through ensureTapWithDevices. setVolume also creates a tap once appDeviceRouting is set. URLHandler.findApp and handleReset use audioEngine.apps, which is the unfiltered process list, so ignored and default-direct apps are reachable by identifier. releaseTap and ignoreApp remove appDeviceRouting, so setVolume alone is harmless. The first setDevice call re-creates the routing entry and then the tap.
- Scenario: Logic Pro, ignored by the default direct rules, is playing. A script or Shortcut runs bettertune://set-device?app=com.apple.logic10&device=<uid>. setDevice persists the routing, sets appDeviceRouting and calls ensureTapExists, which builds a tap and aggregate for Logic. The app is now processed and muted-when-tapped even though it is on the direct list. Later bettertune://set-volume calls keep the tap alive. The tap stays until the app quits, or until performance mode or auto-direct fires.
- Suggested fix: Add `!settingsManager.isIgnored(app.persistenceIdentifier)` to canTap(_:), so every creation path (ensureTapExists, ensureTapWithDevices, recreateTap) is covered. Alternatively, have setDevice and the multi-device setters return early for ignored apps.

## [medium] routeFollowsDefaultApps iterates only the running app list, so taps of paused or transiently absent follow-default apps are never switched and are not re-routed when the app resumes

- File: `FineTune/Audio/Engine/AudioEngine.swift:1424`
- Category: stale-tap
- Description: routeFollowsDefaultApps updates appDeviceRouting for every PID in followsDefault but builds tapsToSwitch from `apps`, which is processMonitor.activeApps. activeApps contains only processes whose readProcessIsRunning() is true (AudioProcessMonitor.refresh), so a paused or idle app is absent while its tap is still alive during the 30 s stale-cleanup grace (cleanupStaleTaps keeps its appliedPIDs and followsDefault entries). Its tap stays on the old device or set while appDeviceRouting claims the new one. When the app resumes, applyPersistedSettings skips it because `appliedPIDs.contains(app.id)`. The comment in cleanupStaleTaps wrongly assumes routeFollowsDefaultApps already handled it. The group toggle, group member loss and default changes all go through this function, so group fan-out and fan-in are affected too. handleDeviceDisconnected already iterates `taps` for this reason.
- Scenario: Spotify is paused, so it drops out of activeApps while its tap is retained. The user unplugs the default USB DAC, or switches the default from the DAC to the speakers, or turns an output group on or off. routeFollowsDefaultApps skips Spotify's tap. Within 30 s the user presses play. The app is in appliedPIDs, so nothing re-routes it, and audio plays through the old device (or a dead aggregate after an unplug, which is silence) while the UI shows the new device. This lasts until the next default change or until the tap is recreated.
- Suggested fix: Build tapsToSwitch from `taps` (for pid in followsDefault, let tap = taps[pid], tap.currentDeviceUIDs != targetUIDs) and use tap.app instead of looking the app up in `apps`. Optionally also re-check the tap's device set in applyPersistedSettings even for appliedPIDs.

## [medium] Pinned apps displaced by a disconnect go to the highest-priority device, not the current default, while being labelled 'following default'

- File: `FineTune/Audio/Engine/AudioEngine.swift:1506`
- Category: routing
- Description: In handleDeviceDisconnected the fallback is resolveHighestPriority(excluding: deviceUID), not the current macOS default. For a tap whose device disconnected, the code sets appDeviceRouting[app.id] = fallback.uid, inserts the app into followsDefault, and switches the tap to the fallback. When the disconnected device was not the default, the caller does not call reEvaluateOutputDefault, and the group handler's routeFollowsDefaultApps has already run before this loop. The app is therefore marked as following the default but plays on a different device than the default or the active group's clock.
- Scenario: Priority order is [Speakers, USB DAC, Headphones]. The user chose Headphones, so the default is Headphones. Spotify is pinned to the USB DAC. The DAC is unplugged, and Spotify moves to Speakers, the highest-priority alive device. It shows 'System Audio' but plays on the speakers while the default is Headphones. If an output group is active (default = clock), the displaced app plays on one device and never joins the group, since routeFollowsDefaultApps already ran. The mismatch persists until the next default change. routeFollowsDefaultApps exits early only when routing equals the target, and here it does not.
- Suggested fix: For apps that fall back to follow-default, target the current alive default if it is not the disconnected device, using followDefaultOutputUIDs(defaultUID:) so a group is honoured. Use the priority fallback only when the disconnected device was the default, as reEvaluateOutputDefault will do. Alternatively call routeFollowsDefaultApps(to: currentDefault) after displacing apps.

## [medium] Editing an active group that is running degraded (required member missing, policy continueWithRemaining) turns the group off

- File: `FineTune/Audio/Engine/AudioEngine.swift:2319`
- Category: group-state
- Description: With onMemberLoss == .continueWithRemaining (the default), losing a member keeps the group active on the remaining devices (handleGroupMemberDisconnected only clears it when `lostRequired` is true, which needs .deactivate). isRequired defaults to true on every member. saveOutputGroup, which runs for any edit of the active group, tests `isOutputGroupAvailable(group)`, and that returns false whenever any required member is disconnected. The degraded-but-intentionally-continuing group is therefore cleared with reason .unavailable and the 'turned off because a device disconnected' notification. The same inconsistent test is used by restoreActiveOutputGroup on launch, so a group left running degraded is dropped at the next launch.
- Scenario: Group [Speakers, Headphones] has defaults (all members required, continueWithRemaining). Headphones are unplugged and the group keeps playing on the speakers as designed. The user opens the group editor and renames the group or toggles includeSystemSounds, or the editor saves after a slider change. saveOutputGroup finds the group unavailable and calls clearActiveGroup(.unavailable). The group is off and the user gets a spurious 'device disconnected' alert. When the headphones return, autoActivate may bring it back, but an edit made while a device is missing always kills the group.
- Suggested fix: In saveOutputGroup (and restoreActiveOutputGroup), keep the group active when the clock resolves and either onMemberLoss == .continueWithRemaining or the group is already active. Only clear when resolvedClockUID is nil, or when a required member is missing and the policy is .deactivate. Use the same predicate as handleGroupMemberDisconnected.

## [medium] Input device disconnect overrides the default input even when Lock Input Device is off

- File: `FineTune/Audio/Engine/AudioEngine.swift:2764`
- Category: fights-audio-interface
- Description: handleInputDeviceDisconnected() calls reEvaluateInputDefault(excluding:) whenever the disconnected device was the default input. It does this before checking lockInputDevice. handleInputDeviceConnected, handleDefaultInputDeviceChanged and the startup path are all gated on lockInputDevice, which is off by default. Disconnect is the one path that still sets the system default input to the top of the priority list. That list can contain Bluetooth headsets.
- Scenario: The user has lock off, which is the safety default. They unplug or power-cycle a USB audio interface that is the default input. BetterTune calls setDefaultInputDevice on the highest-priority alive input. If that device is AirPods or another Bluetooth headset, macOS switches the headset to HFP/SCO. Output drops to 16-24 kHz, and the sample-rate listener recreates every tap. macOS would have fallen back to the built-in mic instead. The same applies when the interface briefly drops and returns, for example on a USB hiccup or bus power cycle.
- Suggested fix: Gate the wasDefaultInput override on settingsManager.appSettings.lockInputDevice. The priority fallback should apply only when the lock feature is enabled. Alternatively, never auto-pick Bluetooth transports in this fallback.

## [medium] Clicking 'Turn off performance mode' while an auto condition holds it on silently sets manual mode, so it stays on after the condition clears

- File: `FineTune/Audio/Engine/AudioEngine.swift:2911`
- Category: performance-mode
- Description: togglePerformanceMode() flips only performanceState.manual. The header button and the hotkey decide label and icon from isPerformanceModeActive (manual OR auto) but toggle the manual flag. When performance mode is on only because of an auto condition (device in use or app running), the button reads 'Turn off performance mode'. Clicking it sets manual=true. State stays active, so nothing visibly changes. Once the auto condition clears, manual keeps performance mode on, and BetterTune never processes audio again until the user toggles twice. setPerformanceMode(false) is a no-op in the same situation, so the URL path is not affected.
- Scenario: A DAW listed under auto bundle IDs is running, so performance mode is on. The user clicks the guitar button labelled 'Turn off'. manual becomes true and the UI looks unchanged. The user quits the DAW. The auto condition clears, but manual=true holds performance mode on, and all apps stay untapped with no auto indication. The same happens with the Toggle Performance Mode hotkey.
- Suggested fix: Make toggle act on the visible state. If the state is active and only auto conditions hold it, either do nothing and show 'held by <reason>', or treat the click as an explicit manual override. Otherwise set manual = !isActive. Give the button a distinct state for auto-held mode instead of the toggle label.

## [medium] Performance mode can get stuck on because apps playing directly keep the device 'running somewhere'

- File: `FineTune/Audio/Engine/AudioEngine.swift:2944`
- Category: performance-mode
- Description: Once performance mode is active, all taps are released and own taps are empty, so usedByOwnTaps is empty. Any ordinary app (browser, Music) that now plays directly to the configured device makes kAudioDevicePropertyDeviceIsRunningSomewhere true. autoDeviceUIDs never clears, so the exit never happens even after the instrument or DAW has stopped.
- Scenario: The interface is configured as an auto device. A DAW opens it and performance mode enters. The DAW is closed, but Spotify keeps playing to the interface directly. The device still reports running, so performance mode stays on indefinitely (until all audio stops), and Spotify's volume and EQ stay bypassed.
- Suggested fix: Decide external use per process, excluding processes that are only ordinary output apps BetterTune would tap. At minimum, ignore running state caused by output-only processes and trigger on input or non-listed processes.

## [medium] Health monitor never starts if performance mode is already active at launch

- File: `FineTune/Audio/Engine/AudioEngine.swift:2992`
- Category: performance-mode
- Description: enterPerformanceMode only sets healthMonitorPausedForPerformance when healthMonitorTask != nil. In start() (and the permission-granted path at ~335), startPerformanceSafety() runs before the health monitor is started. If an auto condition is already true at launch, performance mode is entered while healthMonitorTask is still nil, so the paused flag stays false. start() then skips startHealthMonitor() because performanceState.isActive. exitPerformanceMode only restarts the monitor when the flag is set.
- Scenario: Launch BetterTune with a configured DAW bundle already running (or the manual state restored). Performance mode enters during start(). Later the DAW quits and performance mode exits, taps are recreated, but startHealthMonitor() is never called. Dead or stalled taps are never recovered for the rest of the session.
- Suggested fix: In exitPerformanceMode, start the health monitor whenever permission is authorized and healthMonitorTask == nil, instead of relying on healthMonitorPausedForPerformance. Or set the flag unconditionally in enterPerformanceMode.

## [medium] invalidate() frees secondary processors and lanes while the secondary IO proc is still running (async teardown)

- File: `FineTune/Audio/Engine/ProcessTapController.swift:1014`
- Category: use-after-free
- Description: invalidate() calls `secondaryResources.destroyAsync()`, which returns immediately and leaves AudioDeviceStop/DestroyIOProcID to a background queue. It then runs endInvalidation() synchronously. That sets `secondaryEQProcessor`, `secondaryAutoEQProcessor`, `secondaryLoudnessCompensator`, `secondaryLoudnessEqualizerProcessor`, `secondaryMasterEQProcessor`, `secondaryDeviceEQProcessor` and `secondaryLanes` to nil, releasing the objects, including the LaneSet delay buffers. The HAL thread may be inside processAudioCallback and may already have passed the callbackID check, which beginInvalidation zeroes without waiting for the callback. It loads these references without a lock, so the load-then-retain can race with the release. promoteSecondaryToPrimary explicitly defers the same frees by 0.5s for exactly this reason. invalidate() and the deinit path do not.
- Scenario: The user switches an app's output device, which starts a crossfade (50 to 700 ms of dual-IOProc time). During the crossfade the app quits, performance mode turns on, or the app is ignored or auto-directed. The engine calls tap.invalidate(). The main thread nils the secondary lanes and EQ objects while the secondary IO proc is mid-buffer, which causes an RT use-after-free or crash. invalidateAsync is safe because it frees only after the awaited destroy.
- Suggested fix: In invalidate(), keep the secondary processors and lanes alive until the destroyAsync completion handler runs, or hand them to a delayed release as in promote. Alternatively have endInvalidation() skip clearing them and let the owner release them in the completion.

## [medium] Crossfade promotes the secondary tap after the timeout even if it never rendered a buffer, destroying the working primary

- File: `FineTune/Audio/Engine/ProcessTapController.swift:1099`
- Category: stuck-state
- Description: The wait loop in performCrossfadeSwitch runs while progress is incomplete or warm-up is incomplete, but it stops after timeoutMs (150 ms, or 450 ms for Bluetooth). On timeout the code forces crossfadeState.progress = 1.0 and does not check isWarmupComplete or secondarySamplesProcessed. The 'Verify secondary tap is valid' guard only checks that the aggregate ID and deviceProcID are non-nil, which is always true after createSecondaryTap succeeds. The code then runs destroyPrimaryTap() and promoteSecondaryToPrimary(). The primary tap is the only one that was actually delivering audio.
- Scenario: The user switches to a device whose aggregate starts slowly, such as a USB DAC, a Bluetooth device in the middle of a profile change, or a heavily loaded system. The secondary IO proc has not produced about 2048 samples within 50 ms + 150 ms. The old working aggregate is destroyed and the never-started secondary is promoted. The old tap was mutedWhenTapped and is now gone, and the secondary tap mutes the app's own path but delivers nothing. The app is silent until the health monitor notices after at least 3 consecutive misses, which takes about 6 to 8 s, and recreates the tap. The hasRecentAudioCallback check cannot warn earlier, because _lastRenderHostTime is stale.
- Suggested fix: After the loop, require crossfadeState.isWarmupComplete (or secondarySamplesProcessed > 0) before promoting. If the secondary has not rendered, throw CrossfadeError.secondaryTapFailed so the defer cleans up and the caller falls back to the destructive switch. Alternatively, extend the wait until the secondary has rendered, with a hard cap.

## [medium] Crossfade secondary AutoEQ processor ignores the user's preamp-off setting, so any device switch re-enables the preamp

- File: `FineTune/Audio/Engine/ProcessTapController.swift:1178`
- Category: state-loss
- Description: createSecondaryTap builds a fresh AutoEQProcessor and copies only the profile (secAutoEQ.updateProfile(autoEQProcessor?.currentProfile)). It never copies the preamp flag. AutoEQProcessor._preampEnabled defaults to true, and updateProfile bakes that flag into _preampGain when it runs. promoteSecondaryToPrimary then makes this processor the live one. AudioEngine.applyAutoEQToTap, which runs after each switch, only calls updateAutoEQProfile and never calls setAutoEQPreampEnabled, so nothing corrects it. The preamp state is restored only when the user toggles it again or the tap is recreated, because activate() passes initial.autoEQPreampEnabled.
- Scenario: The user turns AutoEQ preamp off (settingsManager.autoEQPreampEnabled == false) and uses a headphone AutoEQ profile with a large negative preamp, for example -6 dB. They then switch the app's output device, or a follow-default app is re-routed by a default-device change or a tap-source refresh. The crossfade promotes a secondary AutoEQProcessor with _preampEnabled == true, so the profile's -6 dB preamp is applied again. The app is suddenly about 6 dB quieter, or the AutoEQ sound changes, while the UI still shows preamp off. The destructive-switch path keeps the old processor, so only crossfade switches trigger this.
- Suggested fix: In createSecondaryTap, call secAutoEQ.setPreampEnabled(...) with the current preamp setting before secAutoEQ.updateProfile(...). Either store the flag in ProcessTapController, set from activate() and setAutoEQPreampEnabled(), or expose it from AutoEQProcessor. The setting should be copied the same way the profile is.

## [medium] Crossfade device switch silently resets the AutoEQ preamp-bypass setting

- File: `FineTune/Audio/Engine/ProcessTapController.swift:1180`
- Category: dsp-state
- Description: createSecondaryTap builds a fresh AutoEQProcessor and only copies the profile (secAutoEQ.updateProfile(profile)). The processor's private _preampEnabled defaults to true and is never copied from the primary. The secondary becomes the primary on promotion. After that, setPreampEnabled is only called from AudioEngine.setAutoEQPreampEnabled (a user toggle) and from activate(). The engine's later updateAutoEQProfile calls do not touch it. So the user's 'preamp off' choice is lost after any crossfaded device switch.
- Scenario: The user turns the AutoEQ preamp off (autoEQPreampEnabled=false, relying on the limiter) with an AutoEQ profile whose preamp is -8 dB. They change the app's output device with a crossfade. The new primary starts with _preampGain = 10^(-8/20) ≈ 0.4. Output drops about 8 dB even though the UI still shows the preamp as bypassed. It stays that way until they toggle the setting twice.
- Suggested fix: Make the preamp flag readable (e.g. a public preampEnabled accessor). In createSecondaryTap, call secAutoEQ.setPreampEnabled(...) with the primary's value (or settingsManager.autoEQPreampEnabled) before updateProfile(profile).

## [medium] Destructive switch overwrites user volume changes made during the switch and restores a stale or zero volume if switches overlap

- File: `FineTune/Audio/Engine/ProcessTapController.swift:1322`
- Category: race
- Description: performDestructiveDeviceSwitch snapshots `originalVolume = _volume`, sets `_volume = 0`, and about 350 ms later ramps `_volume = originalVolume * i/10`. AudioEngine.setVolume writes `tap.volume` directly during that window and the switch then overwrites it with the old value. The engine's stored volume and the live tap diverge. Nothing serialises updateDevices, recreateForOutputRateChange and refreshTapSource. They are launched from independent Tasks (setDevice, routeFollowsDefaultApps, handleDeviceDisconnected/Connected, handleOutputDeviceSampleRateChanged). A second destructive switch that starts while the first is between `_volume = 0` and the ramp captures `originalVolume = 0` and ramps to 0. Most updateDevices callers re-run applyTapOutputState afterwards and heal this. recreateForOutputRateChange (called directly by handleOutputDeviceSampleRateChanged) and refreshTapSource callers do not. If the calling Task is cancelled during the settle or ramp sleeps, `_volume` is left at a partial value because only `_forceSilence` is reset in the defer.
- Scenario: A Bluetooth headset reconnects and switches to SCO. A destructive switch from the disconnect and fallback path overlaps recreateForOutputRateChange for the same PID. The rate path snapshots `_volume == 0` and finishes last. The app stays at volume 0 with the slider still showing the old value, until the user touches the slider.
- Suggested fix: Serialise all switch and recreate operations per tap (a single in-flight task or an async mutex). Restore from the engine's current `_volume` target rather than a stale snapshot, and use a separate output-gain multiplier for the silence dip instead of overwriting `_volume`. Reset the volume in the defer on cancellation.

## [medium] A shared EQ/AutoEQ/loudness processor and the volume ramp are run once per output buffer, so state advances twice for the same audio

- File: `FineTune/Audio/Engine/ProcessTapController.swift:1534`
- Category: dsp-correctness
- Description: processMappedBuffers loops over every output buffer. For each buffer it runs the same eqProc, masterEQProc, deviceEQProc, autoEQProc, loudness processors and the same `inout currentVol` ramp. The tap is mapped onto each buffer, and each buffer covers the same time span. The biquad delay state ends buffer 1 at time T+N, then buffer 2 starts filtering the time T..T+N signal with that state. This causes a discontinuity (click or low-frequency thump) at the start of every second buffer on every callback. The loudness leveler detector and the K-weighting state also see each block twice. currentVol keeps ramping across buffers, so the later buffer gets a different (faster-ramped) gain trajectory than the first.
- Scenario: A single hardware output with two output streams (a stacked aggregate with outputBuffers.count == 2, e.g. an interface or HDMI device that exposes two streams) with stereo tap, stereo buffers and EQ enabled. Buffer index 1 is filtered with state from the end of buffer 0, so it clicks every IO cycle. Moving the volume slider also gives the two streams different gains during the ramp.
- Suggested fix: Process the EQ chain once on a staging stereo buffer, then copy to every output buffer. Alternatively use per-output-buffer processor instances. Snapshot currentVol before the loop and reuse the same ramp for every buffer, writing it back once after the loop.

## [medium] Stereo tap on a 1-channel output device plays only the left channel

- File: `FineTune/Audio/Engine/ProcessTapController.swift:1632`
- Category: channel-mapping
- Description: processMappedBuffers handles 2 to more than 2, 1 to more than 1 and equal channel counts. Every other combination goes to the generic else branch, which copies min(in,out) channels. For a stereo input and a 1-channel output this copies channel 0 only, so the right channel is dropped and there is no (L+R)/2 downmix. The stereo mixdown tap is the default tap type and is used whenever there is no stream-specific tap. The lane path downmixes a mono stream (left==right gives (l+r)*0.5), so the two paths disagree.
- Scenario: An app is routed to a mono output device (e.g. a Bluetooth headset in HFP mode, or a mono USB speaker) through a mixdown tap. The aggregate presents a 1-channel output buffer. A track with content only in the right channel, or a hard-panned mix, is silent or missing parts. Content is lost, not just quieter.
- Suggested fix: Add a branch for inputChannels >= 2 and outputChannels == 1 that writes (L+R)*0.5*gain. Alternatively, in the generic branch, downmix when outputChannels < inputChannels.

## [medium] Media key 'Retry' button is a no-op once the tap is marked offline

- File: `FineTune/Audio/Keys/MediaKeyMonitor.swift:135`
- Category: event-tap-lifetime
- Description: The offline card's Retry button only calls mediaKeyMonitor.reconcile(). With media keys enabled and Accessibility trusted, reconcile() calls start(), and start() returns immediately on guard tap == nil because the old tap object is still stored. The wasOffline flag is computed from tap == nil, so it is false and the ghost-tap probe is not re-armed. mediaKeyStatus.isOffline is never cleared on this path. handleTapDisabled's second-disable branch leaves the tap disabled, and the ghost-tap probe also marks offline with the tap still set. Neither path tears the tap down.
- Scenario: The kernel disables the tap twice within 5 s (for example after a main-thread stall), or the ghost-tap probe finds the tap disabled after wake. The Shortcuts tab shows the offline card. The user clicks Retry and nothing changes. The card stays, the tap stays disabled, and the volume keys pass through to the native HUD. The only workaround is toggling media-key control off and on, or relaunching the app.
- Suggested fix: In reconcile(), when isOffline is true and tap != nil, call stop() and then start(), and re-arm the ghost-tap probe. Alternatively have the Retry action call a new retry() method that does stop(), start() and armGhostTapProbe().

## [medium] LoudnessEqualizer detector state is permanently poisoned by a single NaN/Inf input sample

- File: `FineTune/Audio/Loudness/LoudnessDetector.swift:66`
- Category: numeric
- Description: LoudnessEqualizer.process feeds raw input through KWeightingFilter (an IIR) and then LoudnessDetector.ingest, which keeps an incremental runningSquareSum (Float). One NaN or Inf in the mono sidechain makes the K-filter state NaN, and runningSquareSum becomes NaN. runningSquareSum -= ringBuffer[i] never recovers, because NaN minus anything stays NaN. meanSquareToDb uses Swift.max(NaN, 1e-12), which returns NaN. The smoothed level, the desired gain, the smoothed gain and currentLinearGain are therefore all NaN forever. Output is NaN for the lifetime of the instance, which is only replaced by a settings change or device switch. Unlike BiquadProcessor, LoudnessEqualizer has no non-finite safety net, and SoftLimiter passes NaN through. If the per-app EQ is disabled or flat, nothing upstream scrubs the tap input.
- Scenario: An app emits a single Inf/NaN sample (a decoder glitch or a plugin blow-up) while the leveler is on and the EQ is bypassed. Audio goes silent or garbage until the user toggles the leveler or switches device. The running-sum approach also carries rounding drift, which leaves a residual floor after loud passages.
- Suggested fix: Sanitize the mono sidechain before the filter, e.g. `guard mono.isFinite else { treat as 0 }`. Detect a non-finite runningSquareSum or smoothedLevel and call reset(). Also guard the applied gain with `linearGain.isFinite`. Consider recomputing the sum per hop, or using Double, to remove drift.

## [medium] System-sound follow-default flag is cleared by a notification race with the default-output listener

- File: `FineTune/Audio/Monitors/DeviceVolumeMonitor.swift:136`
- Category: missed-or-misordered-events
- Description: handleSystemDeviceChanged() refreshes only the system device, then compares systemDeviceUID against the cached defaultDeviceUID. The default-output and system-output HAL listeners are separate, and each hops through its own Task. HAL does not guarantee their order. When macOS moves default and system output together, the system notification can be handled first. The cached default is still the old device then, so stillFollowing is false.
- Scenario: System sounds follow the default output, and the user plugs in USB headphones or picks another output in the menu bar. If the system-device notification is handled before the default-device notification, systemDeviceUID becomes B while defaultDeviceUID is still A. The code sets isSystemFollowingDefault = false and persists it via settingsManager.setSystemSoundsFollowDefault(false). When handleDefaultDeviceChanged runs afterwards, it skips the sync because the flag is now false. The user's follow-default setting is silently lost, and alerts stay on the old device from then on.
- Suggested fix: Call refreshDefaultDevice() at the start of handleSystemDeviceChanged(). Or read the live default device UID for the comparison instead of the cached value. Optionally defer the 'externally changed' decision by one runloop turn.

## [medium] Re-reading the default after the callback swallows our own echo, which then blocks real default changes and reverts them

- File: `FineTune/Audio/Monitors/DeviceVolumeMonitor.swift:577`
- Category: echo suppression / missed event
- Description: When isSystemFollowingDefault is true (the default), handleDefaultDeviceChanged calls refreshDefaultDevice() again after onDefaultDeviceChanged, because the engine may have overridden the default inside the callback. setDefaultDevice is synchronous, so that re-read already returns the overridden UID and updates the cached defaultDeviceUID. The HAL notification caused by the engine's own set arrives afterwards. It sees oldUID == newUID and never calls onDefaultDeviceChanged, so the engine's outputEchoTracker entry (added in restoreConfirmedDefault/reEvaluateOutputDefault) is never consumed. This is a different path from the already-reported setDefaultOutputDevice no-change echo.
- Scenario: AirPods connect and macOS switches the default to them. The engine's pendingAutoSwitch handler calls restoreConfirmedDefault(), which sets the default back to the Scarlett interface and registers echo(Scarlett). The monitor re-reads the default and gets Scarlett, then swallows the echo notification. For the next 2 s hasPending is true, so a genuine change by the user to another device Z in Control Center hits 'Skipping followsDefault routing — echo pending' and apps do not follow. When the echo times out, onTimeout calls restoreConfirmedDefault(), and because lastConfirmedDefaultUID is still the interface, it forces the default back, undoing the user's choice.
- Suggested fix: Do not let the monitor consume or hide the echo by updating its cache from a re-read. Either refresh defaultDeviceUID only from notifications, or have the engine report whether it overrode the default and tell it to treat the next same-UID notification as the echo. A simpler option is to have DeviceVolumeMonitor call a separate onDefaultEcho(uid) hook when the notification UID equals the cached UID after an override.

## [medium] New device's volume and mute are read after the connect callbacks, so taps and lanes get gain 1.0 and nothing corrects it

- File: `FineTune/Audio/Monitors/DeviceVolumeMonitor.swift:1049`
- Category: missed-event / ordering
- Description: DeviceVolumeMonitor only learns about a new output device through withObservationTracking on deviceMonitor.outputDevices. The onChange handler just enqueues a Task. AudioDeviceMonitor.handleDeviceListChanged() calls refresh() and then, synchronously in the same main-actor turn, invokes onDeviceConnected, so the engine's handleDeviceConnected runs before that Task has called refreshDeviceListeners()/readAllStates(). volumes[newID] and muteStates[newID] are therefore still empty, and outputProcessingGain and applyTapOutputState fall back to `?? 1.0`. readOneState() also never fires onVolumeChanged or onMuteChanged, so nothing pushes the real values into taps built in that window.
- Scenario: An HDMI display or USB interface with no CoreAudio volume control uses the software tier and has a saved volume of 20%. The user has a multi-device app that includes it. The device reconnects, and handleDeviceConnected sets needsFullApply, which runs applyPersistedSettings() -> ensureTapWithDevices() -> applyTapOutputState()/tapInitialState()/laneSettingsMap() synchronously. The lane gain is computed from outputProcessingGain, which returns volumes[id] ?? 1.0, so the lane plays at 100% instead of 20%. tap.currentDeviceVolume stays 1.0, which also skews loudness compensation. The wrong gain stays until the user next moves the device volume, because the later volume read fires no callback. Group joins (handleGroupDeviceConnected -> routeFollowsDefaultApps -> prepareLanes) also start their lanes at gain 1.0 for the length of the crossfade.
- Suggested fix: Make DeviceVolumeMonitor sync its listeners and read states before the connect callbacks run. For example, give AudioDeviceMonitor an onDeviceListRefreshed hook that DeviceVolumeMonitor.refreshDeviceListeners() is wired to, called at the end of refresh() and before onDeviceConnected. Alternatively, have readOneState fire onVolumeChanged/onMuteChanged when a value is first populated or changes, so taps get corrected.

## [medium] Device-in-use auto condition is blind to external use whenever any BetterTune tap plays through that device

- File: `FineTune/Audio/Safety/PerformanceModeState.swift:43`
- Category: performance-mode
- Description: externallyUsedDevices drops every configured device that any own tap uses, on the assumption that the tap's aggregate makes the device report running-somewhere. This also hides real external use. The default direct apps, input-capturing apps and DAWs all play to the same device as the tapped apps.
- Scenario: The interface is configured as an auto device and Chrome or Music is tapped on it. The user opens Logic or an amp sim, which are direct apps and so untapped. The device was already counted as own-tap-used, so autoDeviceUIDs stays empty and performance mode never engages. Taps stay on the interface while the instrument plays. Only the bundle-ID condition catches it.
- Suggested fix: Detect external use per process instead of per device. For example, check whether any process other than BetterTune's tap/aggregate is running output on the device via kAudioProcessPropertyDevices and IsRunningOutput. Or subtract only the contribution of BetterTune's own aggregates.

## [medium] Non-finite Float in settings makes JSONEncoder fail, and every later save is silently skipped

- File: `FineTune/Settings/SettingsManager.swift:1190`
- Category: data-loss
- Description: scheduleSave encodes with `try? JSONEncoder().encode(snapshot)` and returns when it gets nil. The default JSONEncoder throws on NaN or infinity in any Float. The load side already filters non-finite appVolumes, but the setters store raw values: setVolume (257), setEQSettings (320, bandGains), and the per-device setters for EQ and AutoEQ. One NaN anywhere in the snapshot makes every later debounced save fail without any log. flushSync only logs at the error level. The in-memory state keeps working, so the user sees nothing wrong until a relaunch brings back old data.
- Scenario: A slider or EQ code path produces NaN, for example 0/0 in a drag calculation or a division by zero in a band normalisation, and calls setEQSettings or setVolume. From then on no change to any app or device is saved in that session. After quitting, flushSync fails the same way and the user loses the whole session's changes.
- Suggested fix: Sanitise Floats in the setters (isFinite check plus clamp), as setMasterVolume and the balance setters already do. Set JSONEncoder.nonConformingFloatEncodingStrategy to .convertToString, or log the encode failure. Keep the last good snapshot.

## [medium] URL set-device routes an app to an unvalidated device UID (including empty string) and persists it

- File: `FineTune/Utilities/URLHandler.swift:302`
- Category: url-validation
- Description: handleSetDevice takes the raw `device` value and calls audioEngine.setDevice(for:deviceUID:) with no check that the device exists, is connected, or is non-empty. It reads `queryItems.first(where: { $0.name == "app" })?.value` directly, so `device=` yields "" (the non-empty check in value(of:) is not used). AudioEngine.setDevice then removes the app from followsDefault, persists the routing with settingsManager.setDeviceRouting, and sets appDeviceRouting. If the app has a tap, updateDevices(to: [bogus]) fails and is only logged, so the persisted and in-memory routing state says the bogus device while the tap stays on the old one. If the app has no tap, ensureTapExists fails the same way. The popup UI only offers connected devices, so this is a URL-only bypass. set-output?device= does validate, so the two URL actions are inconsistent.
- Scenario: Open `bettertune://set-device?app=com.spotify.client&device=` or `device=nonexistent`. Spotify stops following the system default and its persisted routing becomes the invalid UID. It keeps playing on the previous device or goes silent, and the same invalid routing is restored on every relaunch until the user re-picks a device in the popup.
- Suggested fix: Before calling setDevice, require a non-empty UID and check that deviceMonitor.device(for:) exists and is alive. Otherwise log and return. Use the lowercased, non-empty value(of:) helper for app/device.

## [medium] URL reset leaves boost in place, so a boosted app stays at up to 4x after 'reset to 100%'

- File: `FineTune/Utilities/URLHandler.swift:324`
- Category: url-handling
- Description: handleReset sets volume 1.0 and mute false for each app, active or inactive. It never resets boost to .x1. BetterTune's set-volumes now accepts 101-400 and sets a boost tier, so reset can no longer restore a normal level. The effective gain is volume * boost, so the app stays loud after a reset meant to restore a safe 100%.
- Scenario: Run `bettertune://set-volumes?app=X&volume=400`, then `bettertune://reset?app=X` (or plain `bettertune://reset`). Volume shows 100% and the app is unmuted, but it still plays at 4x gain. This risks clipping and a loud blast on a reset.
- Suggested fix: In both the active and inactive paths of handleReset, also call setBoost(for:to: .x1) and setBoostForInactive(identifier:to: .x1).

## [medium] Delay slider scroll wheel does not accumulate: the monitor keeps a stale binding

- File: `FineTune/Views/Groups/GroupControls.swift:127`
- Category: state-desync
- Description: DelayControl builds scrollBinding as Binding(get: { delayMs }, set: { onChange(...) }). The getter captures the DelayControl struct value from the body evaluation that was current when the pointer entered the slider. DelayScrollModifier.install() runs once on hover-in. It installs an NSEvent local monitor whose closure keeps that old modifier and its binding until hover-out. Every scroll event then reads `var value = delayMs` through the stale getter, which always returns the delay from hover start (D0). The closure computes D0 plus one step and writes it. Later notches write the same D0 plus one step again, because the view re-rendering with the new delay never reaches the already-installed monitor.
- Scenario: In the popup's expanded group member panel, or in Settings > Output Groups > Device Alignment, hover the Delay slider and scroll 10 notches (0.1 ms each). The delay moves by one step only, from 0.00 to 0.10 ms, and stays there for the rest of the hover. It only moves again after the pointer leaves and re-enters. Shift and Option fine steps behave the same way. The scroll path never sets `dragPosition`, so nothing else makes the getter live.
- Suggested fix: Make the monitor read live state. For example, keep the latest delay and sampleRate in a reference-type box, updated from body or onChange(of: delayMs), and have the monitor read from it. Alternatively accumulate into a local variable inside the monitor and flush it to the binding. Do not rely on a Binding built from a View's `let` properties inside a long-lived event monitor.

## [medium] Leaving edit mode by tab switch, Settings or app deactivation leaves the device lists stale

- File: `FineTune/Views/MenuBarPopupView.swift:1105`
- Category: state-desync
- Description: sortedDevices and sortedInputDevices are memoized @State. They are only rebuilt by updateSortedDevices() and updateSortedInputDevices(). toggleDevicePriorityEdit() calls them on exit, but exitEditModeSaving() does not. exitEditModeSaving() is the exit path used by onChange(showingInputDevices), didResignActive and openSettingsWindow. It persists the new priority order and hidden flags to SettingsManager but never recomputes the memoized lists. Nothing else observes the priority order or the hidden set, so the lists stay stale until outputDevices, inputDevices or defaultDeviceID next changes.
- Scenario: Open the popup and click the pencil. Drag a device to the top and hide another device with the eye. Then click the mic tab, or click Settings, or Cmd-Tab away. Edit mode ends and the order is saved. Return to the Output tab. The rows still show the old order and the just-hidden device is still listed. The popup disagrees with the saved priority, so the default-device fallback order, the menu bar icon and keyboard navigation use the new order while the UI shows the old one. The wrong order persists until a device is plugged in or the default changes.
- Suggested fix: Call updateSortedDevices(), updateSortedInputDevices() and syncNavOrder() inside exitEditModeSaving(). Alternatively, have toggleDevicePriorityEdit() delegate its exit branch to exitEditModeSaving() so there is one exit path.

## [medium] After a scroll-wheel change the volume slider keeps a sticky override and ignores later external changes

- File: `FineTune/Views/Rows/AppRowControls.swift:39`
- Category: state-desync
- Description: sliderBinding's setter stores `dragOverrideValue = newValue`. sliderValue then prefers that override over the real gain. The override is cleared only in LiquidGlassSlider's onEditingChanged(false), which fires at the end of a drag. The scroll-wheel path (`.scrollWheelStep(sliderBinding, ...)`) writes through the same setter but never triggers onEditingChanged, so the override stays set indefinitely. From then on the slider, the percentage and the mute icon follow the stale override instead of the `volume` prop. BetterTune's OutputGroupRow master slider (OutputGroupsSection.swift:287 and :347) has the same pattern.
- Scenario: Scroll over an app row's slider to 30%. Then change that app's volume by another route: Up/Down/Left/Right keys in the popup (adjustVolume), a per-app hotkey, a URL command, or a settings reset. The engine volume changes, but the row keeps showing 30% (and the mute icon follows 30%) until the user drags the slider once. For the group row, changing the master volume by hotkey or media key after scrolling its slider leaves the displayed master volume stale.
- Suggested fix: Clear the override when scroll-driven changes end, or drop it whenever the incoming `volume` or `masterVolume` prop changes. For example, add onChange(of: volume) { dragOverrideValue = nil } guarded by 'not currently dragging'. Alternatively mirror DeviceRow, which keeps a @State slider value and syncs it from the prop with onChange.

## [low] AutoEQ preamp gain changes in one step with no ramp

- File: `FineTune/Audio/AutoEQ/AutoEQProcessor.swift:114`
- Category: gain-ramp
- Description: preProcess multiplies the buffer by _preampGain with a single vDSP_vsmul. updateProfile and setPreampEnabled overwrite _preampGain instantly. LoudnessCompensator ramps its own pre-gain over 2048 frames to avoid exactly this click, but AutoEQ does not. The filter state is deliberately not reset on a profile change, so nothing smooths the transition.
- Scenario: The user toggles 'AutoEQ preamp' or switches between profiles with different preamps (-3 dB to -9 dB is typical). The level changes by that amount between two adjacent samples while audio is playing, which is heard as a click or pop. This is worse for lane/device AutoEQ because it runs at the end of the chain.
- Suggested fix: Track an applied preamp value on the audio thread and ramp linearly to the target over a few hundred frames, as LoudnessCompensator.preProcess does.

## [low] setDefaultOutputDevice registers an echo even when the default does not change; a never-consumed echo suppresses real default changes and later forces the default back

- File: `FineTune/Audio/Engine/AudioEngine.swift:953`
- Category: echo-suppression
- Description: setDefaultOutputDevice calls outputEchoTracker.increment(uid) after any successful setDefaultDevice, without checking whether the default already equals that device (activateOutputGroup and the other callers do guard with `defaultDeviceUID != clock`). CoreAudio normally does not post a default-changed notification when the value is unchanged, so the echo is never consumed. For the next 2 s EchoTracker.hasPending makes handleDefaultDeviceChanged skip routing ('echo pending') and also consumes one genuine change for that UID. When the timeout fires, restoreConfirmedDefault force-sets the default back to lastConfirmedDefaultUID, undoing a change the user made in System Settings during that window. This path is easy to hit with groups: while a group is engaged the popup shows the clock's DeviceRow as not default (`!isGroupEngaged`), so clicking the clock device, or a bettertune:// output URL naming it, calls setDefaultOutputDevice with the device that is already default and also clears the group.
- Scenario: Group engaged with clock = MacBook Speakers (already the default). The user clicks the Speakers row to leave the group. The group is cleared and setDefaultDevice succeeds, but no notification arrives and the echo for Speakers is left pending. Within 2 s the user plugs in headphones, or picks another output in System Settings. That change is swallowed or skipped. At the timeout restoreConfirmedDefault resets the default to Speakers and routes apps back.
- Suggested fix: In setDefaultOutputDevice, only call outputEchoTracker.increment when deviceVolumeMonitor.defaultDeviceID differs from deviceID (or its UID differs from defaultDeviceUID). Still set lastConfirmedDefaultUID and call routeFollowsDefaultApps.

## [low] Device disconnect or connect does not re-evaluate performance conditions, so state can stick

- File: `FineTune/Audio/Engine/AudioEngine.swift:1450`
- Category: performance-mode
- Description: handleDeviceDisconnected and handleDeviceConnected only call refreshPerformanceWatchers() via defer, which removes or adds the property listener. They never call evaluatePerformanceConditions(). A watched device that disappears while it is in autoDeviceUIDs loses its listener, and the stale uid stays in performanceState until some unrelated event (app launch/quit, app list change) triggers an evaluation. A device that connects while already running elsewhere is likewise not noticed, because a listener only fires on changes.
- Scenario: The interface triggered performance mode. The user unplugs it. The default output moves to the speakers, but performance mode stays on with 'Performance mode · not processed' and no processing until another app launches or quits.
- Suggested fix: Call evaluatePerformanceConditions() after refreshPerformanceWatchers() in both handlers.

## [low] createSecondaryTap failure leaves crossfadeState stuck in warmingUp, with a stale secondary callback ID and processors

- File: `FineTune/Audio/Engine/ProcessTapController.swift:1059`
- Category: stuck-state
- Description: performCrossfadeSwitch calls `crossfadeState.beginWarmup()` and then `try createSecondaryTap(...)` before the `defer` that completes the state and cleans up is registered (the defer is declared after line 1059). When createSecondaryTap throws, the phase stays `.warmingUp`. `_secondaryCallbackID` is left pointing at a destroyed IO proc, and the secondary EQ and lane objects stay allocated. `audioLevel` uses `crossfadeState.isActive` to pick `max(_peakLevel, _secondaryPeakLevel)`. Nothing updates `_secondaryPeakLevel` any more, so the VU meter is pinned to the stale secondary value. The destructive fallback does not reset the crossfade state either.
- Scenario: After one successful crossfade, `_secondaryPeakLevel` keeps its last value (for example 0.6). A later crossfade fails inside createSecondaryTap (aggregate not ready). The fallback destructive switch succeeds. The app's level meter never drops below about 0.6 until the next successful crossfade.
- Suggested fix: Register the cleanup defer before calling createSecondaryTap, or wrap createSecondaryTap in do/catch that calls cleanupSecondaryTap(), crossfadeState.complete() and zeroes `_secondaryCallbackID` and `_secondaryPeakLevel`.

## [low] Destructive device switch has no activated check after its first await, so an invalidate() during the 100 ms drain leaks a live muting tap

- File: `FineTune/Audio/Engine/ProcessTapController.swift:1335`
- Category: leak
- Description: invalidate() and invalidateAsync() only cancel crossfadeTask. performDestructiveDeviceSwitch is awaited directly by the engine's Task and is never cancelled. In the non-sourceAlreadySilent case it first sleeps 100 ms, and then calls performDeviceSwitch without re-checking activated or _invalidating. If the controller was invalidated during that sleep, activated is already false and the old resources are already being destroyed. performDeviceSwitch then creates a new mutedWhenTapped process tap, a new aggregate and an IO proc, starts it, and stores it in primaryResources. The controller is no longer in AudioEngine.taps, and its deinit calls invalidate(), which returns early because activated == false. The new tap and aggregate are never destroyed.
- Scenario: A crossfade fails, for example the destination device is not ready within 2 s. updateDevices falls back to performDestructiveDeviceSwitch, which sleeps 100 ms. In that window the user marks the app as direct/ignored (ignoreApp, releaseTap), performance mode turns on (enterPerformanceMode invalidates every tap), or the app quits. The tap is invalidated, but when the sleep ends a new tap and aggregate are created. They keep muting the app, which should now be playing directly, until BetterTune quits. The IO proc's weak self becomes nil, so the leaked aggregate outputs silence while it is the only path for that process.
- Suggested fix: After each await in performDestructiveDeviceSwitch, and before performDeviceSwitch, check Task.isCancelled and 'activated && !_invalidating', and throw CancellationError otherwise. Also make invalidate() cancel the in-flight destructive switch, for example by tracking it in a task or generation counter.

## [low] Destructive device switch can build a fresh tap and aggregate on a controller that was invalidated mid-switch

- File: `FineTune/Audio/Engine/ProcessTapController.swift:1354`
- Category: tap-lifecycle
- Description: invalidate() cancels crossfadeTask but not the caller's updateDevices task. The destructive fallback path (after a crossfade error) and the sourceDeviceDead path run performDestructiveDeviceSwitch outside crossfadeTask. After `try await Task.sleep(100ms)` the destructive path calls performDeviceSwitch, which has no `activated` check. If enterPerformanceMode, releaseTap (auto-direct input start), ignoreApp or stale cleanup invalidated the tap during that sleep, performDeviceSwitch still creates a new process tap (mutedWhenTapped) and aggregate, starts the IOProc and installs them as primaryResources of a controller that is no longer in `taps`. The resources are never destroyed through the engine, and the app's audio is captured and muted with no running consumer.
- Scenario: A crossfade to a new output fails and the code falls back to the destructive switch. During its 100 ms drain wait, the user's call app starts capturing the mic, or the user presses the performance-mode hotkey. The engine releases the tap and invalidates it. After the sleep, performDeviceSwitch builds a new tap and aggregate on the dead controller. The instrument or call app is silenced, or goes through an orphan tap, exactly when the safety mechanism should have released it.
- Suggested fix: After every await in performDestructiveDeviceSwitch, and at the top of performDeviceSwitch, `guard activated, !_invalidating else { throw CancellationError() }`. Also check `Task.isCancelled`. Have invalidate() cancel a stored task for the destructive path as well.

## [low] Output gate fade-in and crossfade multipliers are per-buffer constants, so the intended half-cosine/equal-power ramps become audible steps

- File: `FineTune/Audio/Engine/ProcessTapController.swift:1496`
- Category: dsp-correctness
- Description: advanceOutputGate returns one multiplier per callback (0.5*(1-cos(pi*progress)) evaluated once, after progress has already advanced by the whole buffer). crossfadeState.primaryMultiplier and secondaryMultiplier are likewise sampled once per callback. All of them are applied as constants across the buffer in processMappedBuffers and processLaneBuffers. With a typical 512-frame IO buffer at 48 kHz and a 1920-sample gate ramp, the first audible buffer jumps from 0 to about 0.19 and then to about 0.7, instead of a smooth ramp. Larger buffers (Bluetooth, 1024 or more) make the steps worse. The first non-silent buffer is dropped entirely (phase 0 returns 0). The 10 ms click-free design intent is not met.
- Scenario: A guitar amp app (direct monitoring) wakes after silence on a 1024-frame buffer. The gate returns 0 for the first buffer (the attack is lost), then a stepped gain for 1-2 buffers: an audible click or chop on the note onset. Device-switch crossfades also step between buffers.
- Suggested fix: Interpolate the multiplier per sample. Pass a start and end gain (or compute the progress per frame) into the gain loop, linearly ramping the gate and crossfade multiplier from the previous buffer's value to the new one. For the gate, start the ramp on the buffer where the signal first becomes non-silent rather than discarding it.

## [low] Held mute key: repeat events are passed through to the system, which can toggle native mute and show the native HUD

- File: `FineTune/Audio/Keys/MediaKeyEventDecoder.swift:28`
- Category: event-tap
- Description: The decoder returns nil for a mute key-down with the repeat flag. processSystemDefined treats nil as 'not ours' and returns false, so the tap passes that event to the system. The first press is swallowed, but the repeats are not. The monitor's comment says repeats are dropped, but nil means pass-through, not drop. Key-up events (isDown false) are also passed through without their matching down.
- Scenario: With media key control on, hold the mute key longer than the repeat delay. The first press is handled by BetterTune. The following repeat events reach macOS, which can toggle the system mute or show the native HUD. That leaves BetterTune's state and HUD out of sync with the device and counts as suppression degradation.
- Suggested fix: Make the decoder return a distinct 'ignored but swallowed' result for mute repeats and for key-ups of handled keys, and have processSystemDefined return true for them without acting.

## [low] Mute key unmute on a software-tier device shows 0% and the following volume-up jumps to one step

- File: `FineTune/Audio/Keys/MediaKeyMonitor.swift:368`
- Category: hud-consistency
- Description: handleCore reads currentVolume once before acting. For a software-tier device, DeviceVolumeMonitor.setMute(true) saves the old volume and sets volumes[deviceID] to 0. setMute(false) restores the saved volume. The .muteToggle branch shows the HUD with currentSlider computed before the toggle, so unmuting shows 0% while the real volume is restored to the saved level. In the .volumeUp branch, currentMute is true and currentSlider is 0. It calls setMute(false), which restores the saved volume, and then setVolume(deviceID, newVolume) overwrites it with a single step (for example 6%). Hardware and DDC tiers keep their volume while muted, so they do not show this.
- Scenario: The default output is a software-volume device at 60%. Press mute (F10), then press volume-up. The volume snaps from 60% to about 6% instead of resuming at or above 60%. Pressing mute to unmute shows a 0% HUD while the audio returns at 60%. The popup row shows 60%.
- Suggested fix: For the unmute paths, call setMute(false) first, then re-read the device volume (or the restored volume). Compute the HUD fraction and the next step from that value.

## [low] Test signal stops itself after 100 ms when a group member is an aggregate or has no output stream

- File: `FineTune/Audio/Lanes/TestSignalPlayer.swift:483`
- Category: logic
- Description: makeSession flattens user aggregate members to their sub-device UIDs through planAggregate. LaneLayout.make also drops devices that have no output streams. session.deviceUIDs is therefore the lane UID list, not the group's member UIDs. tick() compares Set(connectedMembers(of: group)), which holds the original member UIDs, with Set(session.deviceUIDs). The two differ in these cases, so tick() reports 'A device was connected or disconnected.' and calls stop().
- Scenario: A group contains a user aggregate or multi-output device as a member, or a member whose layout contributes no lane. The user starts a test tone. The first tick, 100 ms later, sees the mismatch and kills the test with a bogus error, so the tone is never usable for alignment.
- Suggested fix: Store the connected member UIDs used to start the session (the `connected` array) and compare against that in tick(). Alternatively, compare against the flattened plan UIDs.

## [low] LoudnessCompensator pre-gain ramp restarts from a stale value after the processor was bypassed

- File: `FineTune/Audio/Loudness/LoudnessCompensator.swift:155`
- Category: dsp-correctness
- Description: When compensation falls to the reference level, updateForVolume disables the processor, swaps the setup to nil and sets the target pre-gain to 1.0. preProcess is no longer called while disabled, so `_preGainApplied` is left at its last value (for example 0.5). On re-enable, preProcess ramps from that stale `_preGainApplied`, not from unity (the actual gain while bypassed). The output therefore steps from unity to the stale pre-gain at the instant of re-enable, then ramps to the new target. The same stale value is reused by LaneProcessor.loudness.
- Scenario: Loudness compensation is on at low volume (pre-gain around -6 dB), the user raises the volume to the reference level so it bypasses, then lowers it a little. The output jumps by the old pre-gain in one sample, which is audible as a level step or click, instead of a 2048-frame ramp.
- Suggested fix: When bypassing, request that the audio thread reset `_preGainApplied` to 1.0 (for example with an epoch or an atomic 'applied' value). Or on the transition out of bypass, seed `_preGainApplied` with 1.0 before enabling. Alternatively keep processing the ramp while disabled.

## [low] Loudness fit uses an unstable high-shelf basis when 10 kHz is above Nyquist

- File: `FineTune/Audio/Loudness/LoudnessCompensator.swift:302`
- Category: numeric
- Description: coefficientsForBands skips sections whose centre frequency is at or above Nyquist (unity coefficients). basisResponsesDB, which builds the least-squares fit Gram matrix, does not skip them. It computes the 10 kHz high-shelf biquad at sample rates of 20 kHz or below, where omega is greater than pi and the coefficients are garbage. The solved gains for the other three sections are fitted against a response that is never realised, and the headroom is computed from the realised cascade.
- Scenario: A device runs at 16 kHz (e.g. Bluetooth HFP headset) with loudness compensation enabled at a low volume. The fit solves for the bogus 10 kHz basis. The low shelf and the two peaking bells get distorted gains, which can overshoot by many dB. The compensation sounds wrong or boomy even though the high shelf itself is bypassed.
- Suggested fix: In basisResponsesDB, return a zero response for sections with frequency >= sampleRate/2. The Gram matrix then becomes singular for that row, so also drop those sections (or regularise) in the solve.

## [low] Loudness leveler applies its smoothed gain as a hard step once per 100 ms hop

- File: `FineTune/Audio/Loudness/LoudnessEqualizer.swift:82`
- Category: gain-ramp
- Description: The smoothed gain is recomputed only at hop boundaries (analysisHopMs = 100). linearGain is then held constant for the whole hop and replaced at the next one. GainSmoother takes one one-pole step per hop, with attack coefficient 1-exp(-100/250) ≈ 0.33. Each update is therefore a step of up to about a third of the dB gap, applied to the waveform within a single sample. There is no per-sample interpolation, so the 250 ms attack time exists only as the envelope of the steps.
- Scenario: Quiet passage with +6 dB boost, then a loud transient. Within one hop the target gain goes to about -4 dB, and the smoother moves roughly 3 dB in one sample. A 3 dB amplitude discontinuity every 100 ms is audible as pumping or zipper clicks on loud material. The same happens on every steady-state change.
- Suggested fix: Interpolate linearGain linearly (or exponentially) per sample towards the new hop gain, e.g. keep a gain increment computed at each hop boundary and add it per sample.

## [low] Startup forces system alert sounds onto the default output even when the user chose a different device

- File: `FineTune/Audio/Monitors/DeviceVolumeMonitor.swift:613`
- Category: behaviour that fights an audio interface
- Description: systemSoundsFollowsDefault defaults to true, and validateSystemSoundState() runs on every start(). If the system output device differs from the default, it calls setSystemDevice(defaultDeviceID) to 'enforce the preference'. On a fresh install, or after settings are reset or imported, the true value only means the user was never asked. It does not record a choice. The persisted flag is cleared only when handleSystemDeviceChanged sees a notification while the app is running, so a choice made earlier is never noticed.
- Scenario: A user plays music through an audio interface but sets System Settings > Sound > 'Play sound effects through' to the MacBook speakers, which is common to keep alerts out of a monitoring chain. On first launch of BetterTune the flag is true and system device != default, so BetterTune silently moves alerts and notification sounds onto the interface. Later default changes keep dragging them along.
- Suggested fix: When there is no explicitly persisted choice, adopt the current state instead of enforcing it: set isSystemFollowingDefault = (systemDeviceUID == defaultDeviceUID) and persist that. Enforce 'follow default' at startup only when the user explicitly enabled it.

## [low] Input volume listener has no per-channel fallback, unlike output

- File: `FineTune/Audio/Monitors/DeviceVolumeMonitor.swift:1122`
- Category: missed-events
- Description: addInputVolumeListener registers only kAudioHardwareServiceDeviceProperty_VirtualMainVolume on the input scope. If that fails, it gives up. The output side falls back to VolumeScalar element 0 and then element 1. readInputVolumeScalar() already reads those same fallback properties. Input state is therefore readable on such devices but never observed. Mute and volume listeners are also only retried for devices missing from inputVolumeListeners, so the mute listener of a device whose volume listener succeeded is never re-attempted.
- Scenario: A USB audio interface or mic exposes input gain only as kAudioDevicePropertyVolumeScalar on element 1. At start-up the input volume is read correctly. When the gain is then changed on the hardware or in System Settings, no notification is registered, so inputVolumes and the UI slider stay stale. No onInputVolumeChanged is fired.
- Suggested fix: Mirror the output fallback chain in addInputVolumeListener (VolumeScalar element 0, then element 1). Track the registered address per device so removal uses the same address. Compute new input volume and mute listener IDs separately, as the output path does.

## [low] Bluetooth volume/mute confirmation updates monitor state without notifying taps

- File: `FineTune/Audio/Monitors/DeviceVolumeMonitor.swift:1264`
- Category: stale-state
- Description: scheduleBluetoothOutputConfirmation re-reads volume and mute after 300 ms. It writes volumes[deviceID] and muteStates[deviceID] but never calls onVolumeChanged or onMuteChanged. The re-read exists because the HAL reports a placeholder 1.0 for 50-200 ms after a BT device appears. AudioEngine copies tap.currentDeviceVolume and isDeviceMuted from deviceVolumeMonitor.volumes only when it creates a tap, or inside the onVolumeChanged and onMuteChanged callbacks. The same gap applies to readAllStates() and applyTierOverrideChange.
- Scenario: A Bluetooth headset connects at real volume 0.3 or while muted. handleDeviceConnected routes follow-default apps and creates taps within the first 300 ms. The taps read the placeholder volume 1.0 and muted=false. The confirmation then updates the monitor to 0.3 or muted, but the taps keep currentDeviceVolume = 1.0 and isDeviceMuted = false. Loudness compensation, the VU meter and the software-gain calculation use the wrong device volume until the user next changes the device volume.
- Suggested fix: After the confirmed read, fire onVolumeChanged(deviceID, confirmedVolume) and onMuteChanged(deviceID, confirmedMute) when the values differ from what was stored. Do the same for the input equivalent.

## [low] First-launch FineTune import failures are swallowed and the one-time path is then marked done

- File: `FineTune/FineTuneApp.swift:123`
- Category: import-flow
- Description: The first-launch import calls `try? performImport(...)`. If it throws, the error is dropped. This happens for an unsupported version (supportedVersions is 9...12), an unreadable file or a corrupt file, and the app continues as if nothing was wrong. The code then calls settings.flushSync(), which creates settings.json. isFirstLaunch() is therefore false on every later launch and the automatic import is never offered again. No alert or notification tells the user the import failed, and fineTuneImportCompleted stays false.
- Scenario: A user with a FineTune settings file of version 13 or newer, or one that is briefly unreadable, launches BetterTune for the first time. The import silently does nothing, the settings file is created, and the user has no signal that their FineTune settings were not carried over. Only a manual import from the General tab would show an error.
- Suggested fix: On failure, surface the error with an alert or notification, or leave the first-run state retryable. For example, do not count the launch as done, or record that the import was attempted and failed so the General tab can prompt the user.

## [low] FineTune import can leave pinned apps with no metadata, so they are pinned but never listed

- File: `FineTune/Settings/FineTuneImporter.swift:188`
- Category: import
- Description: parse keeps pinnedApps from the raw array, but pinnedAppInfo goes through decodedMap, which silently drops any entry that fails to decode and keeps only entries whose id is in the set. applyFineTuneImport then inserts every id from p.pinnedApps into settings.pinnedApps and writes info only when one exists. getPinnedAppInfo is `pinnedApps.compactMap { pinnedAppInfo[$0] }`, so an id with no info is pinned, and isPinned returns true, but it never appears in the pinned list.
- Scenario: FineTune's pinnedApps contains com.foo.app, but its pinnedAppInfo entry is missing or malformed (an older file, or the app was removed from the dictionary). After import the app counts as pinned in the summary, and pruneStaleSettings preserves its settings forever, but it shows in no UI. The user cannot unpin it.
- Suggested fix: In parse, filter pinnedApps down to ids that have a valid info entry. The same applies to ignoredApps and ignoredAppInfo.

## [low] FineTune import accepts any non-negative defaultNewAppVolume with no upper clamp, while per-app volumes are clamped to 1.0

- File: `FineTune/Settings/FineTuneImporter.swift:227`
- Category: import-validation
- Description: parseAppSettings keeps any finite defaultNewAppVolume >= 0. The settings UI limits this value to 0.1...1.0, and appVolumes are clamped to <= 1.0 on both import and decode. Settings.init(from:) also only checks isFinite and >= 0 for it. VolumeState uses the value directly as the initial volume of every new app.
- Scenario: A FineTune settings file or a hand-edited BetterTune file has defaultNewAppVolume = 3.0, or 0.0. After import, every newly seen app starts at 300% gain (or starts silent). This is a loud, unexpected jump that applies to all apps without an explicit saved volume.
- Suggested fix: Clamp the value to the UI range 0.1...1.0 in the importer, and clamp it the same way in Settings.init(from:).

## [low] Auto-ignoring a pinned default-direct app silently drops its pin and un-ignoring does not restore it

- File: `FineTune/Settings/SettingsManager.swift:397`
- Category: lost-settings
- Description: ignoreApp() removes the identifier from pinnedApps and pinnedAppInfo. autoIgnoreIfDirect calls it through recordIgnore for every running app that matches a default direct rule. The comment says BetterTune keeps the app's settings so they come back, but the pin is destroyed. unignoreApp and clearIgnore never restore it.
- Scenario: The user has pinned Zoom, Discord or Logic so the row stays visible when the app is idle. After an update, or after a FineTune import or settings reset, the app next plays audio. autoIgnoreDirectApps ignores it and deletes the pin. If the user later takes the app off the direct list, it is no longer pinned, and the per-app rows they arranged are gone with no notice.
- Suggested fix: For auto-ignore, keep the pin data. Store the pin separately, or skip the pin removal when the ignore comes from the default rules, and restore the pin in clearIgnore. Alternatively, document that ignoring unpins and surface it in the direct-apps UI.

## [low] Toggle Output Group shortcut re-enables the wrong group when the last group was activated from the UI or URL

- File: `FineTune/Shortcuts/ShortcutsRegistry.swift:121`
- Category: shortcuts
- Description: lastUsedGroupID is updated only inside the shortcut handlers: when a group is seen active at press time, and when the shortcut activates one. It is not updated when a group is activated from the popup, the Output Groups tab, or the URL set-output/toggle-group actions. The Toggle Output Group shortcut then uses stale state when no group is active.
- Scenario: The user presses Toggle (group A on, lastUsed=A). They turn A off in the popup, then turn group B on in the popup, then off again in the popup. Pressing the shortcut activates A, not B, the group they last used. If the user has never pressed the shortcut while a group was on, lastUsed is nil and the first available group is turned on.
- Suggested fix: Record the last active group in the engine (for example in activateOutputGroup or setActiveOutputGroupID) and have the planner read that instead of the registry-local UserDefaults key.

## [low] Group icon setting claims the menu bar shows it, but the menu bar never uses it

- File: `FineTune/Views/Groups/OutputGroupEditor.swift:114`
- Category: wrong-binding
- Description: The Icon row says the group icon is shown "in the menu bar" with the Device style. MenuBarIconCoordinator.currentDeviceSymbol() only calls MenuBarDeviceIconResolver.resolveSymbol(). That resolver looks at the default device ID and priority order and has no knowledge of output groups. computeState() also reads the volume and mute of deviceVolumeMonitor.defaultDeviceID. grep finds no other reader of OutputGroup.iconSymbol outside the popup and settings views. With a group engaged, the status item therefore shows the clock device's icon, volume bars and mute state, not the group's icon or group master volume and mute.
- Scenario: Create a group, set its icon to Headphones, set the menu bar style to Device, and turn the group on. The menu bar still shows the clock device's glyph, not the group icon the Settings text promises. Changing the group master volume or master mute in the popup does not change the menu bar volume glyph, because it follows the clock device.
- Suggested fix: In MenuBarIconCoordinator, when audioEngine.isOutputGroupEngaged use the active group's iconSymbol (or the default group symbol) and its master volume and mute. Track those properties in scheduleApplyTracking(). Otherwise remove the "in the menu bar" claim from the Settings text.

## [low] HUD disappears if a new key press arrives during the fade-out

- File: `FineTune/Views/HUD/HUDWindowController.swift:249`
- Category: race
- Description: hide() animates panel alphaValue to 0 over about 0.11 s and orders the panel out in the completion handler. show() and presentPerApp() only set alphaValue = 0 then animate to 1 when !panel.isVisible. During the fade the panel is still visible, so they just call orderFrontRegardless() and never restore alpha to 1. Their new hide timer is then correct, but the pending completion handler still runs orderOut(nil) on the panel.
- Scenario: Press a volume key, wait about 1.1 s so the HUD starts fading, and press the key again within the roughly 110 ms fade window. The volume changes, but the HUD fades out and is ordered out right away instead of showing the new value. Repeated key presses near the auto-hide boundary make the HUD vanish while the volume keeps changing.
- Suggested fix: In show() and presentPerApp(), always cancel the in-flight fade and set panel.alphaValue = 1 (for example with an NSAnimationContext group with duration 0) when the panel is visible. In hide()'s completion handler, only call orderOut if hideTask is still nil and alphaValue == 0.

## [low] Stale expandedRowID makes Escape do nothing visible and re-expands the EQ later

- File: `FineTune/Views/MenuBarPopupView.swift:338`
- Category: state-desync
- Description: expandedRowID is cleared only by toggling the same row or by Escape. It is never reconciled when the expanded app's row disappears (the app stops playing and is not pinned, or it is ignored or hidden). handleEscape checks `expandedRowID != nil` before dismissing the popup, so a stale non-nil value makes the first Escape just clear invisible state. The popup stays open until a second Escape.
- Scenario: Expand the EQ panel of an unpinned app, then let the app stop producing audio so its row vanishes. Open the popup and press Escape. Nothing visibly happens and the popup stays open. If that app later plays again, its row appears already expanded because the old id matches.
- Suggested fix: In onChange(of: audioEngine.apps) and when the displayable list changes, reset expandedRowID to nil if no displayableApp has that id. Optionally also clear selectedRow in the same way.

## [low] Reset All Settings leaves the popup's device lists stale (hidden devices stay hidden, old order stays)

- File: `FineTune/Views/MenuBarPopupView.swift:1184`
- Category: state-desync
- Description: sortedDevices and sortedInputDevices are @State caches. They are recomputed only on onAppear (which runs once when the hosting view is created), on outputDevices or inputDevices changes, on defaultDeviceID changes, and when leaving edit mode via the checkmark. SettingsManager.resetAllSettings clears hiddenOutputDeviceUIDs, hiddenInputDeviceUIDs and the priority orders. SettingsRootView's onResetAll then runs audioEngine.handleSettingsReset() and setSystemFollowDefault(), and neither touches the popup. didBecomeKey calls syncNavOrder but not updateSortedDevices, so the popup keeps the pre-reset filtered and ordered lists until some unrelated device event.
- Scenario: Hide a device with the eye toggle in edit mode, then open Settings > General > Reset All Settings. Reopen the popup. The device is still missing from the Output list, although the hidden flag is cleared, and the old priority order is still shown. The list only repairs itself after the next device connect or disconnect, or a default-device change.
- Suggested fix: Call updateSortedDevices() and updateSortedInputDevices() in the didBecomeKey handler. Alternatively derive them from observed settings (hidden sets and priority order) with onChange, or post a reset notification that the popup handles.

## [low] PS-7 latency note never appears for follow-default, multi-device or group routing to an audio interface

- File: `FineTune/Views/Rows/AppStatusNote.swift:34`
- Category: ps-7
- Description: AppStatusNote.resolve returns nil as soon as engine.isFollowingDefault(for: app) is true. Otherwise it looks only at getDeviceUID(for:), the first device of a multi-device selection. Apps on 'System Audio' while the interface is the macOS default, which is the usual setup, get no 'Through BetterTune · +N ms' warning even though the tap adds one IO cycle to the interface. The same holds for an app in multi-device mode with an interface as the second member, and for apps playing through an active output group that includes an interface. This also covers a saved explicit device that is temporarily missing, where the app falls back to the default and is marked followsDefault.
- Scenario: A guitarist sets a USB interface as the macOS default output, so every app follows the default through a BetterTune tap. The row shows no PS-7 note. The user explicitly picking the same interface for one app does show it. The warning therefore appears only in the rarer configuration.
- Suggested fix: Resolve the actual output set from the tap's currentDeviceUIDs, or from followDefaultOutputUIDs(defaultUID:) for follow-default apps. Show the warning if any member is an interface, and use the largest buffer.

## [low] Per-app hotkey HUD cannot be re-enabled when media-key control is off or Accessibility is untrusted

- File: `FineTune/Views/Settings/Tabs/ShortcutsTab.swift:83`
- Category: wrong-binding
- Description: The HUD Style control is rendered only when mediaKeyControlEnabled && accessibility.isTrustedCached. But appSettings.hudStyle also gates HUDWindowController.presentPerApp(), which serves the per-app volume, mute and not-controlled hotkeys. Those hotkeys work through KeyboardShortcuts regardless of media-key control. If hudStyle is .off, per-app HUDs are silently skipped, and the only control that can change it is hidden.
- Scenario: The user sets HUD Style to Off, later turns off Media Keys Control (or Accessibility trust is revoked), and uses the per-app volume hotkeys. No HUD ever appears, and the Shortcuts tab shows no HUD Style control to turn it back on until media keys are re-enabled and trusted.
- Suggested fix: Show the HUD Style row whenever either media keys or any per-app hotkey is usable. The simplest option is to render it unconditionally in the Media Keys or Volume section.


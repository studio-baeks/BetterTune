# FineTune v1.9.0 — Exhaustive Feature Inventory

Source read: `src/FineTune/FineTune/**` (Swift, ~28k lines), tests, `README.md`, `guide/*`, `Info.plist`, entitlements, `project.pbxproj`, `Package.resolved`, `appcast.xml`. Nothing was built or run. Settings keys were checked against `~/Library/Application Support/FineTune/settings.json` (read-only; that file is `version: 10`, written by an older installed build; v1.9.0 writes `version: 12`).

Conventions: "slider fraction" = the 0–1 value the UI slider shows. "gain" = linear amplitude multiplier. Source paths are relative to `FineTune/` (the inner Swift folder). `settings.json` is `~/Library/Application Support/FineTune/settings.json`; app-wide prefs live under its `appSettings` object.

---

## 0. Product summary, platform, licence

| Item | Value |
|---|---|
| What it is | Menu-bar-only (LSUIElement, no Dock icon) macOS app: per-app volume (0–100% plus 1×–4× boost), per-app 10-band EQ, per-app output routing (single or multi-device), per-device volume/mute, device priority with auto-switch/fallback, headphone correction (AutoEQ), loudness features, media-key + HUD, global hotkeys, URL scheme. |
| Bundle ID | `com.finetuneapp.FineTune` |
| Version | 1.9.0 (appcast build 38, 2026-07-09). Xcode project says `MARKETING_VERSION 1.0.0`; real version is injected at release. |
| Minimum macOS | **15.4** (`MACOSX_DEPLOYMENT_TARGET`, appcast 1.9.0 `minimumSystemVersion 15.4`). README says "15.0+"; 1.7.0 and earlier shipped with 14.2. See "Unsure". |
| Language/UI | Swift 6, SwiftUI + AppKit, `@Observable`. Liquid-Glass-aware styling on macOS 26 ("Tahoe"). |
| Localization | **English only.** No `.lproj`, no `.xcstrings`, no `NSLocalizedString`. Only `README.zh-CN.md` and `guide/autoeq.zh-CN.md` exist in Simplified Chinese (docs, not the app). |
| License | GPL-3.0, "© 2026 Ronit Singh". Free, donations via Ko-fi `ko-fi.com/ronitsingh10`. Any new app built from FineTune code would inherit GPL; the spec should treat FineTune as behavioural reference only. |
| Distribution | Homebrew cask `finetune`, GitHub release `FineTune.dmg`, Sparkle auto-update (appcast on GitHub raw). Not sandboxed (`ENABLE_APP_SANDBOX = NO`), Hardened Runtime on. An `APP_STORE` compile flag exists that strips DDC and TCC private-SPI code (`#if !APP_STORE`, `#if ENABLE_TCC_SPI`); the shipping build defines `ENABLE_TCC_SPI` and not `APP_STORE`. |

### 0.1 Permissions / entitlements / Info.plist

| Permission | Why / how requested | Where |
|---|---|---|
| **Screen & System Audio Recording** (`kTCCServiceAudioCapture`) | Needed to create CoreAudio process taps. Checked/requested through private TCC SPI (`TCCAccessPreflight`/`TCCAccessRequest`, loaded with `dlopen`, only when `ENABLE_TCC_SPI`). Requested automatically at launch if status is `unknown`. Re-checked every time the app becomes active (so granting in System Settings is noticed). Without the SPI flag, status is assumed `authorized`. After granting, the troubleshooting guide says to restart the app. | `Audio/Permission/AudioRecordingPermission.swift` |
| **Accessibility** | Needed only for the media-key `CGEventTap` (F10/F11/F12 / volume keys). Prompted via `AXIsProcessTrustedWithOptions`, falling back to opening System Settings. Trust changes are observed via the distributed notification `com.apple.accessibility.api` (250 ms debounce). Global hotkeys do **not** need it (Carbon hot keys). | `Coordination/AccessibilityPermissionService.swift` |
| **Microphone** | `NSMicrophoneUsageDescription` + entitlement `device.audio-input`; troubleshooting says input-device monitoring needs it. | `Info.plist`, entitlements |
| **Bluetooth** | `NSBluetoothAlwaysUsageDescription` + entitlement `device.bluetooth`; used to list paired audio devices and connect them (IOBluetooth). | |
| **Notifications** | `UNUserNotificationCenter.requestAuthorization(options: [.alert])` at launch; banners shown even when app is "foreground"; no sound. | `FineTuneApp.swift` |
| **Login item** | `SMAppService.mainApp.register()/unregister()` for "Launch at Login". | `Settings/SettingsManager.swift` |
| Network (client) | `com.apple.security.network.client`: AutoEQ catalog/profile download (GitHub raw) and Sparkle. | |
| AppleScript | `NSAppleScript` reads alert volume; a child `osascript` process writes it (because in-process `set volume` silently fails under Hardened Runtime without the apple-events entitlement); `NSAppleScript tell application id "<bundle>" reopen/activate` used when clicking an app icon. No `NSAppleEventsUsageDescription` / automation entitlement is declared. | `DeviceVolumeMonitor.swift`, `MenuBarPopupView.swift` |
| Private/undocumented APIs used | TCC SPI; `responsibility_get_pid_responsible_for_pid` (to map helper/XPC processes to the parent app); IOAVService (Apple Silicon DDC); KVC into `NSStatusBarWindow.statusItem` (toggle popup by hotkey). | |

URL scheme registered: `finetune` (`CFBundleURLTypes`). Sparkle keys: `SUFeedURL` = `https://raw.githubusercontent.com/ronitsingh10/FineTune/main/appcast.xml`, `SUPublicEDKey`, `SUEnableInstallerLauncherService = true`.

### 0.2 Third-party dependencies (SPM, `Package.resolved`)

| Package | Version | Purpose |
|---|---|---|
| `wadetregaskis/FluidMenuBarExtra` | 1.5.1 | The menu-bar status item + borderless popup window (used instead of SwiftUI `MenuBarExtra`). Popup window class name contains "FluidMenuBarExtra"; app filters key-window notifications on that to know when the popup is visible. |
| `sindresorhus/KeyboardShortcuts` | 2.4.0 | Global hotkey registration + the shortcut recorder control in Settings → Shortcuts. |
| `sparkle-project/Sparkle` | 2.8.1 | Auto-update (EdDSA-signed appcast). |
| `pointfreeco/swift-snapshot-testing` (+ `swift-custom-dump`, `xctest-dynamic-overlay`, `swift-syntax` 602.0.0) | 1.18.7 / 1.3.3 / 1.8.1 | Test-only (snapshot tests); not user-facing. |

System frameworks of note: CoreAudio/AudioToolbox (process taps, aggregate devices, HAL listeners), Accelerate (`vDSP_biquad`), IOKit (DDC / I²C), IOBluetooth, ServiceManagement, UserNotifications, ApplicationServices (AX).

---

## 1. How the audio engine works (what the user experiences)

These mechanics explain many UI behaviours below.

| Mechanic | Detail | Source |
|---|---|---|
| **Per-app capture = CoreAudio process tap** | For each app that is currently producing audio, FineTune creates a tap (`mutedWhenTapped`) on the app's process objects inside a private aggregate device named `FineTune-…`, and plays the processed audio to the chosen output device(s). "Always-on" strategy: every audible, non-ignored app gets a tap as soon as it appears (so volume/EQ are ready before the user touches anything). | `Audio/Engine/ProcessTapController.swift`, `AudioEngine.applyPersistedSettings` |
| **What is an "app"** | Processes with `kAudioProcessPropertyIsRunning` true (i.e. actually doing audio I/O now). Helper/XPC processes (e.g. Safari "Graphics and Media", Chrome/Brave helpers) are merged into the parent app via NSWorkspace, the `.app` bundle check, `responsibility_get_pid_responsible_for_pid`, then process-tree walk. FineTune itself is excluded. System daemons are filtered out (bundle prefixes `com.apple.siri/assistant/audio/coreaudio/mediaremote/accessibility.heard/hearingd/voicebankingd/systemsound/FrontBoardServices/springboard/notificationcenter/UserNotifications/speech/dictation/corespeech/VoiceControl` and process names `systemsoundserverd, coreaudiod, audiomxd, speechrecognitiond, dictationd, corespeech`). Process list is observed by HAL listener plus a 10 s safety refresh. | `Audio/Monitors/AudioProcessMonitor.swift` |
| **App identity** | `persistenceIdentifier` = bundle ID, or `name:<display name>` if no bundle ID. All per-app settings, URL commands and pins key off it. | `Models/AudioApp.swift` |
| **Signal chain per app** (stereo 2-ch interleaved only for the DSP stages) | input × (app gain × boost [× device software gain] × mute × crossfade × output-gate) → per-app 10-band EQ → per-device AutoEQ → Loudness Equalization → Loudness Compensation → SoftLimiter. Non-2-channel streams skip all DSP stages and only get gain. | `ProcessTapController.swift` (~L1340–1470) |
| **Gain smoothing** | Volume changes ramp (~30 ms time constant, `rampCoefficient 0.0007` at 48 kHz) to avoid clicks. | |
| **Output gate** | After ≥200 ms of near-silence (< −80 dBFS) the gate re-arms; audio resumes through a 40 ms half-cosine fade-in (avoids pops on resume). | |
| **SoftLimiter** | Transparent below 0.95; asymptotic soft-knee compression above, never exceeds ±1.0. This is what makes boost up to 4× (+12 dB) safe-ish. | `Audio/Engine/SoftLimiter.swift` |
| **Device-switch crossfade** | Switching an app's device runs two taps with an equal-power crossfade of **50 ms** (hidden `UserDefaults` override key `FineTuneCrossfadeDuration`). Min 2048 samples warm-up before the old tap is destroyed. If the source device is dead (disconnect), crossfade is skipped. | `CrossfadeOrchestrator.swift`, `CrossfadeState.swift` |
| **Tap health monitor** | Every 2 s, for apps actively streaming (not muted, ≥5 s old), if no audio callback within 3 s three times in a row (~6 s) the tap is torn down and recreated (20 s cooldown per app). | `AudioEngine.startHealthMonitor` |
| **Stale tap cleanup** | When an app leaves the audio-process list, its tap is destroyed after a 30 s grace (350 ms debounce on scheduling); a reappearing PID cancels cleanup unless the bundle ID differs (PID reuse). | |
| **Crash safety** | Signal handler (SIGABRT/SEGV/BUS/TRAP) destroys tracked aggregate devices; at next launch any leftover `FineTune-*` aggregates are destroyed (otherwise orphaned `mutedWhenTapped` taps would silence apps). | `CrashGuard.swift`, `OrphanedTapCleanup.swift` |
| **Bluetooth rate change** | When a BT output switches sample rate (A2DP↔SCO, e.g. call mode), affected taps rebuild their aggregate at the new rate (fallback: full tap recreate). | `handleBTDeviceSampleRateChanged` |
| **Stream-specific tap** | Apps that "follow default" use a tap bound to the default device's stream (preserves multichannel; always valid because the app moves with the default). Explicitly routed apps use a stereo mixdown tap. | `preferredTapSourceDeviceUID` |
| **Aggregate planning** | User-created aggregate devices as output targets are flattened into their hardware sub-devices (aggregates can't nest); a single flattened output stays non-stacked to keep preferred stereo channels; multi-output stays stacked so Multi-Output Device mirrors correctly. First selected device is the clock source. | `ProcessTapController.planAggregate` |

---

## 2. Popup (menu-bar window) — layout and global behaviours

Open by clicking the menu-bar icon, or by the "Toggle FineTune Popup" hotkey (works from full-screen apps). Width/padding by size (Settings → General → Popup Size):

| Popup Size | Width | Content padding | Max scroll body height | Notes |
|---|---|---|---|---|
| Compact | 470 pt | 12 | 560 | fits 13" MBA |
| **Comfortable (default)** | 510 pt | 16 | 660 | |
| Spacious | 560 pt | 20 | 760 | |

Persistence: `appSettings.popupSize` = `compact|comfortable|spacious`. Source: `Settings/Types/SettingsUITypes.swift`.

Top-to-bottom structure (`Views/MenuBarPopupView.swift`):

1. **Header bar**: Output/Input segmented icon toggle (speaker.wave.2.fill / mic.fill; tooltips "Output Devices"/"Input Devices"); centre text = current default devices "🔈 name · 🎤 name" ("No Output"/"No Input" if none; in edit mode replaced by "Drag or type a number to set priority"); pencil button ("Reorder devices", becomes bold checkmark "Done reordering"); gear button ("Settings" — closes edit mode saving, resigns popup, activates app, opens Settings window).
2. **Devices section** (scrollable body): Output list or Input list (see §4/§6).
3. Divider, **Apps section** header "Apps" + "N ignored" label (if any and not in edit mode) (see §3).
4. Divider, **Footer**: "♡ Donate" (opens Ko-fi; heart fills pink on hover) and "Quit ⌘Q".

Global popup behaviours:

| Behaviour | Detail |
|---|---|
| Visibility tracking | `NSWindow.didBecomeKey/didResignKey` filtered to the FluidMenuBarExtra window drives `PopupVisibilityService.isVisible`; used to pause VU polling and to suppress HUDs while the popup is open. |
| On open | Bluetooth paired-device list is refreshed; keyboard-nav selection cleared; nav anchor focused. |
| Quit | Footer button or ⌘Q. |
| Edit mode auto-exit | Edit mode is saved and exited when: the Output/Input tab changes, Settings is opened, or the app deactivates (`didResignActive`). Menus inside the popup (e.g. sample-rate picker) don't count as deactivation. |
| Escape order | (1) cancel in-progress keyboard % entry, (2) collapse expanded device inspector, (3) leave edit mode (saving), (4) collapse expanded app EQ panel, (5) dismiss popup. |
| Scroll body | Plain vertical scroll (no indicators); selecting a row via keyboard auto-scrolls it to centre; expanding an app's EQ scrolls that row to the top. Only one app EQ panel open at a time (EQ toggle is debounced 0.4 s during the animation). |
| Appearance | Theme (System/Light/Dark) applies to popup, popovers, HUD and Settings window (`WindowAppearanceBridge`). |

---

## 3. Apps section (per-app control)

### 3.1 What appears

| Rule | Detail |
|---|---|
| Order | (1) pinned **and currently active** apps A–Z, (2) pinned **inactive** apps A–Z, (3) unpinned active apps A–Z (locale-aware case-insensitive). `AudioEngine.displayableApps`. |
| Ignored apps | Excluded from the list entirely (only shown in edit mode). |
| Empty state | speaker.slash icon, "No apps playing audio", and "N ignored · edit to manage" if any ignored. |
| Permission missing | Replaces the list with a banner: "Audio capture access required" + button **Grant Access** (status unknown) or, when denied, helper text "Enable in System Settings → Privacy & Security → Screen & System Audio Recording" + **Open System Settings** (deep link `Privacy_ScreenCapture`). |
| Disappearing | An unpinned app vanishes from the list when it stops playing audio (and its tap is torn down after 30 s). Its saved volume/mute/boost/EQ/routing remain in settings and are re-applied when it plays again. |

### 3.2 Active app row (`Views/Rows/AppRow.swift`, `AppRowControls.swift`, `AppRowWithLevelPolling.swift`)

Left→right: **VU meter**, **app icon** (button: activates the app and restores minimized windows via `NSRunningApplication.activate()` + AppleScript `reopen/activate`; icon dims on hover, pointing-hand cursor; a11y "Open <app>"), **name** (+ 9 pt subtitle with routing: nothing when following default; device name for single; "Multi", "Multi · <device>", or "Multi · N devices"), **mute button**, **volume slider**, **editable %**, **boost chevrons**, **device picker** (icon only), **EQ button**.

| Control | Details |
|---|---|
| VU meter | 8 vertical bars, dB thresholds −40, −30, −20, −14, −10, −6, −3, 0 dBFS; colours: 4 green, 2 yellow, 1 orange, 1 red; grey when muted or volume = 0 ("active but muted"); peak-hold 0.5 s then decay ≈24 dB over ~2.8 s at 30 fps (BBC PPM style). Polled at 30 fps (`vuMeterUpdateInterval = 1/30`) **only while the popup is visible**; level is the tap's smoothed peak (smoothing factor 0.3). Pinned-inactive rows show an always-empty meter. |
| Mute button | Tooltip "Mute"/"Unmute"; icon = speaker with 0/1/2/3 waves by level bucket (zero <1%, low <34%, mid <67%, high ≥67%) or `speaker.slash.fill` when muted or displayed % = 0; pulse animation on toggle. Click when "muted or 0%": if 0% sets volume to 100% (gain 1.0) and unmutes. Moving the slider while muted auto-unmutes. |
| Volume slider | 140 pt wide, thin capsule track, thumb visible only on hover/drag, range 0–1 slider fraction. **x² curve**: gain = slider² (50% → gain 0.25 = −12 dB); % shown is the slider position. Slider shows no unity marker. Dims to 50% opacity when muted/0%. Scroll wheel adjusts (see §11). |
| Editable % | Text "NN%"; click to type (Return commits, Esc / click outside cancels; accepted range 0–100 only, out-of-range input is silently ignored). Hover tint + pointing-hand. 40 pt fixed width. Keyboard entry mode described in §10. |
| **Boost** | Three stacked chevrons that light up (accent colour) by level: 1× = none, 2× = 1, 3× = 2, 4× = 3. **Click cycles 1× → 2× → 3× → 4× → 1×** (no menu). Tooltip "Volume boost: 2x". Effective gain = slider-gain × boost (max 4.0 = +12 dB), then through EQ/loudness and SoftLimiter. Per-app, persisted. Not reachable from URL scheme/hotkeys. Boost is deliberately excluded from loudness-compensation level estimate. |
| Device picker | Icon-only trigger; see §3.4. |
| EQ button | `slider.vertical.3` ↔ `xmark` rotate animation; tooltip "Equalizer"/"Close Equalizer"; expands the EQ panel under the row (§5). |
| Row hover/keyboard highlight | `hoverableRow(isFocused:)`; keyboard focus highlight only appears after the user presses a nav key. |

Persistence (all in `settings.json`, keyed by persistence identifier): `appVolumes` (gain, 0–1; values > 1 from old versions are clamped on load), `appBoosts` (1.0/2.0/3.0/4.0), `appMutes`, `appEQSettings`, `appDeviceRouting` (identifier → device UID; **absence = follows system default**), `appDeviceSelectionMode` (`single`/`multi`), `appSelectedDeviceUIDs` (list for multi). New apps with no saved volume start at `appSettings.defaultNewAppVolume` (default 1.0; Settings slider range 10–100%).

### 3.3 Pinned (inactive) rows (`InactiveAppRow.swift`, `AppListCoordinator.swift`)

A pinned app that isn't playing shows the same controls at 60% opacity with an empty VU meter and a non-clickable icon (icon looked up by bundle ID via NSWorkspace, generic app icon otherwise). Every control edits the persisted settings directly (volume, mute, boost, EQ, routing, mode, multi-device set), so they're applied the moment the app starts playing. Keyboard nav and URL commands also work on pinned inactive apps (URL commands for a not-running app write settings directly for `set-volumes`, `set-mute`, `toggle-mute`, `reset`). Pin metadata stored: `pinnedApps` (set) + `pinnedAppInfo` (identifier → {persistenceIdentifier, displayName, bundleID}).

### 3.4 Per-app device picker (`Views/Components/DevicePicker.swift`, `ModeToggle.swift`)

| Element | Detail |
|---|---|
| Trigger icon | Single mode following default: **globe**; single explicit: that device's icon (override-aware); multi: first selected device's icon with an **accent capsule badge showing the count** (e.g. "2"); multi with nothing valid: `hifispeaker.2.fill`. |
| Popover | 220 pt max-height list. Header **Single / Multi** segmented toggle (shown for app rows; hidden in Settings' system-sounds picker). List = **System Audio** row + every non-hidden output device (priority order). The OS-default device is marked with a ★. |
| "System Audio" | Means *follow the macOS default output*; subtitle "Follows macOS default"; in Multi mode it is disabled with "Not available in multi mode". Picking it deletes the app's `appDeviceRouting` entry. |
| Single mode | Click a device = route there (stores its UID); popover closes. |
| Multi mode | Checkbox per device; popover stays open; toggling rebuilds the tap's aggregate with the selected devices (mirror/fan-out). Mode and the two selections are independent (switching doesn't copy). With no valid selection falls back to single behaviour. |
| Missing device | If a saved device is unavailable the app is temporarily moved to the system default in memory only (UI shows System Audio) while the explicit preference stays saved (see §4.3 auto-restore). |
| Software-volume interplay | Per-device software gain (§4.5) is applied only to single-device-routed apps; multi-destination routing uses the app gain alone. |

---

## 4. Output devices (popup Output tab) and routing logic

### 4.1 Device row (`Views/Rows/DeviceRow.swift`)

Badge icon (accent-highlighted when this is the default) · name (+9 pt subtitle with AutoEQ profile name, "<name> (off)" when correction disabled) · **wand AutoEQ button** (only if `supportsAutoEQ`, §7) · mute button · slider · editable % (0–100).

| Behaviour | Detail |
|---|---|
| Click the row (not default) | Makes it the **macOS default output** (`AudioEngine.setDefaultOutputDevice`, registers an "echo" so FineTune's own change isn't treated as external, and routes follow-default apps). |
| Slider mapping | Depends on volume backend (§4.5): hardware/DDC = raw 0–1 scalar (already audio-tapered by driver); software = x² curve. Sub-1% hardware/DDC readbacks floor to 0. |
| Mute | System mute on hardware backends; DDC = software-simulated (saves volume, sets 0); software backend = saves volume, sets 0, restores saved (default 0.5 if none). Pressing mute when "0%": sets 50% and unmutes. Moving slider while muted unmutes. |
| Device volume listeners | CoreAudio listeners keep the slider in sync with changes made outside FineTune; Bluetooth devices get a delayed re-read (HAL reports 1.0 for 50–200 ms after appearing). |
| Hidden devices | Not listed (unless it's the current default, which is always shown; if the filter would leave zero rows it shows everything). |
| Sort | By saved priority; unknown devices appended alphabetically. |
| Filtering | Hidden by driver (`kAudioDevicePropertyIsHidden`) → not listed; FineTune's own `FineTune-*` aggregates → not listed; **virtual devices (BlackHole, Loopback, Teams Audio) and user aggregates are listed** (user can hide them). |

### 4.2 Device priority, auto-switch, fallback (core "smart routing")

Persistence: `outputDevicePriority`, `inputDevicePriority` (ordered UID arrays, highest first; disconnected devices keep their slots). New devices are **appended at the bottom** on first sight, so the always-present built-in speakers sit on top by default and nothing auto-switches until the user reorders (called out in troubleshooting).

| Event | Behaviour (source `AudioEngine.swift` ~L1245–1800) |
|---|---|
| Device connects | Registered in priority list. If it is now the **highest-priority alive device** and not the current default → FineTune switches the default to it. If a lower-priority device connected and macOS auto-switched to it → FineTune **restores the last confirmed default** (what the user was on). Otherwise leaves things alone. Then enters a "pending auto-switch" grace window (**2 s** wired, **5 s** Bluetooth/BLE) so repeated macOS auto-switches during BT handshakes are undone; echoes of FineTune's own changes are ignored; a change to a different device inside the window, or >1 s after the last override, is treated as genuine user intent and accepted. |
| Device present but not alive yet | An alive-watcher (HAL listener on `DeviceIsAlive`, 30 s timeout) re-runs the logic once it becomes alive. |
| Device disconnects | Falls back to the highest-priority alive device (`resolveHighestPriority`, else any alive device). If it was the default → default switches to that fallback. Apps routed to the dead device are moved (crossfade skipped) to the fallback and marked "follows default" **in memory only**; saved explicit routing is kept. Multi-mode apps just lose that device from the aggregate (if others remain). |
| Notifications | See §12. |
| User changes default in System Settings / menu bar | If not within an auto-switch window and not FineTune's echo: accepted as genuine; follow-default apps are re-routed. A dead device becoming default is overridden to the priority fallback. |
| System sounds | If "System Sounds follows default" is on, system-output device follows every default change (also validated at launch). If the system device is changed externally it turns that preference off. |

### 4.3 Auto-restore on reconnect

When a device reconnects, every tapped app whose **persisted** routing points to that UID is switched back to it (removed from in-memory follow-default), multi-device apps get the device re-added to their selection, and a "Audio Device Reconnected" notification can fire. Volume, EQ, mute and boost are per-app and device-independent, so they are intact. At launch/new app appearance, if the saved device isn't present the app follows the default for now and keeps the saved preference.

### 4.4 Edit mode for devices (pencil) (`Views/Rows/DeviceEditRow.swift`)

Per row, left→right: drag handle (≡), **priority number** (click to type a position 1…N, Return commits, Esc/click-outside cancels; or drag-and-drop the row), **icon button** (opens icon picker popover, pencil-circle badge on hover, tooltip "Change icon"), **name** (tooltip = UID) + **DEFAULT** capsule badge, **eye / eye-slash** (hide from main view; disabled with "Cannot hide the default device" for the default; hidden rows render at 50% opacity), **ⓘ / ✕ inspector toggle** (tooltip "Device inspector"/"Close device inspector"; name area also toggles). Edit-mode lists show **all** devices (including hidden). Exiting (✓) persists priority via an "anchor" merge so disconnected devices keep their relative slots; mid-edit hot-plug merges devices live (reconnecting devices inserted at their saved position). Output and input have separate lists/tabs; the order saved is for the tab where editing began.

Output tab in edit mode also shows **Paired Bluetooth devices** (§6.3). The inspector expand is wired only for **output** devices (input rows' info button is a no-op).

### 4.5 Smart volume backend ("tier") selection (`DeviceVolumeMonitor.swift`, `DeviceVolumeProviding.swift`)

`VolumeControlTier` ∈ `hardware | ddc | software`.

| Order | Rule |
|---|---|
| 0 | If the user stored an override for the device UID (`deviceVolumeTierOverride`) → use it (UI only ever writes `software`). |
| 1 | Auto: device has a *settable* `VirtualMainVolume` on the output scope → **hardware**. |
| 2 | Else if DDC probe matched the device to a DDC-capable monitor (non-App-Store build) → **ddc**. |
| 3 | Else → **software**. |

| Tier | How volume/mute work | Persistence |
|---|---|---|
| hardware | CoreAudio `VirtualMainVolume` scalar + `Mute` property. | none (system) |
| ddc | Apple-Silicon IOAVService I²C DDC/CI, VCP 0x62 audio volume, 0–100; writes debounced **100 ms** per device; software mute (saved volume + 0); EDID match to the CoreAudio device by UID prefix `{vendor:04x}{product:04x}` or fuzzy name; re-probed on display changes; media-key repeats coalesced to an 80 ms floor. No Intel support (private IOAVService). | `ddcVolumes` (UID→0–100), `ddcMuteStates`, `ddcSavedVolumes` |
| software | FineTune attenuates inside its own tap pipeline: the device's visible volume (0–1) is multiplied into the **gain of every tapped app routed to that single device** (muted = 0). Apps FineTune isn't tapping (ignored apps, system sounds) are not attenuated by it (inferred from `effectiveVolume`). Menu-bar/media-key volume still works because FineTune owns the value. | `softwareDeviceVolumes` (0–1), `softwareDeviceMuteStates`, `softwareDeviceSavedVolumes` |

**Override UI**: Device Inspector toggle "Use FineTune's software volume" with an "Auto: Hardware|DDC|Software" badge; toggle hidden when auto-detect already yields software. Callout: "Turn on only if the volume slider doesn't work. FineTune remembers this for each device." Changing tier re-reads state and keeps mute intent across the boundary (`applyTierOverrideChange`). Intended fix for USB DACs/HDMI/DP outputs whose hardware slider is fake.

### 4.6 Device Inspector (output only; inline panel under the row in edit mode) (`Views/Sheets/DeviceDetailSheet.swift`, `Rows/DeviceInspector/*`)

| Field | Detail |
|---|---|
| Transport | Built-in, USB, Bluetooth, Bluetooth LE, AirPlay, HDMI, Virtual, Other (DisplayPort/Thunderbolt/aggregate/unknown show as "Other"). |
| Sample rate | Current nominal rate formatted "48 kHz"/"44.1 kHz". Becomes a **picker** only if the rate property is settable and >1 rates exist; writing refusal shows warning banner "Couldn't change sample rate. The device refused." (auto-clears 3 s). Live-updates via HAL listener and refreshes immediately after write. |
| Format | "<N>-bit PCM" from the physical stream format (row hidden if unavailable/non-PCM). |
| Device ID | The device **UID** with a copy button (tooltip "Copy device ID"/"Copied"). This is the value for `finetune://set-device`. |
| Hog-mode banner | 🔒 "In exclusive use by <process> (PID n)" when another process (not FineTune) has exclusive hog mode; live-updates via HAL listener. |
| Software-volume override | See §4.5. |

### 4.7 Device icons (`Models/DeviceIconCatalog.swift`, `Views/Components/DeviceIconPicker.swift`, `DeviceIconResolver.swift`, `DeviceIconCache.swift`)

| Item | Detail |
|---|---|
| Automatic icon | Driver-provided image (`kAudioDevicePropertyIcon`, cached LRU) else SF Symbol guess from name/transport: AirPods Pro/Max/(gen3), HomePod (mini), Apple TV, Beats, Mac Studio/mini, MacBook, iMac, Studio Display/Pro Display XDR; transport defaults hifispeaker (built-in/unknown), headphones (USB/BT/BLE), airplayaudio, waveform (virtual), bolt.horizontal (Thunderbolt), tv (HDMI/DP), speaker.wave.2 (aggregate). Input variants add iPhone/iPad, laptopcomputer, `cable.connector` (USB), `mic` fallback. |
| Override | Click the icon in edit mode → 300 pt popover: search field "Search icons" (matches symbol name + keywords; "No matching icons"), 300 pt grid with sections **Suggested** (automatic guess first, transport-family candidates, and for inputs the input guess), then 5 categories: Headphones & Earbuds, Speakers, Computers & Displays, Microphones, Connectors & Other (≈85 SF Symbols total). Selected/auto symbol highlighted. **Restore Default** button (disabled when no override). Override is an SF Symbol name; invalid names (e.g. hand-edited) silently fall back to automatic. Persistence `deviceIconOverrides` (UID → symbol). Works for input and output devices. |
| Where used | Device rows, device picker, edit rows, "Device" menu-bar icon style (and its flash). |

---

## 5. Per-app EQ (`Views/EQPanelView.swift`, `EQSliderView.swift`, `EQPresetPicker.swift`, `Models/EQPreset.swift`, `EQSettings.swift`, `UserEQPreset.swift`, `Audio/EQ/*`)

| Aspect | Detail |
|---|---|
| Scope | **Per app** (not per device); persisted `appEQSettings` {bandGains[10], isEnabled}. Pruned/reset with other per-app data. Default Flat, enabled. |
| Panel | Opens under the app row (animated). Header: **EQ on/off toggle** (bands dim to 30% and ignore input when off), middle slot (save/rename UI), **Preset** dropdown. Body: 10 vertical sliders (26 × 100 pt each) with tick marks and a 0 dB centre line. |
| Bands | 10 peaking filters (RBJ cookbook biquads, **Q = 1.4**) at **31.25, 62.5, 125, 250, 500, 1 000, 2 000, 4 000, 8 000, 16 000 Hz** (labels 32, 64, 125, 250, 500, 1k, 2k, 4k, 8k, 16k + "Hz"). |
| Range | **−12 … +12 dB**, continuous (drag), live "+3dB"-style label (integer-rounded) above the thumb during drag; scroll-wheel adjustable; non-finite values sanitized to 0. |
| Preset dropdown | Sections: **My Presets** (top, newest first) then the built-in categories. Label shows the matching preset's name or **"Custom"** (match = band gains equal a preset's; built-ins are checked first). Selecting a built-in replaces band gains **and** its settings; selecting a user preset copies **only band gains** (keeps the app's EQ on/off). Checkmark on current. |
| Save | If curve matches no preset → **＋** button ("Save current EQ as preset") → inline text field "Preset name" with ✓ / ✕ (Return/Esc). Stored with `isEnabled = true`; blank names rejected in UI. Names trimmed; empty fallback "Untitled"; duplicates auto-suffix Finder-style "Name (2)", "Name (3)". |
| Rename | If curve matches a **user** preset → ✎ button ("Rename preset") → same inline field. |
| Delete | ✕ icon on user-preset rows in the dropdown ("Delete preset <name>"). |
| Persistence | `userEQPresets` [{id UUID, name, settings, createdAt}] (global, shared by all apps); cleared by Reset All. |

Built-in presets (bands in order 31, 62, 125, 250, 500, 1k, 2k, 4k, 8k, 16k; dB):

| Category | Preset | Gains |
|---|---|---|
| Utility | Flat | 0 0 0 0 0 0 0 0 0 0 |
| | Bass Boost | 6 6 5 −1 0 0 0 0 0 0 |
| | Bass Cut | −6 −5 −4 −2 0 0 0 0 0 0 |
| | Treble Boost | 0 0 0 0 0 0 2 4 5 6 |
| Speech | Vocal Clarity | −4 −2 −1 −3 0 2 4 4 1 0 |
| | Podcast | −6 −4 −2 −1 0 2 4 3 1 0 |
| | Spoken Word | −8 −6 −3 −2 0 2 4 4 2 0 |
| Listening | Loudness | 5 4 2 0 −2 −2 0 2 4 5 |
| | Late Night | −6 −4 −2 0 0 1 2 2 1 0 |
| | Small Speakers | 3 4 5 2 0 1 2 2 1 0 |
| Music | Rock | 4 3 2 0 −1 0 2 3 2 1 |
| | Pop | 3 3 2 0 −1 1 2 3 3 4 |
| | Electronic | 7 6 4 0 −2 −2 1 3 4 3 |
| | Jazz | 3 2 1 0 0 0 1 2 2 1 |
| | Classical | 0 0 0 0 0 0 1 2 2 2 |
| | Hip-Hop | 6 5 4 0 −1 0 2 3 4 3 |
| | R&B | 4 4 3 1 −1 0 2 3 3 2 |
| | Deep | 5 6 4 1 −2 −2 0 1 2 1 |
| | Acoustic | 0 1 2 2 1 0 1 2 2 1 |
| Media | Movie | 4 4 3 −1 −1 1 3 3 2 1 |

(20 presets, 5 categories: Utility 4, Speech 3, Listening 3, Music 9, Media 1.) EQ processes only 2-ch stereo streams. No global/device-level 10-band EQ and no per-app spectrum display.

---

## 6. Input devices (popup Input tab), lock, Bluetooth

### 6.1 Input rows (`Views/Rows/InputDeviceRow.swift`)

Badge (mic fallback) · name · **mic mute button** (tooltips "Mute microphone"/"Unmute microphone"; `mic.fill`/`mic.slash.fill`) · slider (raw 0–1 scalar, no x² curve) · editable % (0–100). Click row (non-default) = `setLockedInputDevice` (sets default input **and** updates locked + preferred UID). Muted-at-0% handling same as outputs (unmute to 50%). No AutoEQ/inspector for inputs; hide, reorder and icon override do work.

### 6.2 Input policy ("Lock Input Device") (`AudioEngine.swift` ~L2000–2214)

| Setting | `appSettings.lockInputDevice` (default **true**), `lockedInputDeviceUID` (current lock), `preferredInputDeviceUID` (user's intent; survives disconnect) |
|---|---|
| Lock ON | Any default-input change not made through FineTune (macOS auto-switch on connect, System Settings, other apps) is reverted to the locked device. New input device connecting → restore lock + same 2 s/5 s grace window against auto-switch. When the preferred device reconnects the lock moves back to it. When the locked device disconnects, lock falls back to highest-priority alive input, else the built-in mic (doesn't overwrite *preferred*). Turning the toggle ON captures the current default input as locked + preferred. |
| Lock OFF | System controls the default input freely. A **disconnect of the current default input** still triggers priority-based fallback (`reEvaluateInputDefault`). Input priority list is therefore only used for fallback decisions (there is no priority-driven switch-on-connect for inputs). |
| Hide | Eye toggle in edit mode; `hiddenInputDeviceUIDs`; current default input always stays visible. |

### 6.3 Bluetooth connect UI (`Audio/Monitors/BluetoothDeviceMonitor.swift`, `PairedDeviceRow.swift`)

Shown in output-tab edit mode under header **"Paired"**: paired-but-disconnected Bluetooth **audio** devices (A2DP sink UUID 0x110B / HFP 0x111E), sorted by name, de-duplicated against connected output names (covers IOBluetooth/CoreAudio timing). Row: icon (AirPods Pro/Max/gen3, HomePod, Beats, generic headphones), name, **Connect** button → spinner while connecting; timeout **12 s**; inline error "Couldn't connect" or "Connection timed out" (clears after 4 s). If Bluetooth is off: "Turn on Bluetooth to connect devices". Refreshed on popup open and after any CoreAudio device-list change; observes power on/off notifications. All IOBluetooth calls on a dedicated serial queue.

---

## 7. AutoEQ headphone correction (`Audio/AutoEQ/*`, `Models/AutoEQProfile.swift`, `Views/Components/AutoEQPicker.swift`, `AutoEQSearchPanel.swift`; guide/autoeq.md)

| Aspect | Detail |
|---|---|
| Scope | **Per output device UID** (`deviceAutoEQ`: UID → {profileID, isEnabled}). Applied to every tapped app routed to that device, **after per-app EQ**, before loudness stages. |
| Eligibility (`supportsAutoEQ`) | Wand button appears only on devices that are likely headphones: **not** HDMI, DisplayPort, AirPlay, virtual; **built-in only when the headphone jack data source (`'hdpn'`) is active**; names containing "HomePod", "Apple TV", "Studio Display", "Pro Display XDR" excluded; everything else (BT, USB, Thunderbolt, aggregate, unknown) allowed. |
| Entry | Wand-and-sparkles icon on the device row (tooltip "AutoEQ correction"/"Close AutoEQ") → 260 pt popover. |
| Catalog source | `https://raw.githubusercontent.com/jaakkopasanen/AutoEq/master/results/INDEX.md` parsed into entries (`- [Name](./path) by Source [on Rig]`); duplicates by name keep the best source by priority **oratory1990 > crinacle > Rtings > Innerfidelity > Super Review > Headphone.com Legacy**. Cached in `~/Library/Application Support/FineTune/autoeq-catalog.json`, TTL **7 days**, background refresh when stale; shows catalog error text in red if first fetch fails. Individual profile = `<path>/<Name> ParametricEQ.txt` fetched on demand and cached at `…/FineTune/AutoEQ/fetched/<id>.txt` for offline use. |
| Search | Search field "Search headphones…" (autofocus, clear button); **150 ms debounce**; fuzzy ranking (normalized-name match + edit distance); max 50 results with "Showing N of M results"/"N results"; "No profiles found"; "Loading headphone catalog…"; empty query shows "Type to search headphones" or the **FAVORITES** list; favorites float to the top of results (separated by a divider). Keyboard: ↓ ↑ move highlight, Return selects, Esc closes. Each row shows name, source (measuredBy) and a ☆/★ favorite toggle; selected profile has a checkmark. |
| Favorites | `favoriteAutoEQProfiles` (set of profile IDs; global). |
| Selected-profile card | Name + source ("Imported" for imported), ☆/★ favorite, ✕ "Remove correction profile" (back to "No correction active"), and two mini switches: **Correction** (per-device enable; lets you A/B without removing) and **Preamp** (global). "Loading profile…" state while fetching. Row subtitle on the device shows profile name, "(off)" when disabled. |
| Preamp | `autoEQPreampEnabled` (default true; **global**, not per device). On = apply profile's negative preamp (clamped ±30 dB) before the filters; off = skip preamp and rely on the soft limiter. |
| Import | Button "Import ParametricEQ.txt…" (popup is dismissed first so the file panel isn't hidden) → `NSOpenPanel` (plain-text files, single). Display name = file name without extension; stored as `~/Library/Application Support/FineTune/AutoEQ/<UUID>.txt` + `<UUID>.name`; auto-assigned to the device and enabled. Error "Could not read profile — check file format" (3 s). Imported profiles appear in the same search list as "Imported". Imported files persist (Reset All clears selections and favorites but does not delete the files). |
| File format | EqualizerAPO ParametricEQ: `Preamp: -6.2 dB`; `Filter N: ON PK|PEQ|LS|LSC|HS|HSC Fc <Hz> Gain <dB> Q <q>`; lines starting `#` ignored; only filters marked `ON`; Fc>0, Q>0, |gain| ≤ 30 dB; **max 10 filters** (extras dropped); file rejected if no valid filters. Shelf/peaking only (no LP/HP/notch). |
| DSP | Cascade of biquads (`vDSP_biquad`), coefficients recomputed for the device's actual sample rate relative to the profile's `optimizedSampleRate` (48 kHz); atomic setup swap, NaN-safe. Stereo-only. Re-applied when taps switch devices; in-memory cache warmed at launch for profiles in use. |

---

## 8. Loudness features (`Audio/Loudness/*`, `Views/Settings/Tabs/AudioTab.swift`)

User-visible: **one switch**, Settings → Audio → Volume → **"Loudness Compensation — Boost low frequencies at low volume"**. Internally the switch writes **both** `appSettings.loudnessCompensationEnabled` and `appSettings.loudnessEqualizationEnabled` (`setUnifiedLoudnessEnabled`); the toggle reads as ON only if both are true. Both default **false**. (Your settings.json has both true.) Changes apply immediately to all live taps and to new taps.

| Feature | What the user hears | Implementation |
|---|---|---|
| **Loudness Compensation** (equal-loudness contour) | At low listening levels bass and treble are boosted to counter the ear's reduced sensitivity; flat (bypassed) at "reference" level. | ISO 226:2023 contours; estimated phon = 20 + 60·√v where v = *device volume × per-app slider* (boost excluded), reference 80 phon (v = 1 → flat); coefficients recomputed only if phon changes ≥ 1; target curve (normalized at 1 kHz) is fitted by a **4-section cascade: low shelf 80 Hz Q 0.707, peak 180 Hz Q 0.7, peak 3.2 kHz Q 0.7, high shelf 10 kHz Q 0.85**. Updates on device volume changes, app volume changes, device switches. |
| **Loudness Equalization** (leveler) | Evens out perceived loudness: gently lifts quiet passages, trims loud ones, so volume jumps between content are smaller. | K-weighted loudness measurement (400 ms window, 100 ms hop; detector attack 25 ms / release 600 ms) → gain computer: target **−12 dB**, max boost **+6 dB**, max cut **−4 dB**, soft-knee compressor threshold target+6 dB, ratio 1.6:1, knee 8 dB; noise-floor guard (< −40 dB signal ⇒ boost capped at +0.5 dB); gain smoothing attack 250 ms / release 3 s. Runs **before** compensation. |

Hard-coded parameters; no per-app or per-device control; stereo-only.

---

## 9. Settings window (⌘, / gear) (`Views/Settings/*`)

Window 720 × 560, title "FineTune Settings", tabs with SF symbols: General (gearshape), Audio (speaker.wave.2), Shortcuts (command), Updates (arrow.triangle.2.circlepath), About (info.circle). A SwiftUI `Settings` scene; closing it does not quit the app. Rows are "title + description + trailing control" cards.

### 9.1 General

| Section | Setting | Control / options / default | Key |
|---|---|---|---|
| General | Launch at Login — "Start FineTune when you log in" | switch, default off; registers a login item | `appSettings.launchAtLogin` |
| | Theme — "Match macOS, or lock to Light or Dark" | 3 tiles with mockups: **System** (default), **Light**, **Dark** | `appSettings.appearance` = `system|light|dark` |
| | Device Disconnect Alerts — "Show notification when an audio device disconnects" | switch, default on; gates *all three* notifications in §12 | `appSettings.showDeviceDisconnectAlerts` |
| Menu Bar | Icon Style — "How FineTune appears in your menu bar" | **5** icon buttons: **Default** (app's own asset `MenuBarIcon`), **Speaker** (`speaker.wave.2.fill`; live volume glyph), **Device** (`headphones`; shows current default output's symbol), **Waveform** (`waveform`), **Equalizer** (`slider.vertical.3`). Applies instantly. README says four styles; code has five. | `appSettings.menuBarIconStyle` = `Default|Speaker|Device|Waveform|Equalizer` |
| | Popup Size — "Smaller fits more on screen; larger leaves more breathing room." | 3 tiles with mini mockups: Compact / **Comfortable** / Spacious (§2) | `appSettings.popupSize` |
| Data | Reset All Settings — "Clear all volumes, EQ, and device routings" | red **Reset** → confirmation dialog "Reset all settings?" / "This cannot be undone." [Reset (destructive) / Cancel] | — |

**Reset All** (`SettingsManager.resetAllSettings` + `AudioEngine.handleSettingsReset` + system-sounds back to Follow Default): clears volumes, boosts, routing, mutes, per-app EQ, pins, ignores, all app-wide settings (back to defaults, which also unregisters launch-at-login and clears stored custom shortcuts), locked/preferred input, DDC and software device volumes/mutes, tier overrides, icon overrides, both priority lists, hidden devices, AutoEQ selections/favorites/preamp, device-selection modes, user EQ presets. Live taps are kept but reset to unity/unmuted/flat EQ/no AutoEQ/loudness off, then settings are re-applied. Imported AutoEQ files and the catalog cache stay on disk. Whether the KeyboardShortcuts library's own stored shortcuts are cleared is unverified.

Menu-bar icon behaviour (`Views/MenuBar/*`):
- Volume buckets for Speaker style (and mute button, HUD): <1% `speaker.fill`; <34% `wave.1`; <67% `wave.2`; ≥67% `wave.3`; muted `speaker.slash.fill`; NaN → zero.
- **Device-switch flash**: whenever the default output changes (or a media key / volume key fires), **all styles** briefly (**1.1 s**, matching HUD hide delay; 0.18 s cross-fade) show the new default device's SF Symbol, then revert. Device symbol resolution: override → automatic symbol of the current default (if alive) → highest-priority alive device → fallback `hifispeaker`.
- Launch image computed from the chosen style so the wrong icon never flashes at startup.

### 9.2 Audio

| Section | Setting | Control / range / default | Key / behaviour |
|---|---|---|---|
| Volume | Default Volume — "Initial volume for new apps" | slider **10%–100%** + editable % (280 pt), default **100%** | `appSettings.defaultNewAppVolume` (gain 0–1; applies to apps with no saved volume) |
| | Loudness Compensation | switch → §8 | two keys |
| Devices | Lock Input Device — "Prevent auto-switching when devices connect" | switch, default on | `appSettings.lockInputDevice` (+ `lockedInputDeviceUID`, `preferredInputDeviceUID`) |
| | System Sounds — "Where alerts and effects play" | device picker (trigger 160 pt): **System Audio** (= follow macOS default) or a specific output device | `systemSoundsFollowsDefault` (default true); explicit choice calls `setSystemOutputDevice` and sets follow=false |
| | Alert Volume — "Volume for alerts and notifications" | slider 0–100% + editable % | OS "alert volume"; read via AppleScript, **polled every 2 s** while the tab is open (no CoreAudio listener exists); writes debounced 100 ms through a child `osascript` |

### 9.3 Shortcuts

| Section | Setting | Detail |
|---|---|---|
| Volume | Volume Step — "How much each keypress changes the volume. Applies to media keys, configured hotkeys, and arrow-key nav in the popup." | menu: **Coarse (12.5%)** = 1/8, **Normal (6.25%)** = 1/16 *(default)*, **Fine (3.13%)** = 1/32, **Extra-Fine (1.56%)** = 1/64. Key `appSettings.volumeHotkeyStep` = `coarse|normal|fine|extraFine`. Step is in slider-fraction space (so per-app steps are x²-shaped in gain). Note the URL `step-volume` uses a fixed 5%. |
| Media Keys | Media Keys Control — "Use F11/F12 (or volume keys) to control FineTune" | switch, code default **true** (README says opt-in; your file has false). Key `mediaKeyControlEnabled`. Needs Accessibility; if untrusted an inline strip appears: "FineTune needs Accessibility to intercept F10 / F11 / F12." + **Grant ↗** (registers app and opens System Settings); after grant shows animated shield + "Granted" pill and "Access granted — volume keys now control FineTune." (1.2 s). If the tap goes offline (kernel disabled it twice within 5 s, typically after sleep/stall) an orange card "Media keys offline — The system disabled FineTune's event tap — usually after a sleep/wake cycle or a main-thread stall. Retry to reinstall it." + **Retry**. |
| | HUD Style — "How the volume indicator appears" | shown only when media keys are on **and** trusted: 2 thumbnails **Tahoe** (default) / **Classic** (`hudStyle` = `tahoe|classic`). No "HUD off" option in code (docs mention one). |
| Hotkeys | 4 recorders (KeyboardShortcuts.Recorder; **no defaults**, empty until user records; clear supported) | **Toggle FineTune Popup** ("Show or hide the menu bar popup"); **App Volume Up** ("Raise volume for the app playing audio"); **App Volume Down**; **App Mute** ("Mute or unmute the app playing audio"). Stored in `appSettings.customShortcuts` keyed `togglePopup`, `frontmostAppVolumeUp`, `frontmostAppVolumeDown`, `frontmostAppMuteToggle` as `{keyCode (Carbon), modifiers}`; settings.json is source of truth and is pushed into KeyboardShortcuts at launch. |

### 9.4 Updates (Sparkle)

"Software Updates": **Automatic updates** switch ("Check for new versions automatically", maps to Sparkle `automaticallyChecksForUpdates`) and "Last checked" row ("Version 1.9.0 · 3 hr ago" / "Never checked") + **Check Now**. Updater is started manually without launch-time UI. Sparkle's own default for automatic checks is not overridden (see Unsure).

### 9.5 About

96 pt app icon, "FineTune", "Version X.Y.Z (build)", chips **Donate** (♥ pink on hover, Ko-fi) and **Star on GitHub** (★ yellow on hover), footer "GPL-3.0 · © 2026 Ronit Singh".

---

## 10. Keyboard, hotkeys, scroll wheel

### 10.1 Popup keyboard navigation (`PopupKeyboardNavModel.swift`, `MenuBarPopupView.handleKeyPress`)

Row order = active tab's visible devices (priority order) then displayable apps (pinned-active, pinned-inactive, others). Disabled while in edit mode. A fresh popup opens with no highlight; the first recognized key "wakes" navigation (↑/↓ only wake onto the default output device row, or the first row; action keys wake and act on the default row in the same press). Holding a key repeats (`.down` + `.repeat`).

| Key | Action |
|---|---|
| ↑ / ↓ | Move selection (stops at ends; auto-scroll to centre). |
| ← / → | Volume −/+ on the selected row by the Volume Step; **Shift = 2× step**. App rows use slider-space + x² curve with the same mute edge rules as hotkeys; device rows step the raw scalar; input rows too. |
| M | Toggle mute on the selected row (app, pinned app, output or input device). |
| Return / Space | Device row: set as default output (or locked input on Input tab) and **dismiss the popup**. App row: expand/collapse EQ panel. |
| Tab | On a device row: switch Output ↔ Input tab. |
| 0–9 | Starts **keyboard % entry** on the selected row: digits append (max 4), Backspace deletes, Return commits (accepted 0–100), Esc cancels; first responder stays on the popup (no text field). |
| Esc | See §2 escape order. |

Mouse-initiated % edits and keyboard nav coexist (the popup reclaims nav focus afterwards).

### 10.2 Global hotkeys (`Shortcuts/*`)

| Hotkey | Behaviour |
|---|---|
| Toggle FineTune Popup | Locates FineTune's `NSStatusItem` (KVC into `NSStatusBarWindow`, concrete class name `NSSceneStatusItem` on macOS 26 else `NSStatusItem`; skips per-Space replicants), activates the app if needed, and posts a synthetic left-mouse-down on the status button (re-uses FluidMenuBarExtra's toggle + edge framing). |
| App Volume Up / Down | Adjust the **target app**'s slider by the Volume Step in slider space (then x² → gain). Volume-up while muted **unmutes**; volume-down: muted & audible after step → unmute, unmuted & reaching ≤0.1% → auto-mute. **Hold repeats**: initial delay 450 ms then every 60 ms (software key-repeat). Shows the per-app HUD. |
| App Mute | Toggles mute of target app (no repeat). Per-app HUD. |

**Target ("active") app resolution** (`TargetAppResolver`): candidates = apps with a bundle ID that are *audible right now* (`kAudioProcessPropertyIsRunning`), minus FineTune and `com.apple.systemsoundserverd`/`com.apple.coreaudiod`. (1) If the **frontmost app** is among them → it. (2) else the **last targeted** app if still audible. (3) else the first audible app (alphabetical list order). (4) If nothing is audible → the **frontmost non-FineTune app**, else the last non-FineTune app that was frontmost (tracked via `NSWorkspace.didActivateApplicationNotification`). If the chosen app has no FineTune tap (not in the list) → a **"Not controlled by FineTune"** HUD naming the app (or "FineTune isn't controlling this app yet").

### 10.3 Media keys (`Audio/Keys/MediaKeyMonitor.swift`)

HID-level `CGEventTap` (`cghidEventTap`, head-insert, default) on NX_SYSDEFINED media-key subtype 8: key codes sound-up (0), sound-down (1), mute (7; auto-repeat of mute dropped). Swallowed so macOS's native HUD/step doesn't double-fire. Drives the **default output device** through FineTune's pipeline (works where macOS keys are greyed out on USB/HDMI devices with fake hardware sliders).

| Aspect | Detail |
|---|---|
| Step | Volume Step (§9.3) in slider space (tier-aware mapping). |
| Mute semantics | Volume up from muted → unmute; down → auto-mute at ≤0.1% and unmute if audible again; mute key toggles. (macOS HUD parity.) |
| HUD / icon | HUD shown unless the popup is open; also the **menu-bar icon flashes** the device symbol on every key event. |
| Feedback pop | Plays system `volume.aiff` (fallback Tink) at the right gain, honouring macOS "Play feedback when volume is changed"; **Shift** inverts the preference for that press, **Option+Shift** follows it; 150 ms cooldown; software tier scales the pop by the same curve. |
| DDC | Repeats coalesced to ≥80 ms. |
| Resilience | Re-enabled after wake/session-active, disabled on sleep; ghost-tap probe 1.5 s after start/wake (marks offline if the kernel dropped it); watchdog: one auto re-enable, second disable within 5 s ⇒ "offline"; AX revocation tears down and surfaces the permission strip; "suppression degraded" detection (macOS's own sound-settings notification arriving ≤500 ms after our swallow ⇒ HUD moves to 25% from left so it doesn't overlap the native HUD). Brief first-keypress miss after launch is documented as a WindowServer hand-off quirk. |

### 10.4 Scroll wheel (`Views/Components/ScrollWheelStep*.swift`)

Hovering a slider installs a local scroll monitor that **consumes the scroll**: app sliders, device sliders (output & input), EQ band sliders, Tahoe-HUD slider. Sensitivity = range/200 per scrolled point ("200-pt trackpad swipe ≈ full range"); legacy mouse wheels (non-precise) move a fixed ±10 units per detent (= 5% of range; 1.2 dB on EQ); respects natural-scroll direction inversion; momentum tail ignored so releasing the trackpad freezes the slider; clamped to range.

---

## 11. Media-key HUD and per-app HUD (`Views/HUD/*`)

| Aspect | Detail |
|---|---|
| Window | Borderless non-activating `NSPanel`, floating level, all Spaces, fullscreen-auxiliary, follows theme preference, fade in 0.12 s / out 0.11 s (0.08 s with Reduce Motion), **hides after 1.1 s** (restarts on each event; hover pauses the timer for Tahoe), VoiceOver announcement ("<device>, volume 40 percent" / "muted"). |
| When shown | Media-key volume/mute events (device HUD); hotkey per-app volume/mute (per-app HUD). **Not** shown while the popup is open. Device HUD is also skipped when the frontmost app has a full-screen-sized window on the main screen (per-app HUD isn't subject to that check). |
| **Tahoe style** (default) | 300 × 72 pill, top-right of main screen (8 pt inset), shows device name, speaker glyph (volume bucket, slashed when muted/0%), tick-dot track, and "NN%". **Interactive**: click/drag the slider to set the default device volume (same mute edge rules as keys, plus feedback pop); scroll wheel works; hover keeps it open. |
| **Classic style** | 200 × 200 centred translucent rounded square, 140 pt above the bottom of the screen, big speaker icon + **16 segment tiles** (Apple's pre-Tahoe look); click-through. |
| **Per-app HUD** | Always Tahoe-layout 300 × 72 (non-interactive) with the app's icon and name, a bar + "NN%" (or muted state); "Not controlled by FineTune" variant. |

---

## 12. Notifications (`AudioEngine.swift` ~L1640–1800)

All gated by **Device Disconnect Alerts**; banner only, silent; only fire when at least one tapped app was affected.

| Title | Body | Trigger |
|---|---|---|
| Audio Device Disconnected | `"<device>" disconnected. N app(s) switched to <fallback>` | a device used by tapped apps disappears |
| Audio Device Reconnected | `"<device>" is back. N app(s) switched back.` | device returns and apps with persisted routing are restored |
| Default Audio Device Changed | `N app(s) switched to "<device>"` | a genuine (non-FineTune) default-output change moved follow-default apps |

Also: first-launch notification authorization prompt (alerts only).

---

## 13. Ignore, pin, hide (visibility management)

| Feature | UI | Behaviour | Persistence |
|---|---|---|---|
| **Pin app** | Edit mode (pencil) → app grid (2 columns) → pin button on each app (tooltip "Pin app"/"Unpin app") | Keeps the row visible when the app isn't playing, so volume/EQ/routing can be preconfigured; active+pinned sort first. Pin and ignore are mutually exclusive. | `pinnedApps`, `pinnedAppInfo` |
| **Ignore app** | Edit mode eye button ("Ignore app"/"Stop ignoring") | FineTune stops touching the app: tap is destroyed so audio returns to normal macOS routing; row hidden; **all its saved per-app settings (volume, boost, mute, routing, EQ, mode, selections) are deleted** (and unpinned). Un-ignoring creates a fresh tap immediately if running. Recommended for DAWs, Rogue Amoeba apps, VoIP/call apps (FaceTime, WhatsApp) where tapping breaks echo cancellation. Edit mode has a lower **"Ignored"** section (A–Z, dimmed icons, eye-slash to restore). | `ignoredApps`, `ignoredAppInfo` |
| **Hide device** | Eye in device edit rows (output and input) | Removes from the main lists, pickers and keyboard nav; default device can't be hidden; edit mode still shows it. | `hiddenOutputDeviceUIDs`, `hiddenInputDeviceUIDs` |
| Per-app prune | `SettingsManager.pruneStaleSettings` exists (removes default-valued entries of absent, unpinned, unrouted apps) but **has no call site** in the app. | | |

---

## 14. URL scheme (`Utilities/URLHandler.swift`, `guide/url-schemes.md`)

Handled in `AppDelegate.application(_:open:)`. App identifier = bundle ID (or `name:<App Name>` for apps without one). `app=` / value pairs are parsed **in order** (so several apps per URL work). Unknown action/scheme is only logged. No results are returned (fire-and-forget; use `open "finetune://…"`).

| Action | URL | Parameters / ranges | Behaviour |
|---|---|---|---|
| set-volumes | `finetune://set-volumes?app=ID&volume=N[&app=ID2&volume=M…]` | N integer **0–100** (percent of the *gain* scale, linear: 50 → gain 0.5, **not** the slider/x² position; invalid pair skipped) | Active app → set now. Not active → stored for later (works for pinned/known inactive). **Boost cannot be set via URL**; docs' "up to 400 with boost" and the gaming example `volume=400` are not supported by the code (rejected as invalid). |
| step-volume | `finetune://step-volume?app=ID&direction=up\|down` (also `+`/`-`) | fixed **5% of slider position**, clamped 0–1, via x² mapping | Active apps only (silently ignored if not running). |
| set-mute | `finetune://set-mute?app=ID&muted=true\|false[&app=…&muted=…]` | bool: `true/1/yes`, `false/0/no` | Active or inactive. |
| toggle-mute | `finetune://toggle-mute?app=ID[&app=ID2…]` | | Active or inactive. |
| set-device | `finetune://set-device?app=ID&device=DEVICE_UID` | device = CoreAudio UID (copy from Device Inspector) | Active apps only; single-mode explicit routing. No way to select "follow default" or multi via URL. |
| reset | `finetune://reset[?app=ID&app=ID2…]` | none = all **active** apps | Volume → 100% (gain 1.0), unmute; boost/EQ/routing untouched; inactive named apps handled via settings. |

Documented use cases: meeting mode (mute others), focus playlist, Shortcuts "Open URL", Raycast, Terminal. Docs list common bundle IDs (Spotify `com.spotify.client`, Music `com.apple.Music`, Chrome `com.google.Chrome`, Safari `com.apple.Safari`, Discord `com.hnc.Discord`, Slack `com.tinyspeck.slackmacgap`, Zoom `us.zoom.xos`, Firefox `org.mozilla.firefox`, Arc `company.thebrowser.Browser`) and `osascript -e 'id of app "Name"'`.

---

## 15. System sounds & alert volume

- **System Sounds device** (Settings → Audio): "System Audio" = follow macOS default output (stored `systemSoundsFollowsDefault`, default true; re-validated at launch and kept in sync on every default-device change) or an explicit device (stops following). If macOS changes the system-output device externally, the follow flag is flipped off to match reality.
- **Alert Volume**: mirror of System Settings → Sound → Alert volume (0–100%), live-synced every 2 s while Settings → Audio is visible.

---

## 16. Persistence reference (`settings.json`, debounced atomic save)

Writes debounce 500 ms (atomic file write on a utility queue); `flushSync` on quit. On decode failure the file is copied to `settings.backup.json` and defaults are used. Every field decodes tolerantly (missing → default). Schema `version` currently **12** (v1.9.0). Full key list: `version, appVolumes, appDeviceRouting, appMutes, appBoosts, appEQSettings, appSettings{launchAtLogin, menuBarIconStyle, defaultNewAppVolume, lockInputDevice, showDeviceDisconnectAlerts, loudnessCompensationEnabled, loudnessEqualizationEnabled, hudStyle, mediaKeyControlEnabled, volumeHotkeyStep, customShortcuts, appearance, popupSize}, systemSoundsFollowsDefault, appDeviceSelectionMode, appSelectedDeviceUIDs, lockedInputDeviceUID, preferredInputDeviceUID, pinnedApps, pinnedAppInfo, ignoredApps, ignoredAppInfo, ddcVolumes, ddcMuteStates, ddcSavedVolumes, softwareDeviceVolumes, softwareDeviceMuteStates, softwareDeviceSavedVolumes, deviceVolumeTierOverride, deviceIconOverrides, outputDevicePriority, inputDevicePriority, hiddenOutputDeviceUIDs, hiddenInputDeviceUIDs, deviceAutoEQ, favoriteAutoEQProfiles, autoEQPreampEnabled, userEQPresets`.

Other on-disk data: `~/Library/Application Support/FineTune/autoeq-catalog.json`, `AutoEQ/<uuid>.txt|.name` (imports), `AutoEQ/fetched/<id>.txt` (cache), `settings.backup.json`. Per-device identity throughout is the CoreAudio **UID** (stable across reboots); per-app identity is bundle ID / `name:…`.

---

## 17. Defaults at a glance

| Setting | Default |
|---|---|
| Launch at login | off |
| Theme | System |
| Disconnect alerts | on |
| Menu-bar icon | Default |
| Popup size | Comfortable |
| Default new-app volume | 100% (min selectable 10%) |
| Boost | 1× |
| Loudness (both) | off |
| Lock input device | on |
| Volume step | Normal (6.25%) |
| Media-key control | on (needs Accessibility) |
| HUD style | Tahoe |
| Hotkeys | none assigned |
| System sounds | follow default |
| AutoEQ preamp | on |
| EQ | Flat, enabled |
| Automatic updates | Sparkle default (unverified) |

---

## 18. Design/interaction details worth copying (cross-cutting)

- Liquid-Glass-style slider: thin capsule track, thumb only visible on hover/drag; rows have hover highlights; spring animations (response 0.3, damping ~0.75–0.85); respects Reduce Motion for HUD/animations.
- Row height 28 pt content, min touch target 16 pt, percentage text fixed 40 pt wide to avoid layout shift, per-app slider width 140 pt.
- Everything has tooltips (`.help`) and VoiceOver labels/announcements (HUD, mute, boost, EQ, AutoEQ).
- Per-app and per-device states are *always restorable*: changes made while an app/device is absent are written to settings and applied when it appears.
- FineTune never changes system default volume for apps; per-app gain lives only inside its taps. Device-level hardware volume is the real system volume.
- Tests (not user-facing) cover: settings migration fixtures (v10/v11), biquad math, crossfade, loudness, media-key decoding/lifecycle, HUD, device priority, URL parsing, keyboard nav, tier selection, menu-bar icon resolver.

---

## Unsure / needs verification

1. **Minimum macOS**: Xcode target + appcast say 15.4; README says 15.0 (appcast template says 15.0). Treat 15.4 as the real floor.
2. **Media Keys default**: code default `true`; README calls the feature opt-in and the settings file here has `false`. Possibly changed between releases (v1.9.0 code wins).
3. **HUD off switch**: troubleshooting says "disable the HUD", but `HUDStyle` has only `tahoe`/`classic`; no off option found.
4. **URL docs vs code**: docs say volume up to 400 with boost; code accepts only 0–100.
5. **Reset All and hotkeys**: `customShortcuts` is cleared, but whether KeyboardShortcuts' own UserDefaults copy is cleared (and registered hot keys unregistered until relaunch) wasn't traced.
6. **Sparkle automatic-check default**: no `SUEnableAutomaticChecks` in Info.plist; first-run behaviour (permission prompt vs default) relies on Sparkle defaults; not verified.
7. **App-icon click (AppleScript `reopen/activate`)**: no Apple-Events usage description/entitlement declared; may prompt or silently fail on some systems (the code itself notes a similar failure for `set volume`).
8. **Software-volume scope**: inferred (from `effectiveVolume`) that software tier attenuates only FineTune-tapped, single-device-routed apps, not untapped system audio; not confirmed at runtime.
9. **Multi-device mode details** (clock drift compensation, latency alignment across devices) were not studied beyond aggregate planning.
10. **Input device info button** in edit mode appears but does nothing (expand guarded for outputs); may be a bug or intentional.
11. **Installed copy** on this Mac writes settings `version: 10` — older than the v1.9.0 source; features visible in your screenshots could differ slightly from this source.
12. DDC behaviour is Apple Silicon only (private IOAVService); Intel Macs get no DDC tier (not explicitly gated, inferred).

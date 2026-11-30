# FineTune audio engine notes (for the new menu-bar audio app spec)

Source read: a clone of `ronitsingh10/FineTune` at tag v1.9.0 plus one commit (`2285279`, 2026-07-09), 61 commits of history, GPL-3.0, deployment target macOS 15.4. Nothing was built or run. Paths below are relative to `FineTune/Audio/` unless noted. Issues, PRs and discussions were read with `gh` on 2026-11-30.

Evidence tags used throughout:

- **[V]** verified by reading the FineTune code (file:line given)
- **[H]** verified in the macOS SDK headers on this Mac (`CoreAudio.framework/Headers`, Xcode 27.2)
- **[R]** reported by users or the maintainer on GitHub (not independently measured)
- **[I]** my inference. Needs an experiment before it goes into the spec as fact.

---

## 0. Key findings (read this first)

1. FineTune is **per-app only**. It creates one `CATapDescription` + one private aggregate device + one IOProc per audio-producing app, all with `muteBehavior = .mutedWhenTapped` [V] (`Engine/ProcessTapController.swift:530-577`). There is **no global tap anywhere**. `initStereoGlobalTapButExcludeProcesses` exists in the SDK [H] and is never called [V] (grep over the whole tree). Apple's own system sounds daemons are deliberately removed from the app list [V] (`Monitors/AudioProcessMonitor.swift:19-60`), so they are never tapped and never reach a second device.
2. Multi-device output is **one stacked aggregate per app** with the tap and N hardware sub-devices. The HAL does the fan-out, clocking, resampling and latency alignment. FineTune writes **one** buffer and has no per-device DSP, no per-device gain and **no per-device delay** [V]. None of `kAudioSubDeviceExtraOutputLatencyKey`, `kAudioSubDevicePropertyExtraLatency`, drift-quality keys, `kAudioDevicePropertyLatency`/safety offset, or buffer-size properties is used [V] (grep). Fine delay trim is therefore a genuinely new feature, and the SDK gives a ready lever for it [H] (section 2.5).
3. **Latency**: FineTune sets no buffer size anywhere [V], so the aggregate runs at whatever the HAL picks. The maintainer says the cost is "one I/O buffer hop, ~10-13 ms at 48 kHz/512 samples" [R] (#98). Users on Bluetooth report ~0.5 s [R] (#81, #95, #379, #424), which one buffer hop cannot explain. The DSP itself adds zero latency (no look-ahead, no FIR) [V].
4. **Guitar/DAW**: any app that outputs audio is tapped by default ("always-on strategy", `Engine/AudioEngine.swift:1192`). The only escape is the manual per-app **Ignore** (added v1.4.0, #98), which tears the tap down [V] (`AudioEngine.swift:467-478`). Users with Focusrite/Scarlett report audible added latency in Logic/GarageBand until they quit the app [R] (#359, #204 comment). A DAW tap also runs through the output gate that mutes the first buffer and fades in 40 ms after 200 ms of silence [V], which is bad for percussive guitar material.
5. **Two things in FineTune can interfere with the UMC202HD by default**: `lockInputDevice` defaults to **true** [V] (`Settings/SettingsManager.swift:34,71`) and reverts any change of the default input device (`AudioEngine.swift:2004-2060`); and the "restore confirmed default output" logic fights macOS auto-switching when a new USB device appears (`AudioEngine.swift:1679-1740`). Both are reported as bugs with audio interfaces [R] (#442, #459).
6. **IOProc dispatch queue**: FineTune passes a non-NULL `DispatchQueue(qos: .userInitiated)` to `AudioDeviceCreateIOProcIDWithBlock` (`ProcessTapController.swift:30,663`), and its comment (lines 28-29) claims the callback still runs on the HAL real-time thread. The SDK header says the opposite: "All IOBlocks are dispatched synchronously ... If this value is NULL, then the IOBlock will be directly invoked" [H] (`AudioHardware.h` ~line 1384). So the DSP very likely runs on a GCD worker that the HAL thread blocks on. That is avoidable jitter. **New app: pass NULL.** [I for the runtime behaviour, H for the header text]
7. **Whether the two built-in outputs can sound at once is unverified on this Mac.** A reported UID `BuiltInHeadphoneOutputDevice` next to `BuiltInSpeakerDevice` (#439) suggests separate HAL devices on recent macOS [R], but FineTune's own code still treats the jack as a data source ('hdpn' on the built-in device) (`Extensions/AudioDeviceID+Classification.swift:94-107`) [V]. The existing Audio MIDI Setup stack `~:AMS2_StackedOutput:0` is the cheapest experiment: if it already plays on both, the HAL allows it. With the jack unplugged `system_profiler SPAudioDataType` here shows only "MacBook Air 스피커" at 44100 Hz.

---

## 1. Signal flow per app

### 1.1 Objects and APIs [V]

No `AVAudioEngine`, no `AUGraph`, no AudioUnits anywhere (grep). Only raw Core Audio HAL:

| Step | API | Where |
|---|---|---|
| Find apps | `kAudioHardwarePropertyProcessObjectList` + `kAudioProcessPropertyIsRunning` listeners, 10 s safety poll | `Monitors/AudioProcessMonitor.swift:~120-190` |
| Create tap | `CATapDescription` + `AudioHardwareCreateProcessTap` | `ProcessTapController.swift:530-577` |
| Wrap in aggregate | `AudioHardwareCreateAggregateDevice` (private, with tap list and sub-device list) | `:357-413, :610` |
| Wait ready | `waitUntilReady(timeout: 2.0)` | `:618`, `Extensions/AudioObjectID+Readiness.swift` |
| Disable hardware inputs | `kAudioDevicePropertyIOProcStreamUsage` | `:460-496` |
| Process | `AudioDeviceCreateIOProcIDWithBlock` + `AudioDeviceStart` | `:663, :692` |
| Teardown | stop, destroy IOProc, destroy aggregate, destroy tap (strict order) | `Engine/TapResources.swift:30-70` |
| Crash safety | signal handler destroys tracked aggregates; startup scan removes `FineTune-*` aggregates | `Engine/CrashGuard.swift`, `Engine/OrphanedTapCleanup.swift` |

### 1.2 Tap and mute behaviour [V]

- Two tap flavours (`createProcessTap`, `:530-577`):
  - **Stream tap** `CATapDescription(processes:deviceUID:stream:)` only for apps that *follow the system default*, tied to the default device's first output stream. This preserves multichannel layout.
  - **Stereo mixdown tap** `CATapDescription(stereoMixdownOfProcesses:)` for explicitly routed apps and as the fallback when the stream tap fails. `preferredTapSourceDeviceUID` decides (`AudioEngine.swift:1798-1802`).
- `muteBehavior = .mutedWhenTapped`, `isPrivate = true` for both. SDK semantics [H]: audio is sent to hardware *until the tap is read by another client*, then the original path is muted. So while FineTune's IOProc runs, the app's own path to the device is silenced and FineTune's aggregate is the only path. If FineTune dies, the aggregate can leave apps muted, which is why `CrashGuard`/`OrphanedTapCleanup` exist.
- `kAudioAggregateDeviceTapAutoStartKey = true`: `AudioDeviceStart` waits for the first audio from the tapped process [H, V `:404`].
- Tapped process list is `app.processObjectIDs` (parent app plus its helper processes, merged by responsible-PID, `AudioProcessMonitor.swift:~205-240`). A helper that appears later is picked up on the next refresh and needs a tap rebuild [I].

### 1.3 How output reaches the device [V]

The aggregate has the hardware sub-device(s) as outputs and the tap as an **input** stream. The IOProc receives the tap in `inInputData` and writes into `outOutputData`, which the HAL routes to the sub-devices. `processMappedBuffers` (`:1318-1472`) maps output buffer *i* to input buffer `inputCount - outputCount + i` (i.e. the *trailing* input buffers, because hardware input streams come first). There is a regression test for the USB silence bug this fixed (`ProcessingPipelineTests`: "maps from END of input list").

Channel handling (`:1379-1448`): equal channels = copy; stereo into more channels = place on the device's *preferred stereo pair* (`kAudioDevicePropertyPreferredChannelsForStereo`, `Extensions/AudioDeviceID+Streams.swift:91-106`), other channels zeroed; mono into stereo = duplicate on preferred pair; anything else = copy min(channels). EQ, AutoEQ, loudness only run when input and output are both exactly 2-channel interleaved (`eqCanProcessStereoInterleaved`, `:1377`), otherwise they are silently bypassed (logged once, `:519-526`).

The IOProc assumes Float32 non-planar throughout (`assumingMemoryBound(to: Float.self)`, `:1358`). The tap format is only read for a log line [V].

### 1.4 Sample rate and format [V]

- FineTune never sets a device rate or format. The aggregate's `kAudioDevicePropertyNominalSampleRate` is read once at activation (`:630`) and used to size ramp coefficients, EQ coefficients, the 40 ms gate ramp and 200 ms silence hold. Any SRC between tap, clock device and non-clock sub-devices is done by the HAL (drift compensation) [I].
- Clock device = first sub-device in the list (`kAudioAggregateDeviceMainSubDeviceKey` and `...ClockDeviceKey` both set to `plan.clockDeviceUID`, `:398-399`).
- Rate changes are only observed on **Bluetooth** outputs (`Monitors/AudioDeviceMonitor.swift:283-360`); a change triggers a destructive aggregate rebuild "because in-place nominal-rate or buffer-size writes silence a running aggregate's IOProc" (`ProcessTapController.swift:421-433`) [V, and a useful HAL fact]. Wired/USB rate changes are not handled: open bug #463 (FiiO KA11 stutters at ~200 ms intervals after a rate change in Audio MIDI Setup) [R], with an open fix PR #396 [R]. **For the UMC202HD this matters if AmpliTube/a DAW changes the interface rate while it is in one of our aggregates.**
- Sub-tap drift compensation is turned **off** for Bluetooth or virtual sources and **on** for wired/USB (`:387-393`). The comment documents a ~50 ppm BT clock offset that otherwise causes a sample insert/delete every ~0.7 s, heard as rhythmic crackle (this was the cause of #315, fixed in `638175d`) [V, R].

### 1.5 Buffer size and added latency

- FineTune sets no buffer size (grep for `BufferFrameSize` = zero hits) [V]. The aggregate uses HAL defaults; the maintainer quotes 512 frames [R].
- Estimated added latency (one aggregate IO cycle, per the maintainer's description; real range is 1 to 2 cycles) [R + I]:

| Buffer | 44.1 kHz | 48 kHz |
|---|---|---|
| 128 | 2.9 ms | 2.7 ms |
| 256 | 5.8 ms | 5.3 ms |
| **512 (default per maintainer)** | **11.6 ms** | **10.7 ms** |
| 1024 | 23.2 ms | 21.3 ms |

  A measurement from a user on an M4 Air (browser tap test, noisy) claimed ~100 ms extra [R] (#98); the maintainer disputed the method. No clean loopback measurement exists in the repo or issues. **Measure with a loopback (e.g. play a click, record the output) before the spec states a number.**
- Latency-adding or jitter-adding items on top of the tap hop [V unless marked]:
  - IOProc dispatched via a queue (finding 6) [H, I]
  - Output gate: first non-silent buffer is output as **0** (`:1286-1292`), then a 40 ms half-cosine fade-in; re-arms after 200 ms of input silence (`:1301-1311`). This is amplitude, not delay, but it eats guitar attacks and short UI sounds (PR #388 "short sounds cut off", `915da54` introduced it).
  - Multi-device: the HAL aligns sub-devices to the slowest one [I], so the *whole* group takes the largest device latency.
  - Device switch crossfade: 50 ms warm-up (300 ms for Bluetooth), 50 ms equal-power fade, up to +100/+400 ms timeout (`:920-935`, `Engine/CrossfadeOrchestrator.swift:32-45`); destructive fallback: 100 ms drain + 150 ms settle + 10 x 20 ms volume ramp (`:1138-1170`). Two taps + two aggregates run concurrently during the crossfade.
- Bluetooth: reports of ~0.5 s extra delay that disappears when FineTune quits [R] (#81, #95, #379, #424). Unexplained; #424 notes the BT device ran at 44.1 kHz while others ran 48 kHz. Hypotheses (aggregate adopting the BT device's large IO buffer, or clock mismatch with the tap) are unconfirmed [I].

### 1.6 "Ignored" apps [V]

`ignoreApp` (`AudioEngine.swift:467-478`) persists the persistence identifier (bundle ID, else `name:<name>`) in `ignoredApps` (`Settings/SettingsManager.swift:109`) and invalidates the tap. `applyPersistedSettings` skips ignored identifiers (`:~1103`), and `displayableApps` hides them (`:413-416`). With no tap there is no muting, so the app talks straight to the device. Consequences: no volume, mute, EQ, boost or multi-output for that app (#421: "I cannot set the volume anymore or use multi-output"). Nothing is ignored by default; there is no DAW allow-list and no automatic bypass for apps with live input I/O (PR #413 proposes exactly that via `kAudioProcessPropertyIsRunningInput`, still open [R]).

---

## 2. Multi-device output

### 2.1 Construction [V]

`buildAggregateDescription` (`ProcessTapController.swift:357-413`) builds one dictionary:

| Key | Value |
|---|---|
| name | `FineTune-<pid>` (secondary during crossfade: `FineTune-<pid>-secondary`) |
| private | true |
| stacked | `plan.isStacked` (true for any multi-device selection) |
| main sub-device and clock device | the first UID in the sorted list |
| sub-device list | each `{uid, drift = (index > 0)}` |
| tap list | `[{uid: tapUUID, drift: tapDriftCompensation}]` |
| tap auto start | true |

- **Clock master = lexicographically first UID** (`AudioEngine.swift:1025: getSelectedDeviceUIDs(for:).sorted()`), not user choice, and it can change when a device disconnects (#439) [V, R]. Discussion #469 reports built-in speakers + Bluetooth crackling that disappears when the built-in device is the clock and Bluetooth the drift-compensated follower [R]. This is directly relevant to speakers + jack: **the spec must let the user (or logic) pick the clock device**, preferably the built-in.
- **Drift compensation**: all non-clock sub-devices have it on; quality key not set (HAL default) [V]. Header offers `kAudioSubDeviceDriftCompensationQualityKey` and `kAudioAggregateDriftCompensation{Min..Max}Quality` (0..0x7F) [H].
- **Stacked** means every sub-device gets the same stereo mix (Apple's "Multi-Output Device" behaviour). `planAggregate` (`:322-353`) documents three HAL constraints it works around (`AggregatePlanTests`):
  1. aggregates cannot be nested (wrapping one yields 0 output channels), so a user aggregate (e.g. the AMS stack) is **flattened** to its hardware sub-devices via `kAudioAggregateDevicePropertyFullSubDeviceList` (`Extensions/AudioDeviceID+Classification.swift:32-53`). The AMS aggregate's own clock choice, per-device drift and latency settings are discarded and replaced by FineTune's (first-listed device = clock);
  2. stacking collapses a multichannel device to a stereo pair, so a single flattened one-stream aggregate stays non-stacked to keep channel placement (PR #327);
  3. mirroring multi-stream devices must stay stacked.
- **One tap, one buffer, one DSP chain, then HAL fan-out.** Therefore AutoEQ is resolved only for `deviceUIDs[0]` (`AudioEngine.swift:826-832`) and applied before fan-out; correction for other devices is a silent no-op (#439, open). Software device volume is applied only for single-device routes: `effectiveVolume` explicitly drops per-device software gain "because per-device software gain has no unambiguous meaning across fan-out" (`AudioEngine.swift:677-691`). Loudness compensation uses only the primary device's volume (`:693-695`, `:697-710`).
- Device list changes: `updateDevices` crossfades to a freshly built aggregate (`:715-768`); on disconnect the dead device is dropped from the set and the aggregate rebuilt without crossfade (`AudioEngine.swift:1337-1440`). Multi-device selection is persisted per app and **not** restored after Bluetooth reconnect (#127 open) [R].

### 2.2 Keeping devices in sync [V + I]

FineTune does nothing beyond the HAL. The sync mechanisms are exactly: shared clock device, drift compensation on followers, and whatever latency compensation the aggregate applies automatically from each sub-device's reported latency/safety offset [I, standard HAL behaviour, not visible in this repo]. Reported failures: AirPlay + Bluetooth out of sync, request for a per-device delay (#137, open, 3 comments, no maintainer reply), built-in + BT crackle (#469), "multi-output Studio Display + headphones gives no sound" (#284, open), AMS aggregates producing no sound (#186, fixed by #327).

### 2.3 Per-device latency/delay handling

None [V]. Grep for `kAudioSubDeviceExtraOutputLatencyKey`, `kAudioSubDevicePropertyExtraLatency`, `kAudioDevicePropertyLatency`, `kAudioDevicePropertySafetyOffset`, `kAudioStreamPropertyLatency` returns nothing. The only latency-related code is the crossfade warm-up constants.

### 2.4 Why there is no global/system-wide multi-output [V + I]

- No code path exists (`stereoGlobalTapButExcludeProcesses` unused). The app model is a list of apps with per-app sliders; "system" only appears as "follow system default" for routing [V].
- Design reasons visible in code: per-app volume/EQ/mute need per-app taps; each app is mapped to a device set; and FineTune explicitly excludes system daemons from tapping (`AudioProcessMonitor.swift:19-60`) after Siri/dictation/FaceTime problems (PR #153 merged, #157 closed, #413 open).
- The maintainer has not commented on a global mode. Searches for "global", "system-wide", "all apps" only find EQ requests (#138 solved, #232, #272) [R]. Users work around it with an AMS Multi-Output Device selected as default (#284, #186). This is a real feature gap, not an intentional refusal [I].
- The nearest thing to a master control is closed PR #497 (optional master volume for FineTune-managed audio), still per-tap internally.

### 2.5 SDK levers the new app can use [H]

- `CATapDescription.initStereoGlobalTapButExcludeProcesses([AudioObjectID])` (and mono variant, and `initExcludingProcesses:andDeviceUID:withStream:`). New processes are included automatically; `bundleIDs` and `processRestoreEnabled` are available from macOS 26 (we are on 27.2.1).
- `kAudioSubDeviceExtraOutputLatencyKey` ("latency-out", in **frames**) at creation, and `kAudioSubDevicePropertyExtraLatency` (Float64 frames, "add to or subtract from the latency compensation") at runtime; the same pair exists for sub-taps (`kAudioSubTapExtraOutputLatencyKey`, `kAudioSubTapPropertyExtraLatency`). Resolution is one frame (~21 us at 48 kHz) [H]. Whether a runtime change is click-free, and whether it is clamped, is unknown [I]; test it.
- If the runtime property proves unreliable, the alternative is a per-device delay line in our own IOProc (own SRC/drift per device, or one aggregate per device). Costs more CPU and code, but is fully controllable. Decide after a prototype.

---

## 3. DSP chain

### 3.1 Order (per tap, per render callback) [V]

`processMappedBuffers`, `ProcessTapController.swift:1336-1471`:

1. **Gain stage** (`:1381-1448`): `gain = rampedVolume x crossfadeMultiplier x outputGateMultiplier`, per sample.
2. 10-band EQ (per-app) (`:1450`)
3. AutoEQ (per-device profile; preamp then up to 10 biquads) (`:1455`)
4. Loudness *equalization* (leveler) (`:1460`)
5. Loudness *compensation* (ISO 226 4-section fit) (`:1465`)
6. `SoftLimiter.processBuffer` (`:1470`)

Note the order: loudness compensation boosts bass *after* AutoEQ's negative preamp. There is no preamp for loudness compensation (open PR #303/#423, "clipping/low-frequency distortion" per PR #423 text) [R].

### 3.2 Volume, boost, curve, ramp [V]

- Target gain = `appVolume x boost x (device software gain if single-device software tier)` (`AudioEngine.swift:677-691`). The slider-to-gain curve for **per-app** sliders is `gain = slider^2` (`Models/VolumeMapping.swift`), explicitly *not* used for hardware/DDC sliders (already audio-tapered). Boost is a discrete `x1,x2,x3,x4` multiplier (`Models/BoostLevel.swift`), so max linear gain 4.0 (+12 dB).
- Ramp: per-sample one-pole `cur += (target - cur) * k` with `k = 1 - exp(-1/(sr * 0.030))`, i.e. time constant 30 ms (`:637-638, :1382`). Initial value is seeded to the target before `AudioDeviceStart` (`:683`).
- **Mute is not ramped**: the muted path `memset`s the whole output (`:1575-1580`); a click is likely [I]. Unmute re-arms the gate after 200 ms of (synthetic) silence, so unmute fades in over 40 ms.
- Device-level volume: three tiers (`Monitors/DeviceVolumeProviding.swift:3-7`): `hardware` (HAL `VolumeScalar`/`VirtualMainVolume`), `ddc` (monitor VCP 0x62 over I2C), `software` (stored gain applied in the tap multiplier, `DeviceVolumeMonitor.swift:189-193`, mute -> 0). Auto-detection prefers hardware, then DDC, then software, with a per-device override (`:157-186`). Software tier exists for devices whose hardware slider does nothing (USB DACs, HDMI), and note a Scarlett 2i2 is detected as software tier (#346, open: volume jumps, ~6.25% steps).
- **DDC**: dynamically loads private IOAVService symbols from IOMobileFramebuffer, speaks DDC/CI over I2C, matches EDID to CoreAudio devices; compiled out in `APP_STORE` builds (`DDC/DDCService.swift:10-70`, `DDC/DDCController.swift`). Irrelevant to this Mac's speakers; keep only if the spec wants monitor speakers.

### 3.3 Soft limiter [V]

`Engine/SoftLimiter.swift`: memoryless waveshaper, threshold 0.95, ceiling 1.0, `out = 0.95 + 0.05 * o/(o + 0.05)` where `o = |x| - 0.95`; fast path skips the whole buffer when `vDSP_maxmgv` <= 0.95. No look-ahead, no attack/release, no oversampling, per tap. Properties tested in `SoftLimiterAdversarialTests` (monotonic, odd-symmetric, C1 at the knee, NaN/Inf propagate to NaN rather than being fixed). Weakness: it is per tap, so the sum of several taps at the HAL mix is not limited; for a system-wide chain, one master limiter after the sum is needed [I].

### 3.4 10-band EQ [V]

- Centres 31.25, 62.5, 125, 250, 500, 1k, 2k, 4k, 8k, 16k Hz; all RBJ **peaking** filters, fixed **Q = 1.4**; gain clamped to +/-12 dB (`Models/EQSettings.swift`, `EQ/BiquadMath.swift:7,182-215`). Bands at or above Nyquist are bypassed with unity coefficients (omega > pi would give unstable poles); at 44.1/48 kHz all ten bands are below Nyquist, so the guard only matters at low rates.
- Implementation: `vDSP_biquad` cascade of 10 sections with Double coefficients and Float delay lines, one call per channel with stride 2 on interleaved data (`EQ/BiquadProcessor.swift:199-230`). Coefficient changes: new `vDSP_biquad_Setup` created on the main thread, pointer swapped, old setup destroyed after 500 ms; delay buffers are kept so changes are click-free. NaN guard checks only samples [0] and [1] of the buffer (`:225`); PR #408 (open) says mid-buffer NaN escapes [R].
- Presets (`Models/EQPreset.swift`), 20 total in 5 categories; arrays in band order above:
  - Utility: Flat, Bass Boost [6,6,5,-1,0,0,0,0,0,0], Bass Cut, Treble Boost
  - Speech: Vocal Clarity, Podcast, Spoken Word
  - Listening: Loudness [5,4,2,0,-2,-2,0,2,4,5], Late Night, Small Speakers [3,4,5,2,0,1,2,2,1,0]
  - Music: Rock, Pop, Electronic, Jazz, Classical, Hip-Hop, R&B, Deep, Acoustic
  - Media: Movie
  - plus user presets (`Models/UserEQPreset.swift`).
- Waste: a flat EQ with `isEnabled = true` still runs all 10 sections on every buffer (PR #409 adds an `isFlat` skip) [V + R].

### 3.5 AutoEQ [V]

- Profile: `preampDB` (clamped +/-30), up to **10** filters, types `peaking`, `lowShelf`, `highShelf` only (parser accepts `PK/PEQ`, `LS/LSC`, `HS/HSC`; skips disabled filters; rejects `|gain| > 30`, `Q <= 0`; `Audio/AutoEQ/AutoEQParser.swift`). No high-pass/low-pass/notch types, so EqualizerAPO profiles using other types lose filters silently.
- Frequencies are **pre-warped** from the profile's optimized rate (default 48000, `optimizedSampleRate`) to the device rate with `f' = (fs2/pi) * atan(pi * (fs1/pi) * tan(pi f/fs1) / fs2)` (`BiquadMath.swift:114-125,136-180`) [V]. Note this bilinear-warp correction is an approximation for filters designed with RBJ formulas [I].
- Applied *after* the per-app EQ, with the preamp as a `vDSP_vsmul` before the cascade (`AutoEQ/AutoEQProcessor.swift:110-114`). A "preamp bypassed" setting leaves peak control to the soft limiter.
- Per-device in settings (`AutoEQSelection`), but applied only for primary device in multi-device mode, and only for devices where `supportsAutoEQ` is true: not HDMI/DisplayPort/AirPlay/virtual, not named HomePod/Apple TV/displays, built-in only when the data source reads `'hdpn'` (`AudioDeviceID+Classification.swift:71-107`). Sources: bundled, imported ParametricEQ.txt, fetched from the AutoEQ GitHub index (`AutoEQFetcher.swift`, `AutoEQProfileManager.swift`).
- Bugs reported: preamp not applied during device-switch crossfade (loud burst; PR #409 open) [R].

### 3.6 Loudness compensation (ISO 226:2023) [V]

`Loudness/ISO226Contours.swift`, `Loudness/LoudnessCompensator.swift`:

- Contour: ISO 226:2023 Formula (1) over the 29 one-third-octave points 20 Hz..12.5 kHz with Table 1 constants (`alpha_f`, `L_U`, `T_f`), phon clamped to 20..90.
- **Tie to volume**: phon = `20 + 60 * sqrt(v)` with `v = deviceVolume x appSliderValue`, clamped [0,1]; 100% maps to the 80-phon reference (`ISO226Contours.swift` "estimatedPhon", `AudioEngine.swift:693-695`). Boost is intentionally excluded. For software-tier or multi-device the device volume is the primary device's value. The "volume -> phon" mapping is the app's own heuristic, not the standard [V, stated in code].
- Target curve = `(contour(phon) - contour(phon)@1kHz) - (contour(80) - contour(80)@1kHz)`, i.e. normalised at 1 kHz so only spectral balance is corrected, not overall level.
- Realisation: 4 biquads (low shelf 80 Hz Q 0.707, peak 180 Hz Q 0.7, peak 3.2 kHz Q 0.7, high shelf 10 kHz Q 0.85) with gains fitted by 3 Gauss-Newton iterations of a least-squares solve against a 96-point log grid (20 Hz..20 kHz) (`LoudnessCompensator.swift:105-129`). Coefficients are computed on the main thread (array allocation, Gaussian elimination), swapped atomically. Updates are skipped if phon moved < 1; the whole processor is bypassed if all four gains are < 0.1 dB.
- Known issues: no headroom cut (PR #303/#423: +8 dB at 40 Hz at 50% volume, relies on the memoryless limiter, which distorts bass); PR #410 claims the threshold term uses the 1 kHz exponent alpha_r where the standard uses alpha_f, giving up to ~1.4 dB error at the extremes. I have not checked #410 against the standard text; **verify before reusing `contourSPL`**.

### 3.7 Loudness equalization (what it actually is) [V]

`Loudness/LoudnessEqualizer.swift`, `GainComputer.swift`, `LoudnessDetector.swift`, `GainSmoother.swift`, `KWeightingFilter.swift`, `LoudnessEqualizerSettings.swift`. A slow, wideband **leveler / gentle compressor**, not an EQ:

1. Sidechain = mono mean of channels -> **K-weighting** (BS.1770 two biquads: high shelf +4 dB @ 1.5 kHz, high-pass 38 Hz).
2. Ring-buffer mean-square over a **400 ms** window, evaluated every **100 ms hop**; level in dB; asymmetric smoothing (detector attack 25 ms when rising, release 600 ms) applied per hop.
3. Gain computer: boost toward target **-12** (maximum +6 dB, but only +0.5 dB below -40 dB noise floor) plus a soft-knee downward compression above `target + 6 dB` (ratio 1.6, 8 dB knee, maximum cut -4 dB).
4. Gain smoother per hop: attack 250 ms (gain going down), release 3000 ms (gain going up). One shared linear gain for all channels, so L/R ratio is preserved.

There is no look-ahead and no peak limiting inside it. Effective response to a loud transient is hundreds of milliseconds, so it will pump on dynamic material (#253, #278 open; PR #304 merged to soften defaults) [R]. It is a global on/off (not per-device, #253 asks for per-lane). Settings are immutable per instance; a change builds a new instance and swaps the pointer, old one freed 500 ms later (`ProcessTapController.swift:270-289`). Reasonable for the spec's "loudness equalization must stay", but: guitar/AmpliTube bypass it; and one global state would need one instance per master bus.

### 3.8 Real-time safety review

Good practice [V]:
- Callback is marked `nonisolated`, no logging/locking/ObjC in it (`:1474-1641`); state crosses via `nonisolated(unsafe)` aligned scalars; pointer swaps with `OSMemoryBarrier()` and 500 ms deferred destruction (`BiquadProcessor.swift:94-103`, `promoteSecondaryToPrimary:1082-1135`); per-tap independent filter state (no sharing between primary and crossfade secondary); pre-allocated delay buffers; the gate does one `cos` per buffer; vDSP used for biquads, limiter peak scan and AutoEQ preamp.
- Tests pin the pipeline behaviour (`ProcessingPipelineTests`, `OutputGateTests`, `CrossfadeStateAdversarialTests`, `BiquadProcessorSignal*Tests`).

Issues / waste [V unless marked]:
- **No atomics, only plain loads/stores** on `nonisolated(unsafe)` Swift vars. Works in practice on arm64 for aligned scalars but is formally a data race under Swift 6 and carries no ordering guarantee except where `OSMemoryBarrier()` is placed [I]. The new app should use `ManagedAtomic`/`Atomic` or `os_unfair_lock`-free triple buffers for parameter snapshots.
- Dispatch queue in IOProc creation (finding 6).
- No denormal handling (`FTZ`) anywhere (grep); four cascaded recursive filters on decaying tails can hit subnormals on very quiet input. On Apple silicon the penalty is small [I].
- `EQProcessor` sets `isEnabled=false` temporarily during `updateSampleRate`, i.e. a window where the RT thread bypasses the filter (`BiquadProcessor.swift:150-159`). Short but audible as a level step if it lands mid-signal.
- Gain stage is a **scalar per-sample loop** even when the ramp has converged (`:1381-1388`) instead of one `vDSP_vsmul` when `|target-current| < eps`. Peak metering also scans every buffer in scalar code, and only channel 0 of each buffer (`:1538-1541`), even when the UI is closed.
- `LoudnessDetector` uses a Swift `[Float]` ring with class-field access in the per-sample loop; the K-filter and detector run per sample (about 20 flops/frame per tap). Cheap on an M2, and the leveler is skipped entirely when disabled (`LoudnessEqualizer.swift:63-69`) [V].
- One full DSP chain **per app** (EQ + AutoEQ + loudness + leveler instances for every tapped app, and a second set during every crossfade). Issue history on CPU: #176 (25% CPU in 1.4.0, fixed 1.4.1), #245 (20% until the popup opens), #465 (idle power assertion keeps the Mac awake) [R]. For a system-wide design, one chain on the master bus removes this.
- Silent taps stay alive: "always-on" aggregates for every app that has an audio process object (`AudioEngine.swift:1192`), cleaned up 30 s after the app disappears (`:1815-1830`), health-checked every 2 s (`:1883-1935`). PR #409 reduces this [R].
- Main-thread allocations are fine, but the 500 ms `DispatchQueue.global().asyncAfter` pattern for freeing is an ad hoc epoch scheme; a proper RCU/epoch handle would be safer [I].

---

## 4. Device handling

[V] unless stated.

- **Default-device following**: apps default to "follow system default". `DeviceVolumeMonitor` listens to default output/input/system output (`kAudioHardwarePropertyDefault*`). `handleDefaultDeviceChanged` (`AudioEngine.swift:1679-1773`) re-routes follow-default taps with crossfade (`routeFollowsDefaultApps`, `:1308`). An `EchoTracker` (`Engine/EchoTracker.swift`) suppresses callbacks caused by FineTune's own `setDefaultDevice`, reference-counted with a 2 s timeout.
- **Priority auto-switch**: user-ordered `devicePriorityOrder`; `resolveHighestPriority` picks the best alive device (`:150`). When a new device appears, a `PriorityState.pendingAutoSwitch` window (2 s wired, 5 s Bluetooth, `:62-69`) waits for macOS to auto-switch the default, then restores the previously confirmed default (`restoreConfirmedDefault`, `:1245`). After the window FineTune accepts changes as user intent, heuristically (>1 s since last override). This can fight a freshly plugged-in interface [I]; related closed reports: #130 (priority not working), #107 (switching back after KVM reconnect, Scarlett 2i2 4th Gen).
- **Reconnect restore**: `handleDeviceConnected` (`:1444-1575`) moves pinned/saved apps back to their preferred device; "alive watchers" wait up to a timeout for devices that exist but are not yet alive (`:1577-1640`). Multi-device sets are not restored (#127).
- **Sample-rate changes**: only for BT (section 1.4). BT A2DP <-> SCO/HFP switches rebuild the aggregate (`:1986-1998`); bug history #315, #324/#638175d.
- **Hog mode**: read-only. `readHogModeOwner` + listener shows a banner in the device inspector (`Extensions/AudioDeviceID+Inspector.swift:105-125`); FineTune never takes or releases hog mode. If another app hogs a device, aggregate creation involving it will fail or go silent [I].
- **Bluetooth**: `Monitors/BluetoothDeviceMonitor.swift` uses IOBluetooth only for pairing/connect UI (paired A2DP/HFP devices); audio path is identical to other devices. Special handling: no sub-tap drift compensation, 300 ms crossfade warm-up, longer auto-switch grace, per-device NominalSampleRate listener. Entitlements include audio-input and bluetooth (`FineTune.entitlements`); Info.plist has `NSAudioCaptureUsageDescription` and `NSMicrophoneUsageDescription`; a TCC SPI (`kTCCServiceAudioCapture`) is used behind `ENABLE_TCC_SPI` (`Permission/AudioRecordingPermission.swift`).
- **User-created aggregates** (AMS Multi-Output/aggregate): shown in the picker (only `FineTune-*` names and `kAudioDevicePropertyIsHidden` devices are filtered, `AudioDeviceMonitor.swift:156-166`); flattened into FineTune's own aggregate when routed to (section 2.1). The AMS device's own drift/clock/latency settings are not honoured.
- **Avoiding devices it does not route**: FineTune only references devices in a tap's `targetDeviceUIDs`. It creates no aggregate for apps that are ignored and no aggregate that includes a device nobody routed to. It reads (does not write) properties on every output/input device it lists: volume, mute, data source, sample rate listeners (BT only), stream formats, hog mode (inspector only). Input handling is separate:
  - Hardware input streams of a duplex sub-device (like a USB interface) are marked unused for FineTune's IOProc so macOS does not treat it as mic use or prompt (`disableHardwareInputStreams`, `:442-496`; tests in `AggregatePlanTests`).
  - **Writes to system defaults**: FineTune sets the default **output** during priority restore and the default **input** when `lockInputDevice` is on (**default true**). It stores the "locked" input, restoring it after any change (`AudioEngine.swift:2004-2127`). With a Behringer UMC202HD this means selecting it in System Settings can be silently reverted (#442, #459 report exactly this with a Scarlett 8i6 and others) [R].
  - Process-level: if AmpliTube standalone/DAW is tapped (not ignored) and routed to the UMC, the aggregate contains the UMC as a sub-device and takes over that app's output path. If the app changes the UMC's rate or buffer, FineTune's aggregate is not rebuilt (see #463).
  - Reported audio-interface problems [R]: #306 (very quiet output until FineTune restarts), #346 (volume capped at 6.25% steps), #380 (Ableton routed to outputs 15/16 gets no sound; FineTune maps stereo only onto the device's preferred stereo pair, `Extensions/AudioDeviceID+Streams.swift:91-106`, so output 15/16 is probably not reachable [I]), #368 (crackling in Ableton, gone after quitting), #216 (GoXLR), #105/#62 (closed distortion reports).

---

## 5. Known problems (GitHub, ronitsingh10/FineTune)

Project state: maintainer is a single person; discussion #496 (2026-11-15): "I've been busy, and a lot of that time has gone into a big FineTune update. I'm hoping to ship it before the end of the year." #415: "I read everything, but ... I usually only have time to respond when absolutely necessary." Many PRs are open without review. A fork is advertised in #439/#491/#465 comments (author MinecraftNerrd1337, not reviewed here).

### 5.1 Global/system-wide and multi-output
- No issue asks for a global *multi-output*; "system-wide" only appears for EQ (#138, #232, #272). Closest: discussion #419 (2026-08-20) asks for a simple tick-box multi-output plus "synchronisation between output sources (latencies), a tool to adjust or set the latency for each peripheral". No reply.
- #137 (open): AirPlay + Bluetooth out of sync, asks for "a delay setting per device". No maintainer reply; two +1s ("it became a deal breaker").
- #257 (open): media keys only change the default device's volume in multi mode; wants synchronised volume.
- #439 (open, detailed code analysis): "A single AutoEQ profile ... is applied to the shared buffer before the stacked aggregate fans it out"; clock/winner device chosen by sorted UID.
- #284 (open): Multi-Output Device from AMS combining Studio Display XDR + headphones yields no audio.
- #186 (closed) and #327 (merged): AMS aggregate/multi-output gave no audio, fixed by flattening.
- #127 (open): multi-output config reverts to single after Bluetooth reconnect.
- Discussion #469: built-in speakers + Bluetooth speaker crackle; fixed by making the built-in device the clock master and BT drift-compensated.

### 5.2 Latency and sync
- #98 (closed, maintainer): "FineTune adds roughly **10-13ms** of latency ... one I/O buffer hop (~10-11ms at 48kHz/512 samples) ... FineTune's own processing ... adds **zero** additional latency ... The current workaround is to quit FineTune during recording sessions." Later: "FineTune v1.4.0 now has app exclusion/ignore option in the edit mode."
- #359 (open, 2026-06-27): Scarlett 2i2 + GarageBand guitar monitoring: "noticeable latency ... If I bypass the mixer app ... the latency is significantly lower." No maintainer reply (note: reporter had not necessarily ignored GarageBand).
- #204 (open): input monitoring request; comment: "I can now feel the added latency when playing through my Focusrite Clarett Audio Interface."
- #81, #95, #379, #424 (open): Bluetooth A/V desync ~0.5 s, "quit FineTune and it's gone". #424 contrasts it with the documented 10-13 ms; no maintainer diagnosis.
- #170 (open): first ~200-500 ms of playback unprocessed ("tap initialization delay"); PR #409 (prewarm taps) open.

### 5.3 Crackling, glitches, CPU, sample rate
- #363 (open): crackling in Safari/Qobuz/Bluetooth; one reporter says it appears after ~8 h uptime and restarting fixes it. No reply.
- #315: notification rasp; maintainer: "drift correction starts inserting/deleting samples" on BT sample-rate renegotiation, fixed in `638175d`; "plus drift correction is off for Bluetooth outputs entirely".
- #368 (open): crackles with Ableton. #253 (open): loudness equalization glitches (PR #304 merged, #303 open). #187/#118/#239: recording apps (OBS, CleanShot, replayd) get stuttery/doubled audio because they capture system audio while FineTune re-renders; maintainer points to troubleshooting guide "App causing audio issues" (ignore the app).
- #463 (open): changing a USB DAC's rate while playing causes stutter until FineTune restarts; PR #396 open.
- CPU: #176 (fixed), #245 (open, PR #409), #201 (open): kode54 measures `vDSP_biquadm` several times faster than per-channel `vDSP_biquad` and warns that `SetTargetsDouble` pops on sudden changes. #465 (open): constant PreventUserIdleSystemSleep assertion from `coreaudiod` on behalf of FineTune when taps exist.
- #442/#459 (open): input device switches back / Lock Input Device misbehaves with multiple interfaces.

### 5.4 Open PRs and branches touching global routing or delay
- No PR or branch implements global routing or per-device delay. Searched PR titles for global/delay/latency/sync/aggregate/drift: none. Only `origin/main` exists in the clone.
- Related and open: #413 (skip tapping apps while they capture input), #396 (output-format-change handling for all devices), #409 (prewarm taps, apply AutoEQ in crossfade), #310 (virtual loopback driver, not a delay feature), #305/#431 (Audio Unit effects hosting), #385 (input AU chain through a virtual mic), #397 (per-output L/R balance), #401 (app groups), #470 (per-app pan), #388 (short-sound gate fix), #500 (follow macOS output by default, device priority optional), #473 (BT input guard).
- Closed experiments: #497 (master volume), #365/#366/#350 (exciter, smart volume, AGC).

---

## 6. What to reuse, change, drop

### Keep (copy or port with light changes)
- **`Extensions/*` Core Audio helpers** (typed property read/write, stream and device queries, `preferredStereoChannelIndices`, `firstOutputStreamIndex`, aggregate flattening, readiness wait, transport type). Plain, tested, boring.
- **`TapResources` teardown order, `CrashGuard`, `OrphanedTapCleanup`**: these encode real HAL failure modes (tap left muting apps after a crash). Directly relevant because `mutedWhenTapped` can silence the whole system if we crash.
- **`BiquadMath`** (RBJ peaking/shelf/HP, Nyquist guards, `preWarpFrequency`) and **`BiquadProcessor` atomic-swap pattern** (replace with a safer epoch scheme).
- **10-band EQ definition and 20 presets, AutoEQ parser/profile model/fetcher** (`AutoEQ/*`).
- **Loudness compensation fit** (`LoudnessCompensator`, `ISO226Contours`) after verifying the PR #410 claim, adding headroom (PR #423 idea) and re-deriving the volume -> phon mapping for a master bus.
- **Loudness equalizer** (`Loudness/*`) as an optional stage; add a bypass for the guitar path.
- **`SoftLimiter`** as a starting point, but promote it to a master-bus limiter with a defined attack/release or look-ahead; document that it is memoryless.
- **Crossfade state machine** (`CrossfadeState`) if device switching needs to be click-free.
- **Device monitors** (`AudioDeviceMonitor`, `DeviceVolumeMonitor` incl. hardware/DDC/software tier logic, `EchoTracker`), BT sample-rate handling (extend to all devices as PR #396 does).
- **Output gate**: keep only the *idea* of soft-start after device (re)start, not the "re-arm on silence" behaviour (PR #388).
- **Tests**: `ProcessingPipelineTests`, `AggregatePlanTests`, `BiquadMath*Tests`, `ISO226ContoursTests`, `SoftLimiterAdversarialTests`, `CrossfadeStateAdversarialTests`, `OutputGateTests`.

### Change
- Replace "one aggregate + tap + IOProc per app" with **one global tap + one aggregate + one IOProc + one master DSP chain** (`stereoGlobalTapButExcludeProcesses`), excluding the DAW/AmpliTube and our own process. Optionally keep per-app taps for apps with custom settings; confirm that a process can be excluded from the global tap while tapped separately [I, test].
- IOProc: **NULL dispatch queue**, no allocations, atomics for parameters, `kAudioDevicePropertyIOThreadOSWorkgroup` joined if we spawn helper threads [H].
- **Explicit clock device selection** and drift-compensation quality per sub-device. Default the built-in device as clock (#469).
- **Per-device delay** via `kAudioSubDeviceExtraOutputLatencyKey`/`kAudioSubDevicePropertyExtraLatency` (frames), with a UI in ms; fall back to an own delay line if the HAL property is not click-free [H + I].
- Per-device gain/trim and per-device AutoEQ (needs per-device post-processing, therefore either one aggregate per device fed from a shared ring, or a stacked aggregate with a stereo-per-device channel layout instead of mirrored stereo) [I].
- Set a **target buffer size** and surface it; read `kAudioDevicePropertyLatency`, safety offset and stream latency to show an actual measured per-device latency [I].
- Guitar safeguards: default **auto-bypass** for apps with live input I/O or those routed to a selected "monitoring" interface (PR #413 idea); never write the default input; no priority-based default-output restoration unless asked; do not touch a device that is not in the output set; never include the UMC202HD in a global group unless the user adds it.
- Rate/format change handling for all devices, not only Bluetooth.
- Ramped mute, vDSP gain stage, skip flat EQ, channel-aware metering and metering only when the UI is visible.

### Drop or defer
- Per-app boost beyond what the spec needs, DDC (private API, not App Store compatible), BT pairing UI, URL schemes, HUD/media keys unless wanted, per-app crossfade device switching (replace with simpler rebuild on a stable global device set).

### GPL-3.0 consequence
FineTune is GPL-3.0 (`LICENSE`, "Copyright (C) 2026 Ronit Singh"). Any code copied or closely derived from it (including re-typed ports of the BiquadMath, loudness fit, AutoEQ parser, device monitors) makes the new app a derivative work: the **whole app must be offered under GPL-3.0 with complete corresponding source**, with copyright notices and licence text kept, and changes marked. That excludes closed-source or App Store (FSF/Apple terms conflict) distribution of those parts. Options: (a) accept GPL-3.0 for the new app; (b) clean-room the engine, implementing from the specs (RBJ cookbook, ISO 226, BS.1770, Apple docs) without copying code, and reuse only ideas and facts, which are not copyrightable; (c) ask the author for a different licence. Any contributor code in the repo (many merged PRs) would also need their consent for (c). Not legal advice.

---

## Appendix A: experiments needed before locking the spec

1. Loopback latency: baseline vs one FineTune-style tap, at 44.1/48 kHz and buffer 128/256/512, using the UMC202HD output looped back to its input, and the built-in output.
2. With the jack plugged in, check `system_profiler SPAudioDataType` for two output devices, then test the existing AMS stack `~:AMS2_StackedOutput:0` (does it sound on speakers and jack at once?). Record device UIDs, rates, buffer sizes.
3. Prototype global tap + one aggregate (speakers + jack) with `kAudioSubDevicePropertyExtraLatency` sweeps; check click-free updates, range, and resolution.
4. Verify IOProc invocation thread with NULL vs non-NULL queue (`pthread_self`, `mach_thread_self` thread policy dump from inside the callback).
5. Verify excluded-process behaviour: DAW/AmpliTube excluded from the global tap goes straight to the UMC with no added latency, including its helper processes and new launches.
6. Verify whether a process can be in the global tap's exclusion list and also in its own per-app tap.
7. Check what happens to the aggregate when AmpliTube changes the UMC202HD sample rate/buffer while the UMC is not in the aggregate (should be unaffected) and when it is (expected failure per #463).

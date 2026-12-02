# Multi-output macOS audio app: prior art, architecture, feasibility

Target: M2 MacBook Air, macOS 27.2.1 (26B131), Xcode 27.2. Research date 2026-11-30.
Conventions: **[V-hdr]** read in the local SDK headers, **[V-local]** measured on this Mac, **[V-src]** from a cited source, **[UNVERIFIED]** inference or needs a test on the real hardware (jack plugged in, UMC202HD attached).
Local probes live in `scripts/probe/` (`probe.swift`, `bench.swift`). They only read device properties and run DSP on synthetic buffers. No tap was created, so no TCC prompt was triggered.

---

## 0. Summary

1. **Recommended architecture: option 2 (tap, own render, per-device output engines) with the tap scoped so it can never touch the guitar path.**
   - Use a private tap aggregate. Prefer a device-scoped tap on the built-in default output (`initExcludingProcesses:andDeviceUID:withStream:`), or a global tap that excludes AmpliTube, the DAW and our own process by bundle ID (the `bundleIDs` property is macOS 26+).
   - Use `mutedWhenTapped`. If our app stops reading the tap, audio automatically returns to the hardware, so there is no silent-failure mode like a broken virtual default device [V-hdr].
   - Feed N output engines. Each has its own fractional delay line, EQ and loudness stage, and an adaptive resampler only where clocks differ.
   - Do not create or use a virtual driver. Do not put the UMC202HD in any aggregate.
2. **The built-in speakers and the headphone jack are independent Core Audio devices on T2-and-later Macs** (Rogue Amoeba 2018, TidBITS 2018). This M2 Air's speaker device exposes only the `ispk` data source and no `hdpn`, which is consistent with that [V-local]. No source confirms that the M2 jack leaves the speakers audible while a plug is inserted. One Mac Studio thread says the Multi-Output Device ignored the headphone jack. **This is the single biggest feasibility risk. Plug a cable into the jack and run `probe`; it is a 2-minute test.**
3. **Per-device delay** is cheap and exact in our own render: 1 sample at 48 kHz is 20.8 µs. The practical limit is acoustic alignment, not DSP. The one mic-calibration implementation I found (AudioSync) reports real-Mac measurement spread of up to about 3.2 ms with occasional 10 ms outliers, so sub-ms alignment will be by ear or by a better measurement protocol.
4. **DSP cost is negligible.** Measured on this M2 Air: 10-band stereo biquad about 0.1-0.17% of one core, delay line about 0.04-0.06%, 64-tap sinc ASRC about 0.15-0.19% per stereo output. IOProc wake-ups, not arithmetic, are the cost to watch.
5. **Native primary (option 4) cannot align.** An unmuted tap copy is always at least one IO cycle later than the primary. It aligns only if the primary path is slower than the mirror path plus the tap latency. Built-in speakers are slow (about 23 ms reported) so it might work for speakers primary plus jack mirror. Treat it as a special case, not the base design.

---

## A. Open-source prior art

| Project | License | Last activity | Approach | Worth borrowing |
|---|---|---|---|---|
| [kyleneideck/BackgroundMusic](https://github.com/kyleneideck/BackgroundMusic) | GPL-2.0 per GitHub metadata (check whether "or later"; GPL-2.0-only cannot be combined into a GPL-3.0 app) | v0.5.0 2026-06-10, active | AudioServerPlugIn virtual device (BGMDriver) set as default output. The app plays it through to the real device with a CARingBuffer, copies the real device's IO buffer size onto the virtual one, and recomputes the read offset when input and output drift (no resampling). v0.5.0 stops processing when idle so the orange mic indicator goes away. | Ring-buffer playthrough structure. Per-app volume via driver. Evidence that a virtual driver still ships on macOS 26.5 toolchains. |
| [bitgapp/eqMac](https://github.com/bitgapp/eqMac) | Apache-2.0 (public repo is a v1.3.2 snapshot; newer releases are on a private fork) | v1.9.2 2026-09-19 | Own virtual driver (from Apple NullAudio sample) plus a helper. v1.9.1 "completely removed Helper which caused issues on macOS 27"; v1.9.2 lets the user choose the capture method per device (taps on 14.2+). Issue #1035: driver update failed on macOS 27.0 until 1.9.1. | Evidence that driver installs on macOS 27 are workable but fragile. Capture-method-per-device UX. Not code (stale). |
| [ExistentialAudio/BlackHole](https://github.com/ExistentialAudio/BlackHole) | GPL-3.0 plus commercial license for non-GPL use (GitHub reports NOASSERTION) | v0.7.1 2026-07-03, commits to 2026-11-07 | Loopback driver, "zero additional driver latency". Install is a pkg into `/Library/Audio/Plug-Ins/HAL`; the 0.6.1 installer forces a reboot "as recommended by Apple". Issue #904 (open): "Playback impossible on macOS 27" on a Multi-Output plus BlackHole setup; the maintainer could not reproduce on macOS 27. | Reference for driver packaging. Used by every "BlackHole plus helper" tool below. |
| [insidegui/AudioCap](https://github.com/insidegui/AudioCap) | BSD-2-Clause | 2025-08-07 | Reference tap sample: tap, private aggregate, IOProc. Uses private TCC SPI to preflight the permission (build flag disables it). | Safe to copy under BSD. Setup order and permission handling. |
| [q-p/SoundPusher](https://codeberg.org/q-p/SoundPusher) (GitHub mirror archived) | MIT per GitHub metadata before the move; the Codeberg page did not state it | last commit 2025-12-23 | Virtual 5.1 AudioServerPlugIn (NullAudio-based). Moved capture to Core Audio taps in April 2025. Schedules its encoder as late as possible using `IOCycleSafetyFactor`. | Tap capture feeding a different output device. Late-scheduling idea for IOProc work. |
| [makeusabrew/audiotee](https://github.com/makeusabrew/audiotee) | none declared (do not copy) | 2026-03-31 | CLI global tap to stdout, default output device only. | `AudioTapManager` is a readable example. |
| [yassersutojoyo/audiosync](https://github.com/yassersutojoyo/audiosync) | GPL-3.0-or-later | created 2026-10-16, pushed 2026-11-29 | Closest match to the requested design. macOS 15+, Apple silicon. Whole-system tap that mutes the tapped processes (so only AudioSync's synced copies are heard), read through a private aggregate that holds only the tap, and excludes its own process. Rust core: lock-free ring, per-output delay readers (-2 s to +20 s), Kaiser-windowed sinc ASRC (beta 9, 20 zero crossings), drift correction with a 50 ms dead band. Mic calibration: 0.75 s sweep 300-8000 Hz at -18 dBFS, FFT cross-correlation, 3 sweeps. Files: `core/src/calibrate.rs`, `delay_line.rs`, `resample.rs`, `Sources/AudioSync/ProcessTapCapture.swift`. | Most. GPL-3 compatible with FineTune. Its 50 ms dead band is too coarse for sub-ms alignment; we need continuous adaptive resampling. Its docs say the measured Mac spread was up to 3.2 ms and a stray run was about 10 ms off. |
| [leviholliday/sync-delay](https://github.com/leviholliday/sync-delay) | MIT | 2026-09-30, single Swift file | BlackHole 2ch as system output, AUHAL in/out, writes all channels of a user-made **non-stacked aggregate** (ch 0-1 MacBook speakers, ch 2-3 Bluetooth). Delayed channels read further back in an SPSC ring. 6-band EQ, "Auto EQ". Tells the user to set built-in as clock source and drift correction on the others. | Proves the "non-stacked aggregate plus own per-channel-pair delay" trick. MIT, tiny. |
| [EvanSzypulski/sub_delay](https://github.com/EvanSzypulski/sub_delay) | MIT | 2026-11-02, Python | BlackHole plus `sounddevice`; README example `--sub "External Headphones"`. Smoothed gap tolerance of 2 ms before a hard resync. | Shows the jack ("External Headphones") is a normal named output device. Weak drift handling. |
| [patiwwb/App-Audio-Controller](https://github.com/patiwwb/App-Audio-Controller) | none declared | 2026-07-23 | Per-app volume, 10-band EQ and routing on public process-tap APIs, no driver. | Feature reference only. |
| TuningMac (commercial, [page](https://tuningmac.com/multi-output-audio-mac)) | proprietary | n/a | Extra outputs, per-output delay 0-1000 ms in 5 ms steps, "no drivers", experimental chirp plus built-in mic auto-sync that skips headphones. macOS 14.2+. | UX reference. Its 5 ms step is what you want to beat. |
| Rogue Amoeba Airfoil / SoundSource / Loopback | proprietary | n/a | Airfoil delays all outputs to the slowest device and has an Advanced Speaker Options delay tweak that the company reportedly does not support ([Macworld](https://www.macworld.com/article/3038413/airfoil-5-review-audio-utility-pumps-up-the-volume-with-bluetooth-support-airfoil-satellite-and-mor.html)). | Behavioural reference ("delay to the slowest"). |
| FineTune | GPL-3.0 | 2026-07-09 | out of scope (another agent) | |

Not found: "MonoSplit" and "wait2050" returned no matches in web search or GitHub. If they are specific projects, I need a link. Searches for `AudioHardwareCreateProcessTap` and `CATapDescription` through GitHub repo search returned almost nothing, so the list above comes from topical searches and links in READMEs, and is not exhaustive.

Licence notes. FineTune is GPL-3.0, so MIT, BSD, Apache-2.0 and GPL-3.0-or-later code can be folded in. BackgroundMusic's GPL-2.0 needs a check for "or later". audiotee and App-Audio-Controller have no licence, so treat them as read-only.

---

## B. Architecture options (48 kHz)

Latencies below are engineering estimates unless marked. The built-in speaker numbers were measured here (section C).

### Header facts used throughout [V-hdr]
- `kAudioSubDeviceExtraOutputLatencyKey` ("latency-out") and `...ExtraInputLatencyKey`: "total number of frames of additional latency that will be added to the output side of the AudioSubDevice". The runtime property `kAudioSubDevicePropertyExtraLatency` ('xltc') is a Float64: "number of sample frames to add to or subtract from the latency compensation used for this AudioSubDevice". So it adjusts the aggregate's latency-compensation alignment, not an audible delay line. Float64 allows fractional frames, but whether the HAL honours fractions, which sign delays which device, and the maximum range are **[UNVERIFIED]** and need a test with a click track and a scope or mic. `kAudioSubTapExtraOutputLatencyKey` exists for taps too.
- Drift keys: `kAudioSubDeviceDriftCompensationKey` ("drift"), quality 0 to 0x7F (`kAudioAggregateDriftCompensation{Min,Low,Medium,High,Max}Quality` = 0, 0x20, 0x40, 0x60, 0x7F). The old `kAudioSubDeviceDriftCompensation*Quality` constants are marked API_TO_BE_DEPRECATED. There is also a per-tap drift key (`kAudioSubTapDriftCompensationKey`).
- Clock: `kAudioAggregateDeviceMainSubDeviceKey` ("master", the header calls it the main sub-device) and `kAudioAggregateDeviceClockDeviceKey` ("clock"). Setting `kAudioAggregateDevicePropertyClockDevice` enables drift correction on all sub-devices.
- `kAudioAggregateDeviceIsStackedKey`: the header text says a value of 0 means output streams are all fed the same data. That reads backwards against common usage, where stacked (value 1) is the Multi-Output Device. Check at runtime.
- `kAudioAggregateDeviceIsPrivateKey` makes the aggregate private to the creating process and non-persistent. `kAudioAggregateDeviceTapAutoStartKey` ("tapautostart", needs private) delays `AudioDeviceStart` until a tapped process produces audio.
- `kAudioDevicePropertyClockDomain`: devices with the same non-zero value "are able to be synchronized in hardware"; 0 means unspecified and separate.
- `kAudioDevicePropertyActualSampleRate`: the actual rate measured from timestamps, usable as a drift estimator input.
- `kAudioDevicePropertyIOThreadOSWorkgroup` exists, so our own audio threads can join the device's workgroup.
- `kAudioDevicePropertyProcessMute`: zeroes the current process's audio on a real device.
- `CATapDescription` (macOS 12+ header, tap API 14.2+; `bundleIDs` and `processRestoreEnabled` 26.0+): mute behaviours are `CATapUnmuted`, `CATapMuted`, `CATapMutedWhenTapped` ("sent to the audio hardware until the tap is read by another audio client; for the duration of the read activity no audio is sent"). Global stereo/mono taps exclude a process list. `initExcludingProcesses:andDeviceUID:withStream:` taps only audio destined for one device stream. A tap must sit in an aggregate device to be read.
- macOS 27 adds only `kAudioDevicePropertySuggestedReferenceDevice` in these headers (voice-processing echo reference). Neither the macOS 26 nor the macOS 27 release notes mention Core Audio, aggregate devices, taps or drivers.

### 1. Aggregate or Multi-Output (stacked) device
- **How it works.** Create (or let the user create) an aggregate with sub-devices speakers and jack, set drift compensation on the non-clock ones, make it the default output with `AudioObjectSetPropertyData(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultOutputDevice)`. Both public APIs exist, so programmatic default setting works.
- **Added latency.** No app in the path, so about one extra IO cycle for the aggregate. A JUCE forum report says aggregate buffering is "usually at least twice the buffer size" ([thread](https://forum.juce.com/t/macos-use-audiohardwarecreateaggregatedevice/42747)); this is not verified for stacked output.
- **Pros.** Nothing to crash, lowest CPU, HAL does drift correction.
- **Cons.**
  - **No EQ or loudness**, because no render code sits in the path.
  - Volume keys and the menu bar slider stop working with a Multi-Output Device; Apple Support Communities and guides say set each device's volume in Audio MIDI Setup ([guide](https://www.amionmute.com/blog/multiple-audio-outputs-mac.html)).
  - Delay only through `ExtraLatency`, with unknown semantics and resolution.
  - The aggregate is visible to every app and can change what AmpliTube and DAWs see in their device lists.
- **Variation (sync-delay's trick).** A non-stacked aggregate driven by one IOProc of ours, with channel pair 0-1 to speakers and 2-3 to jack. We apply delay, EQ and loudness per pair, and the HAL does drift correction. It is simpler than writing ASRC but keeps the aggregate's buffering and we cannot tune its drift quality beyond 0..0x7F.

### 2. Global or device-scoped process tap, own render to N devices
- **Capture.** `AudioHardwareCreateProcessTap` plus a private aggregate. AudioSync holds only the tap in the aggregate; a tap alone delivers no buffers. Aggregate hosted on the built-in output is the stable choice per [dev.to](https://dev.to/nickdelv/2000-buffers-of-nothing-3i8), because the default device changes when headphones connect or Bluetooth profiles switch.
- **Output.** One engine per output device (IOProc or AUHAL) reading a shared lock-free ring.
- **Drift between independent clocks.** Each output engine runs an adaptive resampler. A PI controller on ring fill level (or on `kAudioDevicePropertyActualSampleRate` ratios) trims the ratio by tens of ppm. Skip it for devices that share a clock domain with the capture clock. Continuous ASRC is required here: AudioSync's 50 ms dead band and sub_delay's 2 ms tolerance are far too loose for sub-ms alignment.
- **Delay lines.** A ring of 100-200 ms per output, with a fractional read pointer (linear, Lagrange or windowed-sinc interpolation) and per-output smoothing when the delay changes, so a slider drag does not click.
- **Added latency.** One tap IO cycle plus a safety margin for the ring plus the target device's own latency, so about 2 buffers, roughly 10-25 ms at 256-512 frames, and larger with Bluetooth. **[UNVERIFIED]** No published measurement exists. Measure it with a loopback click. The relevant knob is the aggregate buffer size, which the HAL sets to the smallest request among clients.
- **Failure mode is safe.** With `mutedWhenTapped`, if our process stops reading, audio goes back to the hardware [V-hdr]. There is a known silent-stall problem: a macOS 26.5 beta report on an M2 MacBook Air ([forum 825780](https://developer.apple.com/forums/thread/825780)) saw the IOProc keep firing with all-zero buffers for up to 16 minutes while system audio was audible, fixed only by destroying and rebuilding both the tap and aggregate. No Apple reply. Build a watchdog.
- **Open items.**
  - A forum report ([806799](https://developer.apple.com/forums/thread/806799)) measures tap level dropping about -12 dB on a 4-stereo-pair interface (20 log10(pairs)), none on 2-channel devices. No Apple reply. It matters if you ever tap a multichannel device.
  - Whether the tapped signal is pre- or post-device-volume is **[UNVERIFIED]**; test it, because it decides how volume keys behave.
  - When denied permission, creation and `AudioDeviceStart` return noErr and you just get zeros.

### 3. Virtual audio driver (AudioServerPlugIn) as default output
- **Latency.** BlackHole claims zero driver latency; the consumer still adds at least one IO cycle plus our render. BackgroundMusic matches buffer sizes to reduce it. Expect roughly the same 10-25 ms as option 2 **[UNVERIFIED]**.
- **Install burden.** Admin install into `/Library/Audio/Plug-Ins/HAL`, coreaudiod restart or reboot (BlackHole's installer forces a reboot), Developer ID signing and notarisation, no App Store or sandbox. Uninstall is manual.
- **macOS 27 viability.** Still works. The BlackHole maintainer tested a macOS 27 Multi-Output plus BlackHole setup without trouble (issue #904 is one unreproduced report). eqMac 1.9.1 installs on macOS 27 after the helper was removed. Apple's own forum answer in June 2026 ([thread 832345](https://developer.apple.com/forums/thread/832345)) points app developers at Core Audio taps, not drivers, for capturing system audio. I found no deprecation of AudioServerPlugIn in the macOS 26 or 27 release notes.
- **Cons.** If the app dies while the virtual device is default, the system is silent. The virtual device as default breaks hardware volume keys unless the driver implements volume controls (BackgroundMusic does). Apps with a virtual default output can trigger the mic indicator (BackgroundMusic 0.5.0 stops processing when idle to avoid it). A macOS 15 report ([772098](https://developer.apple.com/forums/thread/772098)) says a CAPlayThrough-style loop from a virtual device failed with a 'stop' error; no resolution.
- **Verdict.** Worse than option 2 on install, safety and macOS drift for no latency gain.

### 4. Hybrid: native primary plus unmuted global tap mirror
- **Primary latency added: zero.** The default device is untouched.
- **Mirror.** The tap copy is always at least tap-cycle plus render late. To line it up with the primary you can only delay the primary, which this design forbids. So alignment is possible only if `L_primary >= tap_latency + L_mirror`. Built-in speakers report about 23 ms (section C), so speakers as primary and the jack as mirror may work, and a Bluetooth mirror will not (it is slower than any wired primary). **[UNVERIFIED]** until the jack latency is read.
- **Interference.** An unmuted tap leaves the original outputs intact and so is the least invasive option. It also captures everything the primary plays, including a DAW's output if not excluded, so exclude it.

### Recommendation
Use option 2 with these rules:
1. Tap scope: prefer the device-scoped tap on the built-in output (guitar traffic to the UMC202HD never enters it). If a global tap is needed, exclude AmpliTube, the DAW, our own process by `bundleIDs` and enable `processRestoreEnabled` so the exclusion survives relaunch (macOS 26+).
2. Mute behaviour `mutedWhenTapped`, so a crash or stopped reader returns the audio to the hardware.
3. Output engines per device, ASRC only where `kAudioDevicePropertyClockDomain` differs from the capture domain. This M2's built-in mic and speaker share one non-zero domain [V-local]; the jack device's domain is **[UNVERIFIED]** and the same codec may share it.
4. Fall back to option 1's non-stacked aggregate (sync-delay style) if two same-clock devices (speakers and jack) work well that way and the ASRC work is not wanted.
5. Add a "guitar mode" that tears down all our IO when the UMC202HD reports `kAudioDevicePropertyDeviceIsRunningSomewhere` (property listener), when the guitar app launches, or by manual toggle.

Trade-off: option 2 adds an estimated 10-25 ms to everything we capture and needs the ASRC and watchdog code; in return it is the only option giving EQ, loudness, sub-ms delay, intact hardware volume keys per device and a safe failure mode.

---

## C. Feasibility facts

### C1. Built-in speakers plus jack on Apple Silicon
- On T2-era and later Macs (MacBook Air 2018, Mac mini 2018) the jack and internal speakers are "separate devices, completely independent from one another", and macOS auto-switches to the jack on plug-in; the jack device is hidden until something is plugged in ([Rogue Amoeba, 2018](https://weblog.rogueamoeba.com/2018/11/09/apples-newest-macs-include-better-built-in-audio-devices/); [TidBITS](https://tidbits.com/2018/11/19/new-macs-separate-speaker-and-headphone-jack-audio/)). Older Macs had one device with two data sources where "only one of these ports is allowed to be active at a time".
- [V-local] On this M2 Air (jack empty), `BuiltInSpeakerDevice` exposes data sources `[ispk]` only, and the built-in mic and speaker share clock domain 1835100526 (non-zero). This agrees with a separate-device design but is not proof for the plugged state.
- Whether a plug physically or in firmware silences the speakers on the M2 Air: **no authoritative source found.** One forum thread (Mac Studio M1/M2, [mac-forums](https://www.mac-forums.com/threads/using-both-headphones-and-internal-speakers-together.379076/)) says Multi-Output ignored the headphone jack, with a guess about a physical switch; an Apple Community thread says the speaker output is cut off on a 3.5 mm plug (with a note that it may be software). Multi-Output guides ([amionmute](https://www.amionmute.com/blog/multiple-audio-outputs-mac.html)) list "MacBook Pro Speakers" and "External Headphones" as combinable, without evidence for Apple silicon.
- **Test:** plug the speakers into the jack, run `probe`, look for a second device (name "External Headphones" in the guides; UID **[UNVERIFIED]**), then build a Multi-Output Device with both and listen at the laptop speakers.

### C2. Typical output latencies
Total output latency from an IOProc deadline to sound is roughly `buffer frames + SafetyOffset + device latency (kAudioDevicePropertyLatency) + stream latency (kAudioStreamPropertyLatency)`, read per scope with the output scope. For aggregates the HAL reports a combined figure and compensates between sub-devices.
- **Built-in speakers, measured here [V-local]** at 44.1 kHz: buffer 512, device latency 68, safety offset 73, stream latency 876. Sum with buffer: 1529 frames = 34.7 ms (23.1 ms before the buffer). The large stream figure is the speaker DSP reported by the driver.
- **Headphone jack:** not measured (nothing plugged in). **[UNVERIFIED]**
- **USB class-compliant (UMC202HD):** no official figure. Users report about 10.3 ms round-trip on macOS ([JamKazam forum](https://forum.jamkazam.com/showthread.php?pid=755)) against about 4 ms on Windows drivers. The numbers depend on the buffer the app sets, and class-compliant devices may report latency inaccurately (RME says its reported values are fake; that is a different device).
- **Bluetooth:** RTINGS measured 173 ms (SBC) and 166 ms (aptX) on one headset and 7 ms wired ([RTINGS](https://www.rtings.com/headphones/learn/research/latency)); SoundGuys Android averages are about 308 ms (SBC) and 316 ms (aptX). AirPods report about 160 ms but measure 215-220 ms on a fresh start and about 180 ms later ([Apple forum 679274](https://developer.apple.com/forums/thread/679274), iOS). Airfoil-class tools see 150-300 ms. Latency varies by session, so re-measure or let the user tune.
- Read all four properties from Core Audio at runtime for a starting delay, then trim by ear or by mic. Reported values for Bluetooth and class-compliant devices can be wrong.

### C3. Acoustic auto-calibration
- **Method (AudioSync, [calibrate.rs](https://github.com/yassersutojoyo/audiosync/blob/main/core/src/calibrate.rs)):** play a 0.75 s log sweep 300-8000 Hz at -18 dBFS with 20 ms raised-cosine fades through each output in turn, record with the built-in mic, find the arrival by FFT cross-correlation, record the host time when the signal entered each output's path, repeat 3 times, reject recordings that clip (3 samples at 0.99) or whose peak is under 12x the correlation median or whose echo exceeds 70% of the peak, and refuse if the repeats spread too much. Their code comment: Mac runs that measured right spread up to 3.2 ms, one stray was about 10 ms off.
- **Expected accuracy:** sample-level in the correlator, but the real limit is the repeatability of IOProc start timing, reflections, mic position and the 34.3 cm per ms path difference. Plan on about ±1-3 ms automatic and then a fine slider (the whole reason for sub-ms steps).
- **Pitfalls:**
  - Mic input latency is large and constant (this Mac: input stream latency 1328 frames plus safety 50 [V-local]) but cancels if both outputs are measured against the same recording method.
  - Measure at the listening position, not the laptop.
  - Fade or mute the music during the test.
  - Headphones cannot be measured acoustically (TuningMac skips them).
  - Voice-processing or echo-cancel modes on the mic would distort timing; only use a plain HAL input IOProc **[UNVERIFIED]** for how macOS 27 treats mic modes.
  - Needs the Microphone TCC permission in addition to system audio capture.

### C4. Pro-audio safety (AmpliTube 5 plus UMC202HD)
Rules that give zero interference:
1. Never put the UMC202HD in an aggregate, and never create an IOProc on it unless the user explicitly mirrors to it.
2. Never write `kAudioDevicePropertyNominalSampleRate`, `kAudioDevicePropertyBufferFrameSize` or hog mode on it. Reading is fine. Note that the HAL runs a device at the smallest buffer any client asks for, so an IOProc of ours on it could only lower the buffer, never raise it.
3. Scope the tap so guitar audio is not captured: device-scoped tap on the built-in output, or a global tap with AmpliTube, DAW and plug-in host helpers excluded by bundle ID. A global `mutedWhenTapped` tap that included AmpliTube would mute its output to the interface **[UNVERIFIED]**, so test this before shipping.
4. Listen to `kAudioDevicePropertyDeviceIsRunningSomewhere` and the sample-rate and buffer-size properties of the UMC202HD, and go passive (destroy taps and aggregates) while it runs, with a manual override.
5. Our own audio threads: keep the IOProc free of locks, allocation and logging; join `kAudioDevicePropertyIOThreadOSWorkgroup`; do UI and device-change handling off the audio thread; keep the CPU use below 1% (see C5).
6. Rebuild instead of resuming when the default device or sample rate changes (forum reports require rebuilding both tap and aggregate).
- macOS 27 note: a forum thread ([853348](https://developer.apple.com/forums/thread/853348)) says `AVAudioSession` buffer-duration requests are ignored on macOS 27 for iPad-on-Mac and Catalyst apps (stays 512), while a pure macOS app can still set 32 frames. Build as a native macOS app.

### C5. DSP cost [V-local]
Benchmark `bench.swift` (Swift -O, Accelerate, M2 MacBook Air, macOS 27.2.1, 20 s of 48 kHz stereo in 512-frame blocks, two runs):

| Stage | Result |
|---|---|
| 10-band biquad, 2 channels (vDSP_biquad) | 0.08-0.17% of one core |
| Delay line, 2 channels, 50 ms | 0.04-0.06% |
| 64-tap sinc ASRC, 512 phases with linear phase interpolation, 2 channels, per output | 0.15-0.19% |

These are order-of-magnitude figures from a synthetic loop (no IO wake-ups, no cache pressure from other apps). For three outputs expect well under 1% of one core in DSP; scheduling and IOProc wake-ups will dominate.

### C6. macOS 26/27 and permissions
- **Permission:** `NSAudioCaptureUsageDescription` in Info.plist; the prompt appears at the first `AudioDeviceStart` of an aggregate containing a tap, not at tap creation ([Apple sample](https://developer.apple.com/documentation/coreaudio/capturing-system-audio-with-core-audio-taps.md), [dev.to](https://dev.to/nickdelv/2000-buffers-of-nothing-3i8)). The TCC service is `kTCCServiceAudioCapture`; the settings area is "Screen & System Audio Recording" (system audio section) and one blog says the prompt reads "System Audio Recording". If denied, every call returns noErr and you receive zeros. There is no public preflight API (AudioCap uses private TCC SPI). One Xcode pitfall: `INFOPLIST_KEY_NSAudioCaptureUsageDescription` can be dropped, so check the built plist with `plutil -p`. Another article uses the key name `NSSystemAudioCaptureUsageDescription`, which Apple's page does not.
- Apple's June 2026 forum answer endorses taps over ScreenCaptureKit for audio only.
- macOS 26 additions: `CATapDescription.bundleIDs` and `processRestoreEnabled` [V-hdr]. macOS 27 release notes: no Core Audio entries (searched for audio, aggregate, tap, coreaudiod, driver). The only new Core Audio header item is `kAudioDevicePropertySuggestedReferenceDevice` [V-hdr].
- Known bugs to design around: zero-buffer stalls (forum 825780), level attenuation on multichannel taps (806799), BlackHole-plus-Multi-Output report on macOS 27 (#904), eqMac driver-update failures on macOS 27.0 (#1035).

---

## Test plan before committing to a design (all quick)
1. Plug in the jack and run `probe`: is there a second device, and what are its UID, latency, safety offset, stream latency, clock domain and data sources?
2. Create a Multi-Output Device with speakers plus jack and listen: do both play?
3. Create a tap-only private aggregate in a scratch app and check whether the tapped signal follows the system volume, and whether `mutedWhenTapped` on a device-scoped tap leaves audio to another device untouched.
4. Loopback-measure the added latency of tap plus render at 128, 256 and 512 frames.
5. Try `kAudioSubDevicePropertyExtraLatency` on a non-stacked aggregate with a click and a scope or mic: sign, range and fractional-frame behaviour.
6. With AmpliTube and the UMC202HD running, confirm our app causes no sample-rate or buffer change and no dropouts.

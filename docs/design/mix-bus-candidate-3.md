# BetterTune Mix Bus: Angle 3 (Challenger) Design

Status: design proposal, no repository changes. Date: 2026-11-30.
Scope: a real mix bus (apps -> per-app strips -> one sum -> master chain -> per-device lanes) with Audio Unit hosting at app, master and device level, on top of the current BetterTune code (branch `dev`).

Evidence tags used throughout: **[C]** = read in the repo code, **[H]** = stated in the CoreAudio SDK headers on this Mac, **[R]** = from `docs/research/*.md` or `docs/spec.md`, **[?]** = hypothesis that must be confirmed by an experiment in section 15. Nothing tagged [?] is relied on without a fallback.

---

## 0. Verdict in one page

I examined the two architectures this task describes. I call them:

- **P (ring bus).** Keep one tap + aggregate + IOProc per app. Each IOProc writes its processed stereo into a shared mix ring. A second "bus renderer" IOProc, on the output aggregate, drains the ring, runs master + lanes.
- **S (sub-tap bus).** One aggregate per bus whose tap list holds one sub-tap per app; one IOProc sums them (this is the direction of spec section 5.1, and `docs/spec.md` section 15 notes the code never built it).

Both have a real flaw:

| | P (ring bus) | S (sub-tap bus) |
|---|---|---|
| Latency vs today | +1 to +2 IO cycles: producer IOProc and consumer IOProc are different HAL threads on different callbacks, so a ring needs at least one block of slack | 0 extra cycles |
| Clocking | N aggregates, each with its own tap/clock phase, feeding one consumer; needs prefill + drift control per producer | one clock, sample aligned |
| App start/stop | isolated and trivial (new aggregate) | **recomposes the aggregate on every start/stop**: IO restarts, `mutedWhenTapped` audio leaks to hardware while IO is down [H: muting lasts only "for the duration of the read activity"], and rewriting `kAudioAggregateDevicePropertyTapList` for every browser tab is not acceptable |
| Failure isolation | one app's tap dying only affects that app | one bad sub-tap is inside the one IOProc that renders everything |
| Cost | N aggregates, N IOProcs, N threads wakeups per cycle | 1 of each |

**Design I recommend: the Slotted Bus (SB).** It keeps S's single clock, single IOProc and zero extra latency, and recovers P's property that "an app starting or stopping never touches the audio path":

1. The bus aggregate has a **static composition**: output sub-devices + `K` (default 8) pre-created **slot taps** + (system bus only) **one device-scoped catch-all tap**.
2. App churn is handled by **rewriting the description of an existing tap** (`kAudioTapPropertyDescription`, documented in the header as settable: "can be used to modify and set the description of an existing tap" [H]) and flipping RT-visible atomics, never by recomposing the aggregate or restarting IO.
3. Anything that really changes the topology (device set, sample rate, buffer-incompatible changes, AU chain re-instantiation, health recovery) uses one universal primitive: **make-before-break generation swap** with a warm-up window so that delay lines, EQ states, AU tails and levelers are already running when the crossfade starts.
4. The catch-all tap is the safety net: it captures everything that plays to the bus device and is not claimed by a slot, so a not-yet-slotted app (new app, notification, system sound) is never un-mixed and never plays raw. That removes FineTune issue #170 (first 200-500 ms unprocessed) by construction [R].
5. Capture is **by inclusion everywhere except one place** (the system bus's catch-all). On any non-system bus there is no exclusive tap at all, so a bus can never sweep up the guitar path by accident. This is a structural guarantee, tested statically (section 13).
6. A degradation ladder keeps the current per-app engine (`ProcessTapController`) as a legacy fallback during rollout: SB -> legacy per-app -> direct (no processing). Audio is never held hostage to the new path.

Added latency of the bus path versus today's single-device path: **0 extra IO cycles**; versus no BetterTune: exactly one IO cycle (same as today). Section 8 gives the table. Effects that report latency add exactly their reported latency; out-of-process AUs in the safe (decoupled) mode add one more cycle on only that chain.

The challenger part: the design depends on three behaviours I could not confirm from headers (live description rewrite, parked-slot description, two taps on one process). Section 15 puts those first, each with a specified fallback that still meets all hard requirements.

---

## 1. What exists today (read before designing) [C]

- `ProcessTapController` (1967 lines): one tap + one private aggregate (`BetterTune-<pid>`) + one IOProc per app. Taps use `CATapDescription(processes:deviceUID:stream:)` with `.mutedWhenTapped` and `isPrivate`, **but fall back to `stereoMixdownOfProcesses`** when the stream tap fails (`createProcessTap`). That fallback is not device-scoped, so it would also capture an app's output to the UMC202HD. The new design forbids any non-device-scoped tap (section 11).
- Multi-device output: when `flatUIDs.count > 1` the aggregate is non-stacked and the IOProc calls `processLaneBuffers`: tap -> ramp (volume x crossfade x output gate) -> app EQ -> master EQ -> leveler into `LaneSet.source` (stereo interleaved), then each `LaneProcessor.process` writes one output buffer (gain, channel mode, polarity, device EQ, AutoEQ, loudness, soft limiter, ring delay with 20 ms crossfade) [C: `LaneProcessor.swift`, `ProcessTapController.processLaneBuffers`].
- The IOProc is created with a NULL dispatch queue (correct: a non-NULL queue makes the HAL dispatch the block synchronously onto it [H: `AudioDeviceCreateIOProcIDWithBlock` doc]).
- Hardware input streams are disabled through `kAudioDevicePropertyIOProcStreamUsage` so interfaces do not power preamps. `inputStreamUsageFlags` marks only the trailing tap stream as used [C]. The tap buffers are the trailing input buffers; hardware inputs come first.
- Crash safety: `CrashGuard` keeps a fixed C array of aggregate IDs and destroys them in a signal handler (SIGABRT/SEGV/BUS/TRAP); `OrphanedTapCleanup` destroys any aggregate named `BetterTune-*` at launch (it would also kill a second running instance's aggregates).
- Health: 2 s poll, `hasRecentAudioCallback(within: 3)`, 3 misses -> `recreateTap`, 20 s cooldown. Stale tap cleanup after 30 s.
- `AudioEngine` (2683 lines) owns routing (`setDevice`, `routeFollowsDefaultApps`, `ensureTapExists`, `ensureTapWithDevices`, device connect/disconnect handlers, BT rate handler, group activation, `laneSettingsMap`).
- Aggregate creation blocks the main actor: `waitUntilReady(timeout: 2.0)` inside `activate` (main-actor).
- `kAudioAggregateDeviceTapAutoStartKey = true` is set. Per the header, `AudioDeviceStart` then **waits until a tapped process receives its first audio** [H]. For a bus whose catch-all captures "everything", this can block the caller for an unbounded time on a quiet system. The new design sets it to false.

Header facts the design rests on [H]:
- `CATapDescription` has `initExcludingProcesses:andDeviceUID:withStream:` and `initWithProcesses:andDeviceUID:withStream:`; the tap format "will match the format of this stream"; `processes`, `bundleIDs` (macOS 26), `exclusive`, `privateTap`, `muteBehavior` are properties; `processRestoreEnabled` exists.
- `kAudioTapPropertyDescription ('tdsc')` can modify an existing tap's description; `kAudioTapPropertyFormat` reads the format.
- `kAudioAggregateDevicePropertyTapList` is a CFArray of tap UIDs on the aggregate; `kAudioAggregateDevicePropertySubTapList` the sub-tap objects. Sub-tap dictionary keys: `kAudioSubTapDriftCompensationKey`, `...QualityKey`, `kAudioSubTapExtraInputLatencyKey`, `kAudioSubTapExtraOutputLatencyKey`.
- `kAudioSubDevicePropertyExtraLatency` (Float64 frames): added to/subtracted from the aggregate's own latency compensation for that sub-device.
- `mutedWhenTapped`: "audio is captured ... and also sent to the hardware until the tap is read by another client. For the duration of the read activity no audio is sent to the hardware."
- `kAudioDevicePropertyIOThreadOSWorkgroup` returns the IO thread's `os_workgroup_t`.
- `kAudioProcessPropertyDevices`, `...IsRunningInput`, `...IsRunningOutput`, `...BundleID` exist on process objects.

---

## 2. Concepts

| Term | Meaning |
|---|---|
| **Bus** | One output device set (one device, or an output group's members) with its own aggregate, master chain, lanes. Identified by `BusKey = sorted member UIDs + role`. |
| **System bus** `B_sys` | The bus whose device set is the macOS default output (single device or active group). Only this bus has a catch-all tap. |
| **Ad-hoc bus** `B_x` | A bus for apps explicitly routed to a device set other than the system output. Slots only, no catch-all. |
| **Generation** | One concrete set of CoreAudio objects (aggregate, taps, IOProc) plus RT state for a bus. A bus has 1 live generation, and 2 during a swap. |
| **Slot** | A pre-created tap in the aggregate whose description is re-pointed to an app. Has an RT "strip" (volume, EQ, AU chain, balance, leveler, VU). |
| **Catch-all (C-tap)** | One exclusive device-scoped tap on the system bus: every process playing to the tap-source device except explicitly excluded ones. It has its own strip ("System / unassigned"). |
| **Claim** | Exactly one owner for each audio-producing process: `slot(bus,i)`, `catchAll(bus)`, `direct`, or `ignored`. The `ClaimRegistry` enforces this. |
| **Lane** | Existing per-device processing path (`LaneProcessor`). |
| **Strip** | Per-source RT processing (slot or catch-all). |

---

## 3. Architecture diagram

```
                      MAIN ACTOR (graph owner, non-RT)                      BUILDER QUEUE (serial, utility QoS)
 AudioProcessMonitor -> ClaimRegistry  ---- plans ---->  BusCoordinator ---- build/destroy ----> HALDriver (CoreAudio calls)
 AudioDeviceMonitor  -> BusPlanner (pure)                 |  per BusKey: BusController            AU instantiate + prime render
 Settings / Engine   -> ParamStore (pure)                 |    live: BusGeneration  (+ next: BusGeneration during swap)
                                                          v
                                         ParamMailbox (SPSC cmd ring) + atomics   ^ RTEvents ring (RT -> main, ~30 Hz drain)
 ===================================================================================================================
                                   REAL-TIME (one HAL IO thread per bus aggregate)
 ===================================================================================================================
  Process audio (playing to tap-source device S)
     |  mutedWhenTapped: raw path to hardware is muted while this aggregate is running IO
     v
  +---------------------------------- Aggregate "BT-bus-<pid>-<gen>"  (private, non-stacked, clock = clock device) -------------+
  | sub-devices: D1 (clock), D2 ... (drift comp only if clock domain differs)                                                  |
  | taps (static list): [C] [S0] [S1] ... [S7]       input streams: hardware inputs DISABLED, tap streams enabled             |
  +--------------------------------------------------------------------------------------------------------------------------+
        |input buffers (one per tap)                                                                         ^ output buffers (one per sub-device stream)
        v                                                                                                    |
  IOProc(inInputData, outOutputData)                                                                         |
   1. drain ParamMailbox, read generation fade state, publish heartbeat                                       |
   2. for each tap i (C, S0..S7):                                                                             |
        if strip idle and tail finished: skip                                                                 |
        strip: pick stereo pair -> meter(pre) -> ramp(volume*boost*mute*claimFade) -> app EQ -> app AU chain  |
               -> balance -> per-app leveler -> accumulate into MIX (stereo f32)                              |
   3. handover cancellation (C -= S during promotion overlap)                                                 |
   4. MASTER: master volume ramp -> master EQ -> master AU chain -> master leveler -> post-master tap point   |
   5. per lane L (one per sub-device stereo pair):                                                            |
        gain/trim/solo/mute -> channel mode -> polarity -> device EQ -> AutoEQ -> device AU chain             |
        -> loudness compensation -> balance -> soft limiter -> delay line (user delay + AU-latency compensation)
        -> write into this lane's output buffer ---------------------------------------------------------------+
   6. generation fade (equal power) multiplies the final lane output
```

Several buses = several independent copies of the box above. They share nothing on the RT side. They share the main-side `ClaimRegistry`, which is what keeps the guitar path safe.

---

## 4. Capture model and the claim registry

### 4.1 Which processes go where

Inputs (main actor, from `AudioProcessMonitor`, settings, and `kAudioProcessPropertyDevices`):

```
process P (per app, grouped by bundle id as AudioApp today)
  playsOnDevices(P)   = kAudioProcessPropertyDevices (output scope)
  isDirect(P)         = user "direct" list OR performance mode OR isRunningInput(P) (PS-4 auto-direct)
  route(P)            = follow-system | explicit device set X
```

Claim rules (pure function `ClaimPlanner.plan(...) -> [ProcessID: Claim]`, fully unit-testable):

1. `isDirect(P)` or `P == self` or P is in the system-daemon exclusion list (reuse `AudioProcessMonitor.systemDaemonPrefixes/Names`, minus an allow list for the notification/system-sound daemons) -> `direct`/`ignored`. The process is put in the exclusion list of every exclusive tap and appears in no include tap.
2. `route(P) == follow-system` and the system bus exists -> `slot(B_sys)` if the pool has a free slot and P qualifies (see 4.2), else `catchAll(B_sys)`.
3. `route(P) == explicit X` -> `slot(B_x)` (create `B_x` if needed). It is excluded from `B_sys`'s catch-all so it is not mixed twice. Its tap source device is where it actually plays (usually the system default) [C: FineTune does the same: tap source != aggregate output].
4. A process that plays **only** to a device that is neither the tap-source device of a bus it is claimed by nor an output of one is never tapped. This is what keeps AmpliTube -> UMC202HD untouched. A tap descriptor can only name a device that the planner allows (section 13 property test).

### 4.2 Slot policy

Slots are assigned **on process-object appearance**, not on first audio (the process object appears when the app opens an output client, which precedes audible audio in practice [?E4]). Qualifying: any app that is shown in the popup, or has non-default per-app settings, or has an AU chain. Overflow beyond `K` stays in the catch-all, with default processing and no per-app meter.

Rationale: this makes "slot assignment" a ~ms property write that usually wins the race against the first buffer, so the common case has **no handover at all**; the catch-all covers the race.

### 4.3 Handover protocol (catch-all <-> slot), make-before-break

Promotion (app currently audible in the catch-all):

```
1. main: slot.set(description = include(P, deviceUID S, stream n))         -- app now in BOTH taps
2. RT  : strip.claimFade = ramp 0 -> 1 over 5 ms; handoverCancel(slot) = ON  (mailbox, takes effect next cycle)
         during overlap: C' = C - S   (S sample-aligned with C; both taps read the same device stream, no drift comp [?E5])
3. main: C.set(description = exclusive(excluding ... + P))                 -- app leaves the catch-all
4. main: wait >= 3 IO cycles (measured from RT cycle counter, not wall time), then handoverCancel = OFF
```

If E5/E6 show S and C are not sample exact or do not both receive a full-gain copy, step 2 degrades to "accept the overlap": at most 2-3 cycles of +6 dB on one app only at onset, protected by the lane soft limiter. Cancellation is an optimisation, not a correctness requirement.

Demotion (slot -> catch-all) happens only when the strip has been idle (peak 0 and AU tail elapsed) for >= 100 ms, so the reverse overlap is inaudible. Slot release after the process exits: 30 s grace, as today's stale-tap cleanup.

Direct <-> bus: add to the exclusion list first, then fade the slot out (10 ms) then park. Bus A -> bus B: make-before-break (B slot fades in over 10 ms while A slot fades out; both buses momentarily play it on two device sets, which is the intended cross-over). If `B_x` does not exist yet the app stays on `B_sys` until `B_x`'s generation is live.

### 4.4 System sounds

System sounds and notifications are processes of the system-sound daemons. With the catch-all they are captured (FineTune never captured them, so they stayed on the clock device only [R]). The catch-all strip is "System / other apps" with its own volume (F15). If a group has "include system sounds" off (GR-7), those daemons go in the catch-all exclusion list, which restores today's behaviour. Siri/dictation/FaceTime daemons stay in the default exclusion list because tapping them caused real bugs in FineTune [R: PR #153 reference in finetune-engine.md].

---

## 5. Aggregate composition

`BusAggregateBuilder.description(plan)` (pure, unit-tested as dictionary assertions):

| Key | Value | Why |
|---|---|---|
| name | `BetterTune-bus-<pid>-<gen>` | `OrphanedTapCleanup` can tell dead owners apart (section 12) |
| uid | `com.studiobaeks.BetterTune.bus.<pid>.<gen>.<uuid>` | same |
| `IsPrivate` | true | tap autostart requires it too |
| `IsStacked` | **false** for every bus, including single-device (keeps preferred stereo pair addressable) [C: existing reasoning in `planAggregate`] | lanes |
| `MainSubDevice`, `ClockDevice` | the clock device (user pick; default built-in; BT never auto-clock [R: discussion #469]) | |
| sub-devices | members in clock-first order; drift comp only if `clockDomain` differs, quality max [C] | |
| `TapAutoStart` | **false** | `AudioDeviceStart` would wait for first audio [H] |
| taps | `[C?] + [S0..S(K-1)]`, each with `drift = false` when the tap-source device is the clock device or shares its clock domain, else true at max quality; BT tap source: false [C] | single clock, sample alignment |

Hardware inputs: after IOProc creation, apply `kAudioDevicePropertyIOProcStreamUsage` so only the trailing `tapCount` input streams are used (generalising `inputStreamUsageFlags(inputCount:outputCount:isLaneMode:)` which today keeps exactly one) [C]. The RT code finds tap `i` as input buffer `(inputBufferCount - tapCount + i)`, and the builder asserts `streamCount(input) >= tapCount` and that each tap buffer is non-NULL after start; failure -> ladder (section 12).

Tap format: device-scoped taps match the tap-source stream format [H]. All taps of one bus share one source device, hence one format. The strip reads the device's preferred stereo pair (existing `preferredStereoChannelIndices`) from that interleaved buffer. Buses never contain a `stereoMixdown` tap.

Pool size `K`: 8 by default (setting 4-16). E3 measures the real ceiling.

Parked slot description (empty slot): see E2. Candidates in order: (a) include-mode with `processes = []`; (b) include a bundle ID that never exists via `bundleIDs` (macOS 26 [H]); (c) include a ghost process object owned by a tiny `btparking` helper that never produces audio. Candidate (c) always works, costs one helper process.

---

## 6. Data flow per audio thread

One IOProc per bus generation. All memory is allocated before `AudioDeviceStart`. Pseudocode with the RT rules applied (no allocation, no locks, no logging, no ObjC, no Swift runtime retain traffic on hot paths):

```
func render(inputs: UnsafePointer<AudioBufferList>, outputs: UnsafeMutablePointer<AudioBufferList>, now: AudioTimeStamp)
  heartbeat.store(mach_absolute_time())                      // Atomic<UInt64>, relaxed
  cycle &+= 1; rtEpoch.store(cycle)                          // retire-list reclamation clock
  mailbox.drain(apply)                                       // SPSC pop <= 16 commands: assign slot, set chain ptr, set lane table
  fade = gen.fadeGain(frames)                                // warm-up/crossfade state machine (section 9)
  outputs.zero()
  for chunk in frames split by maxFrames (4096):
     mix.zero(chunk)
     for strip in [C] + slots where strip.state != parked:
         src = tapBuffer(strip.index); n = chunk
         peak = max|src| over preferred pair            // VU, vDSP_maxmgv; atomic store
         if strip.idle && tail == 0 { continue }          // skip, but keep its smoothers alive
         ramp gain (vol*boost*mute*claimFade) into strip.buf
         appEQ.process; chain.process(strip.buf) (AU host); balance; leveler
         if handoverCancel && strip == C { C -= S[strip.cancelWith] }  // done at accumulate time
         mix += strip.buf
     master.volume ramp -> masterEQ -> masterChain.process(mix) -> masterLeveler
     for lane in lanes: lane.process(source: mix, ...)        // existing LaneProcessor + AU chain hook
  apply fade to outputs
```

What stays identical to today: the exponential gain ramp (`rampCoefficient`, 30 ms), peak-over-all-channels metering, the lane processors, soft limiter, the 20 ms delay crossfade. What changes: strips accumulate into one `mix`, and master/lane work happens once per bus instead of once per app.

Per-app loudness compensation moves to the lane (uses `deviceVolume x masterGain`); per-app volume no longer participates because there is no per-app lane. This is already the behaviour spec section 6.5 describes for group lanes. Per-app leveler remains per strip; the master leveler (MS-3) is one instance.

Threads and their jobs:

| Thread | Work | Rules |
|---|---|---|
| HAL IO thread per bus (device workgroup) | everything above | RT-safe only |
| Main actor | graph state, ClaimRegistry, UI, settings, ParamMailbox producer, 30 Hz poll of RT events/meters | never blocks on CoreAudio |
| Builder queue (serial, utility) | `AudioHardwareCreateProcessTap`, `AudioHardwareCreateAggregateDevice`, readiness wait, `AudioDeviceCreateIOProcIDWithBlock`, `AudioDeviceStart/Stop`, destroy calls, AU instantiation, prime render, `fullState` reads | all potentially long CoreAudio IPC lives here (fixes today's `waitUntilReady` on the main actor [C]) |
| AU worker (only for decoupled out-of-process chains, section 10.4) | renders the chain one cycle behind | joins the aggregate's IO workgroup (`kAudioDevicePropertyIOThreadOSWorkgroup`), RT priority |
| Watchdog (main-queue timer, 1 Hz; AU watchdog 10 Hz) | heartbeat checks, escalation ladder | non-RT |

---

## 7. Ownership and lock-free structures

```
BusCoordinator (@MainActor)
 +- ClaimRegistry (value type, main only)
 +- [BusKey: BusController] (@MainActor)
      +- live: BusGeneration
      +- next: BusGeneration?                       // only during a swap
 BusGeneration (class, @unchecked Sendable)
      +- hal: HALHandles {aggregateID, tapIDs[K+1], ioProcID, deviceIDs}   // builder-queue owned
      +- rt: BusRT (final class, raw buffers, Unmanaged retained by the IOProc block)
      +- retireList: RetireList                                             // main side
 BusRT
      +- strips[K+1]: StripRT { atomics, EQ/leveler objects, chain slot }
      +- mix, scratch buffers, lanes: LaneSet (existing), fade state, mailbox consumer
```

Rules:

1. **Scalars** (gain targets, mute, balance, delay, trim): `Atomic<UInt32/UInt8/Int/Bool>` with `.relaxed`, like `LaneProcessor` already does [C]. Use `Synchronization.Atomic` only; no `nonisolated(unsafe)` for new RT state (the current `ProcessTapController` uses `nonisolated(unsafe)` plain vars, which is a data race by the language model even if benign on arm64).
2. **Structured changes** (assign slot, swap an AU chain, replace the lane table, change tap channel mapping): `ParamMailbox`, a fixed-size SPSC ring of POD commands (`enum`-tagged struct <= 64 bytes, power-of-two capacity 256), `Atomic<Int>` head/tail with acquire/release. Producer = main actor only (it is single-threaded by isolation). Consumer = IOProc. Full ring -> drop-oldest for idempotent commands (`setGain`), backpressure flag for structural ones (main retries next tick; a structural command is never dropped).
3. **Object replacement** (new `EQProcessor` setup, new AU chain, new `LaneSet`): publish by storing an unmanaged pointer bit-pattern in `Atomic<UInt>`; the IOProc loads it with `.acquiring`. The previous object goes to `RetireList` with the current `rtEpoch`; the main-side timer frees it when `rtEpoch >= retiredAt + 2` (two full IO cycles later) **or** the IOProc has been stopped. No frees on the IO thread.
4. **RT -> main**: SPSC `RTEventRing` (underrun detected via host-time gap, strip stall, AU hang, AU overrun, handover cancel residual). Meters are `Atomic<UInt32>` float bit patterns read by the 30 Hz UI poll; no ring needed.
5. **Existing processors** (`EQProcessor`, `AutoEQProcessor`, `LoudnessCompensator`, `LoudnessEqualizer`) keep their own atomic setup swaps [C]; the bus only wraps them.
6. **Teardown order** (builder queue): fade to silence -> `AudioDeviceStop` -> `AudioDeviceDestroyIOProcID` (after it returns the HAL guarantees no more callbacks) -> destroy aggregate -> destroy taps -> release `BusRT` (`Unmanaged.release`) -> release AU instances. Never free RT memory before the IOProc is destroyed. The IOProc block captures `Unmanaged<BusRT>` (no ARC traffic per call).
7. Swift 6 strict concurrency on for the new `Audio/Bus` and `Audio/AU` targets; `BusRT` is the only `@unchecked Sendable` type, with a documented invariant list at the top of the file.

---

## 8. Clocking and latency budget

### 8.1 Clocking

- One aggregate = one clock (clock device, `kAudioAggregateDeviceClockDeviceKey`). The system bus's tap-source device is the macOS default output, which the group logic already sets to the clock device (spec 5.2). So the catch-all and every slot are on the **same clock** as the aggregate: drift compensation off, no resampler, taps sample aligned with each other, which is what makes handover cancellation and zero extra latency possible [?E5].
- Ad-hoc buses read from the default device (clock domain A) and render on device Y (domain B): taps get drift compensation (max quality) unless `kAudioDevicePropertyClockDomain` matches. That costs the HAL resampler's latency and CPU; it is limited to ad-hoc buses, which are the rare case. If measurements say the resampler adds more than one cycle, ad-hoc buses set clock = tap-source device (not a sub-device) is the alternative [?E5b].
- Bluetooth: no tap drift comp (tap and output share the BT clock) [C]. A BT lane inside a wired group is a follower with drift comp; its A2DP/SCO sample-rate flips force a generation swap of the whole bus (sections 9, 11). If that proves disruptive in practice, the escape hatch is a "satellite" lane: a BT device gets its own IOProc/aggregate fed from a ring (the AudioSync model in spec 5.6 B1) so rate changes only rebuild that lane. This costs one more block of latency on that lane only, which is already hidden by the BT device's 150-300 ms [R]. Not in phase 1.

### 8.2 Latency

Definitions: `T = frames / sampleRate` is one IO cycle.

Path today (any app with a tap): tap hop of one IO cycle; the DSP is in-callback and adds 0 [R: maintainer, #98: "one I/O buffer hop"; code confirms there is no look-ahead]. Real value is 1-2 cycles depending on tap/aggregate phase [R], measured in E7.

| Component | Bus path (this design) |
|---|---|
| tap -> IOProc hop | 1 cycle (unchanged vs today) |
| per-app strip, summing, master, lanes | 0 (same callback; LaneProcessor delay = user delay + compensation only) |
| slot/catch-all handover | 0 steady state; 2-3 cycles of overlap only during promotion, no added path latency |
| generation swap | 0 steady state; transient: crossfade 20-50 ms |
| built-in AUs, in-process | their reported latency L_au (most Apple dynamics/EQ AUs: 0 or small lookahead) |
| out-of-process AU, inline mode | L_au + XPC hop jitter (not a cycle); CPU risk |
| out-of-process AU, decoupled mode | L_au + **1 cycle** on that chain only |
| lane alignment | faster lanes get extra delay so that all lanes line up; the slowest lane gets none. Never adds latency to the slowest lane. |

Concrete numbers (one cycle `T`):

| Buffer | 44.1 kHz | 48 kHz | Today (1 cycle) | Bus path (1 cycle) | Worst case (2 cycles) | Decoupled-AU chain |
|---|---|---|---|---|---|---|
| 128 | 2.90 ms | 2.67 ms | 2.90 / 2.67 ms | 2.90 / 2.67 ms | 5.80 / 5.33 ms | + 2.90 / 2.67 ms |
| 256 | 5.80 ms | 5.33 ms | 5.80 / 5.33 ms | 5.80 / 5.33 ms | 11.61 / 10.67 ms | + 5.80 / 5.33 ms |
| 512 | 11.61 ms | 10.67 ms | 11.61 / 10.67 ms | 11.61 / 10.67 ms | 23.22 / 21.33 ms | + 11.61 / 10.67 ms |

So the bus adds **zero cycles over today**; against bare macOS it adds the same one cycle (2-3 ms at 128 frames up to ~11 ms at 512). Compare P (ring bus): 2 to 3 cycles in total, i.e. 5.8-8.7 ms at 128/44.1 and 23-35 ms at 512/44.1, because a ring between two IOProcs needs one block of slack plus up to a block of phase.

Guitar path: unchanged, not tapped. BetterTune must also never lower another device's buffer size: the existing rule "no IO buffer request when an audio interface is a member" [R: spec 15] stays, and no property is written to any device that is not a member of the bus (section 11).

Lane alignment with AU latency, defined exactly:

```
for each lane l:  E_l = sum over enabled device-chain AUs of ceil(latencySeconds * sampleRate)
                  c_l = max_k(E_k) - E_l                       // compensation, frames >= 0
                  effectiveDelay_l = clamp(userDelay_l + c_l, 0, ring capacity)
master-chain latency is common to all lanes: it shifts the whole bus, adds no relative misalignment, and is displayed as "bus latency".
```

HAL compensation for sub-device reported latency is separate and already done by the aggregate [R: spec 15 DL-5, unverified, E11]. `kAudioSubDevicePropertyExtraLatency` is not used for AU compensation (it needs an aggregate property write and may glitch; the in-callback delay line is already click-free). The delay ring capacity rule (`LaneSet.capacityMs`) must add the largest possible `c_l` (cap AU latency at 500 ms, user delay at 1 s -> ring 1.6 s; allocate lazily to current need + 250 ms as today).

---

## 9. Lifecycles

Universal primitive: **generation swap**.

```
S0 build next gen on builder queue:   create taps (K+1), aggregate, wait ready, create IOProc, set stream usage,
                                      construct BusRT with cloned processors and cloned AU chains (fullState), prime render
S1 start next gen with fade = 0:      AudioDeviceStart(next)                           [old keeps playing]
S2 WARM-UP (output muted):            next gen runs on live taps. Length W = max(60 ms, maxLaneDelay + maxChainLatency + 30 ms),
                                      <= 1.2 s typical <= 200 ms. Fills delay rings, EQ histories, AU tails, level detectors.
S3 CROSSFADE 30-50 ms equal power:    old fadeOut(cos), next fadeIn(sin). Both gens read the same processes (taps are muted-when-tapped
                                      by either). Reuse CrossfadeState math (EqualPower primary/secondary multipliers) [C].
S4 retire old:                        wait until old fade = 0 for 3 cycles, stop, destroy IOProc, aggregate, taps, free after epoch grace
S5 rebind:                            plugin windows re-bound to new instances of record; CrashGuard.untrack(old)
```
Requirements while swapping: `CrashGuard.trackDevice(next)` before S1; both aggregates in the guard list; if S0..S2 fails, old gen is untouched (make-before-break), error goes to the ladder.

Design property: during S2-S3 the app's raw audio stays muted because each gen's taps are read. If a gen dies mid-swap the other still reads.

Lane-parameter ownership across gens: all `LaneSettings`, strip params, chain parameters are pushed to both gens while `next != nil` (`BusController.broadcast`).

### 9.1 Event table

| Event | Handling | Audible effect |
|---|---|---|
| **App starts audio** (frequent) | Process object appears -> ClaimPlanner. Catch-all already captures it. If it qualifies: slot assignment = `tap.set(description)` + mailbox `assign(slot,i)` with 5 ms claim fade. No aggregate or IO restart. If audio starts before the slot is live, handover overlap (4.3). | none / <= 3 cycles overlap at onset |
| **App stops audio** | No HAL action. Strip idle detection: input peak 0 for 2 cycles and `tailSamplesRemaining == 0` (AU `tailTime`) -> skipped, smoothers retained. Slot demoted after 100 ms idle only if policy says so (no custom settings and popup closed) with a 30 s grace. | none |
| **Browser tabs / notifications** (bursts) | Browser helper processes join the browser's `AudioApp` (process list update = description rewrite for the slot). Short sounds from unslotted processes land in the catch-all, never raw. Rate-limit description rewrites to 20/s per tap, coalescing; debounce slot release 350 ms like `scheduleStaleCleanup` [C]. | none |
| **App re-routed** | 4.3 make-before-break; `B_x` created (swap build) before the app moves. Per-app crossfade (`performCrossfadeSwitch`) is replaced by the two-slot overlap. | 10 ms cross-over |
| **App set to direct** | exclusion write, then slot fade 10 ms, park. Direct audio is raw and un-delayed by construction. | brief overlap |
| **Group membership change** (device added/removed, clock changed) | New plan -> generation swap on `B_sys` with new lane layout (`LaneLayout.make`). Delay values restored from `OutputGroup`. Warm-up covers delay rings. If the device is the clock/tap-source and already gone, see device disconnect. | crossfade 30-50 ms; warm-up silent to listener |
| **Lane parameter change** (delay, trim, EQ, AU bypass) | Live atomics/mailbox, delay crossfade 20 ms [C]. | none |
| **Device connect** (member returns / new member) | `handleGroupDeviceConnected` equivalent -> plan includes it -> swap. Non-members: nothing. A connect that macOS turns into the new default output is reverted by the existing grace logic [R: spec 15 GR-8]. | crossfade |
| **Device disconnect (non-clock member)** | Old gen's lane for that device goes silent as the HAL drops it; `AudioObjectPropertyListener` fires -> plan without it -> swap. If `continueWithRemaining`. | other lanes continue; swap hides rebuild |
| **Device disconnect (clock or tap-source)** | Old gen's taps/clock die: its IO stops. Unavoidable gap = swap build time (target < 250 ms). To make this rare, default clock = built-in; and a pre-built standby generation for the fallback device is deliberately not planned (an idle extra aggregate costs CPU and risk). | gap <= build time, then fade-in |
| **Sample-rate change** (any member) | Property listener on `kAudioDevicePropertyNominalSampleRate` for every member and the tap-source device (all devices, not just BT, fixing the #463 class [R]) -> debounce 150 ms -> swap at new rate: all processors reconstructed at new rate, AU chains re-instantiated at new format (cloned state), EQ coefficients recomputed. | crossfade (rate flips are inherently glitchy at the HAL) |
| **IO buffer size change** (another app sets 64..1024) | RT handles any `frameCount`: chunking by `maxFrames`; AU chunk = AU `maximumFramesToRender` (allocated 1024 minimum). No swap. A size above the allocated AU max only costs more render calls per cycle. | none |
| **BT A2DP <-> SCO** | BT sub-device rate/stream-format listener -> debounce 300 ms (A2DP->SCO flips often fire several notifications) -> swap. In SCO the device is 16 kHz mono: lane keeps working at the bus rate via HAL SRC; warn in UI. Existing BT handlers (`handleBTDeviceSampleRateChanged`, `BTCallModeTransitionTests`) are reused as the trigger source [C]. | crossfade, 300 ms BT warm-up |
| **System sleep/wake, coreaudiod restart** | `kAudioHardwarePropertyServiceRestarted` and "no heartbeat" -> teardown all gens, rebuild bus from scratch (no old gen to cross-fade) | gap = rebuild |
| **Performance mode on** | `BusCoordinator.enterPerformance()`: fade all buses out over 10 ms, then destroy taps+aggregates (raw returns). Resume = fresh builds with warm-up. | click-free out, raw in |
| **App quit / crash of BetterTune** | section 12 | audio returns |

### 9.2 Prewarm

FineTune's tap prewarm (PR #409, 300 ms for BT) [R] becomes structural: the catch-all and the whole slot pool exist from the moment the bus is built, so "prewarm" is a property of the generation, and AU chains are instantiated and prime-rendered on the builder queue before attaching.

---

## 10. Audio Unit hosting

### 10.1 Instantiation

- Catalog: `AudioComponentFindNext` over `kAudioUnitType_Effect` (`aufx`) and Music Effect (`aumf`). Both AUv2 and AUv3 appear; v3 is distinguished by `kAudioComponentFlag_IsV3AudioUnit`. Filter out components that need MIDI input, and instruments (`aumu`).
- Instance creation: `AUAudioUnit.instantiate(with: desc, options: opts) { au, err in ... }` on the builder queue (async API; never blocks main). Options:
  - Built-in Apple AUs and AUv2 the user trusts -> `.loadInProcess`.
  - AUv3 extensions -> `.loadOutOfProcess` by default (the extension runs in its own process anyway); a per-plugin override to in-process exists for AUv3 that allow it.
  - AUv2 third-party -> in-process by default (out-of-process v2 bridging via `.loadOutOfProcess` exists but is rarely better).
- Format: Float32, non-interleaved, 2 channels, bus sample rate. `auAudioUnit.inputBusses[0].setFormat(fmt)` and output bus too, then `maximumFramesToRender = 1024` (>= any expected IO size; larger buffers use chunking, section 9.1), `allocateRenderResources()`. Any format/rate change => a new instance (section 10.6).
- Prime: before attaching to a generation, call `renderBlock` ~8 times on the builder queue with silence at the real cycle size to force lazy allocations.
- `isRenderingOffline = false`, `contextName = "BetterTune <bus>"`, host callbacks: `musicalContextBlock = nil`, `transportStateBlock = nil`, `scheduleParameterBlock` is only used for parameter automation by presets (not needed).

### 10.2 Render on the audio thread

```swift
// Non-RT, builder queue, at instantiation:
let block = au.renderBlock                  // AURenderBlock (ObjC block); retained once by the host object
let inABL  = allocate AudioBufferList with 2 non-interleaved buffers (pointers into host-owned planar buffers)
let outABL = same, separate buffers (ping-pong), or mData = nil to let the AU return its own
let pull   = AURenderPullInputBlock created once (captures only an Unmanaged context pointer: the planar input buffers)

// RT (inside the IOProc), per chunk of n <= maxFrames:
var flags = AudioUnitRenderActionFlags(); var ts = timestamp (monotonic mSampleTime, +n per chunk)
let status = block(&flags, &ts, n, 0, outABL, pull)    // pull copies mix -> the ABL the AU hands us
```

RT-safety details that matter:
- `AURenderBlock` and `AURenderPullInputBlock` are Objective-C blocks. Reading `au.renderBlock` is an ObjC message and Swift would also retain/release the block each time it loads it from a stored property. So add a **small C/Obj-C shim** (`AURenderShim.h/.c`) that stores `AURenderBlock` in a plain C struct (`__unsafe_unretained` call) and exposes `bt_au_render(ctx, n, ts, ...)` as a function pointer. The Swift RT code never touches the block object. A tiny mixed-language target is acceptable (the project already mixes concerns across languages [project preference]).
- The pull block must not allocate or lock: it copies from the pre-sized planar scratch.
- Conversions interleaved <-> planar use `vDSP_ctoz`-style loops on preallocated buffers, once per chain (consecutive AUs stay planar).
- Return codes: `kAudioUnitErr_*` or any non-zero status increments `renderErrors` (atomic); 3 consecutive errors -> chain flips to bypass and an RT event is posted.
- Bypass is done by us (dry/wet crossfade 5 ms with a latency-matched dry path), not via the AU's own `shouldBypassEffect`, which is not guaranteed click-free and not latency matched.
- Tail: after input goes idle, keep rendering silence for `tailTime` (read at instantiation and on change; cap 10 s) then skip. This is what `tailSamplesRemaining` in 9.1 refers to.
- Overrun metering: `mach_absolute_time()` before/after each AU; a per-instance `Atomic<UInt64>` max-duration and `Atomic<UInt32>` consecutive overrun counter (render > 70% of cycle budget for 8 consecutive cycles) -> auto-bypass.

### 10.3 Latency reporting and alignment

- Read `au.latency` (seconds) at instantiation, plus KVO (`observe(\.latency)`) on the main actor. Convert to frames `ceil(latency * rate)`.
- Chain latency per location = sum over enabled, non-bypassed AUs. Bypass dry path is delayed by the same number of frames so a bypass crossfade has no comb filter and so the effective latency does not step when toggling. Consequence: while an AU is merely **bypassed by the user**, its latency stays in the budget (so lanes do not re-align every click); "removed" or "disabled in the chain list" removes it and triggers re-alignment with a 20 ms delay-line crossfade.
- Master-chain latency: shown as "Mix bus latency +X ms", no relative alignment effect. Device-chain latency: `c_l` as in 8.2 and shown on the lane row.
- Latency changes at runtime (plugin oversampling toggle): main-side KVO -> recompute `E_l`, `c_l` -> `LaneProcessor.apply` (delay target is already click-free).

### 10.4 In-process vs out-of-process, crashes, timeouts

Three modes per chain, policy-selected:

| Mode | Where it runs | Latency | Failure of plugin |
|---|---|---|---|
| **Inline in-process** (built-ins, trusted AUv2/v3) | inside the IOProc | 0 | a crash kills BetterTune: the OS returns raw audio (`mutedWhenTapped`), relaunch quarantines the plugin (below) |
| **Inline out-of-process** (AUv3 extension, `.loadOutOfProcess`) | IOProc calls the render block; Apple's host proxy forwards to the extension process | 0 + XPC hop | crash of the extension: render returns an error; chain auto-bypassed; BetterTune survives. A **hang** blocks the IOProc until the proxy gives up, which can stall the whole bus |
| **Decoupled** (out-of-process, user-visible "Safe mode") | an AU worker thread renders chain input from a SPSC ring and returns output one cycle later | + 1 cycle | worker can hang without stalling the IOProc; IOProc sees "no new block", plays the dry path, flags bypass after 3 misses |

Default policy: out-of-process AUv3 on the **app** and **device** chains runs Decoupled only if the user enabled "Safe mode"; otherwise Inline OOP. Master chain defaults to Inline in-process for built-ins and Inline OOP for third-party. Reasoning: one cycle at 128 frames is 2-3 ms, which users accept for safety, but not as a silent default. E12 decides whether OOP inline is acceptable at 128 frames.

Timeout/crash handling (all modes):
1. RT sets `inRenderSince` (host time) before each AU call and clears after. The 10 Hz watchdog on the main queue flags a hang when `now - inRenderSince > 50 ms` on an inline chain; for Decoupled chains when the worker has produced nothing for 5 cycles.
2. On flag: `bypass = true` via atomic, RT event, UI badge on the chain ("plugin X stopped responding"), plugin instance moved to a "quarantine" list; destroying it happens on the builder queue after a 5 s grace (never from RT).
3. Inline hang (stuck IOProc): escalation after 2 s with no bus heartbeat: destroy the generation from the builder queue (`AudioDeviceDestroyIOProcID` may block until the callback returns; so the builder queue uses a bounded wait of 1 s, then the generation is abandoned and the process continues with the next gen without that plugin. If the HAL call truly never returns, the main watchdog's last resort is to relaunch BetterTune via `NSWorkspace`/a tiny relauncher with `--safe-mode` (all AUs disabled)). This is the one case where inline-OOP can take the bus down briefly; it is why Safe mode exists.
4. **Crash quarantine file**: before the first render of any third-party instance the host writes `{componentID, mode}` to `~/Library/Application Support/BetterTune/au-inflight.json` (builder queue), removing it after 3 s of clean rendering. A launch that finds a stale entry marks that component `quarantined` (disabled until the user re-enables it) and shows a notification.
5. A plugin that returns NaN/inf: RT sanitiser at the chain boundary (one `vDSP` pass: if the peak is not finite, replace with dry and count; 3 hits -> bypass). Costs ~0.3 us per 128 frames.

### 10.5 State persistence

- `EffectDescriptor` (Codable): `componentDescription (type, subtype, manufacturer)`, `displayName`, `mode (inProcess|outOfProcess|decoupled)`, `isBypassed`, `fullStateData: Data` (binary plist via `PropertyListSerialization` of `au.fullState`), `presetName?`, `version` from `AudioComponentCopyVersion`.
- `EffectChainSettings` per location: `[EffectDescriptor]` keyed by `app.persistenceIdentifier`, `deviceUID`, and `"master"`. Stored in `SettingsManager` with schema version bump (migration: absent key = empty chain).
- Capture: on main, debounced 500 ms after `parameterTree` change callbacks (`tokenByAddingParameterObserver`) or `allParameterValues` KVO, plus on window close, on quit, and on every rebuild. `fullState` is read on the main actor (ObjC call on the instance of record). For OOP instances the call is a synchronous XPC; wrap it in a 2 s timeout on the builder queue.
- Restore: instantiate -> assign `fullState` -> `allocateRenderResources()` (the order matters: some AUs need the format before state).
- Missing plugin on restore: keep the descriptor with `isMissing = true`, chain passes audio through and UI shows a placeholder; its latency counts as 0.

### 10.6 Duplicating instances when a path is rebuilt

- The persistent identity is the `EffectSlot` model object (main actor): `{descriptor, instanceOfRecord: AUAudioUnit?}`. RT instances are *copies of the descriptor*, not shared objects.
- Rebuild flow (generation swap): for each slot in each chain location, builder queue instantiates a **clone** with `fullState` copied from the instance of record, primes it, hands it to the new `BusRT`. During warm-up the clone processes live audio, so reverb tails and compressor envelopes are in state. After the swap the clone becomes the instance of record and the old one is released after the epoch grace. Parameter edits during the overlap are applied to both instances (`ParameterBroadcaster`).
- Same-format rebuilds (e.g. only the device set changed) can re-use the instance of record instead of cloning only if the old gen has fully faded out, which defeats make-before-break. So always clone; the cost is one extra instantiation per rebuild, paid on the builder queue. Plugins with large sample sets get an "expensive instantiation" flag from the measured instantiate time (> 400 ms); for these, rebuilds that do not change the format use the *rendezvous* path: warm-up is skipped and the instance moves to the new gen at the moment its crossfade starts, accepting one buffer of dry audio on that chain.
- Instances are per (bus, location, owner): a master EQ or AU chain is instantiated once per bus. With two buses (system + ad-hoc) each has its own master instance. This is the correct semantic for stateful effects (a compressor sees that bus's mix).

### 10.7 Plugin UI windows

- `au.requestViewController { vc in ... }` on the main actor of the **instance of record**. Hosted in an `NSWindow` (utility style, floating above the menu bar popup, restorable frame stored per `EffectSlot.id`). For AUv2 without a v3 view, use the AUv2 Cocoa view (`kAudioUnitProperty_CocoaUI`) via `AUGenericView` fallback.
- UI belongs to the instance of record only; the RT clone receives parameter changes through `parameterTree` (the instance of record is itself the RT instance in steady state; during overlap, 10.6 broadcasts).
- After a swap the window is re-bound: close the old view controller, request a new one from the new instance of record, restore the frame, within the same runloop turn (E18 measures flicker). AUv3 OOP view controllers live in the extension process; a crashed extension closes the window and shows the quarantine badge.
- Windows are not shown while the bus is in performance mode; closing the popup does not close plugin windows.

---

## 11. Safety rules for the guitar/DAW path (hard requirements)

1. **No unscoped tap.** Every `CATapDescription` created by the bus code has `deviceUID` + `stream`. `ProcessTapController`'s stereo-mixdown fallback is not used in the bus path; if a device-scoped tap cannot be created the process stays untapped (direct) and the UI shows "not processed".
2. **Exclusive tap exists only on the system bus**, scoped to the macOS default output's stream; every ad-hoc bus uses include taps only. A planner assertion fails the build of any plan with `exclusive && !isSystemBus`.
3. **Direct list is law:** DAW/amp-sim bundle IDs, input-running processes (PS-4) and the performance-mode list are put in every exclusive tap's exclusion list **before** the tap is created (`initExcludingProcesses:` receives them) and re-applied by `kAudioTapPropertyDescription` writes as the set changes. Live changes: `AudioProcessMonitor` already observes `kAudioProcessPropertyIsRunningInput`; a process starting input is excluded and its slot parked within 100 ms.
4. **If the system output is the interface** (user plays through the UMC202HD as default output) the system bus would capture the DAW if it was not recognised as direct. Mitigation: the DAW defaults are in the exclusion list, plus a "capture only apps I list" mode (system bus without catch-all; slots only). Documented as a user choice.
5. **No writes to non-member devices:** `HALDriver` only exposes write operations parameterised by a `BusPlan`'s member set; a runtime assertion in the real driver refuses `AudioObjectSetPropertyData` for a device not in the plan (sample rate, buffer size, hog mode, input streams). Reads (`kAudioDevicePropertyDeviceIsRunningSomewhere`, latency) are allowed.
6. **No hardware input powering:** stream usage flags disable all non-tap input streams before `AudioDeviceStart`; the builder verifies via `kAudioDevicePropertyDeviceIsRunningSomewhere` for the input scope of each member right after start in debug builds (E3).
7. **Buffer-size policy unchanged:** no buffer request if the bus includes a USB/Thunderbolt audio interface [R: spec 15].

---

## 12. Failure handling and crash safety

Failure ladder per bus (state `busHealth`):

```
L0 healthy
L1 poke: re-set tap description (same value) -> 3 s observe            (cheap, reverses some stuck-tap cases) [?E16]
L2 generation swap (same plan)                                          (recovers from HAL-side corruption)
L3 swap to a reduced plan (drop the failing member/AU/slot class)
L4 legacy per-app engine for apps of this bus (existing ProcessTapController) -- kept behind a flag during rollout
L5 direct: no taps; raw audio; user notification
```

Triggers and thresholds:
- **Bus heartbeat**: `lastRenderHostTime` not advancing for 3 s while the hardware device is running -> L2.
- **Dead tap detection** [R: Apple forum 825780, zeros for up to 16 min on M2 + macOS 26.5 beta]: for a strip, input exactly 0 for 3 s while some process claimed to it reports `IsRunningOutput == true` and `kAudioProcessPropertyDevices` includes the tap-source device -> L1 for that tap; if still zero after 3 s -> L2; cooldown 20 s [C parity]. For the catch-all: any unclaimed process with the same condition.
- Per-slot `claimFade` timeouts: description write returns an error or the strip shows no input within 500 ms of promotion -> retry once; then give up and leave the app in the catch-all (never unmuted raw).
- Generation build failures: retry with exponential backoff (0.5, 2, 8 s), then L3/L4.
- Output underrun: IOProc cycle time (host-time delta between callbacks) > 1.5 T -> counter; 10 in a minute -> UI "overloaded", optionally auto-bypass the most expensive AU chain (highest recorded render time) first.

Crash safety:
- Normal exit: fade 10 ms, destroy IOProcs, aggregates, taps (CrashGuard untrack), exit.
- Crash with signal: `CrashGuard` handler destroys tracked aggregates (async-signal-safe path unchanged) and also taps (`AudioHardwareDestroyProcessTap` is Mach IPC like the aggregate call); extend the fixed slot array to 128 entries (4 buses x (1 aggregate + K+1 taps) x 2 gens fits) and add a `kind` tag.
- SIGKILL/power loss of the app: coreaudiod ends IO when the client dies; `mutedWhenTapped` taps stop being "read", so raw audio returns [H]. Orphan aggregates/taps may remain (private objects usually vanish with the client; FineTune saw cases where they did not [R]). At launch `OrphanedTapCleanup` runs a pid-aware sweep: name/uid pattern `BetterTune-bus-<pid>-...` -> destroy if `kill(pid, 0) != 0` (owner dead) and keep those of live instances (fixes the second-instance problem in the current prefix-only sweep [C]).
- Optional hardening: a 150-line `bettertune-guardian` LaunchAgent that waits on the app PID (`kqueue EVFILT_PROC NOTE_EXIT`) and runs the same sweep immediately on death, so a `kill -9` is repaired in < 1 s instead of at next launch. E9 decides whether it is needed.
- E9 must also confirm that a **stalled** (not dead) IOProc leaves the processes muted (silence, not raw). A SIGSTOPped or deadlocked app is the worst case for `mutedWhenTapped`; the watchdog above is the only defence, and the relauncher from 10.4 is the last resort.

---

## 13. Migration plan from the current code

Principles: add, switch, delete. The legacy engine stays until the bus has soaked; a settings flag `engine.useMixBus` (default off, then on, then removed) selects per-launch. The UI/engine-facing API stays (`ProcessTapControlling`), so UI code changes are minimal.

### 13.1 New files (all under `FineTune/Audio/`)

```
Bus/BusKey.swift                 BusKey, BusRole, BusPlan (pure)
Bus/ClaimPlanner.swift           ClaimPlanner.plan(...), Claim enum (pure)
Bus/ClaimRegistry.swift          main-side state + invariants (single owner per process)
Bus/BusCoordinator.swift         @MainActor: buses by key, swap orchestration, ladder, health
Bus/BusController.swift          one bus: live/next generation, broadcast, retire
Bus/BusGeneration.swift          owns HAL handles + BusRT, build/teardown on builder queue
Bus/HALDriver.swift              protocol (create/destroy tap/aggregate, set tap description, IOProc, listeners); CoreAudioHAL + FakeHAL
Bus/BusAggregateBuilder.swift    description dictionaries, stream usage flags, pure
Bus/BusRT.swift                  the IOProc render function and RT state
Bus/StripRT.swift                per-source processing (ramp, EQ, chain, balance, leveler)
Bus/MixMath.swift                sum, cancellation, fades (pure, vectorised, unit-tested)
Bus/GenerationFader.swift        warm-up/crossfade state machine (reuses CrossfadeState curves)
Bus/ParamMailbox.swift           SPSC ring; RTEventRing
Bus/RetireList.swift             epoch-based reclamation
Bus/BusHealthMonitor.swift       heartbeat/dead tap/underrun detection, ladder policy
AU/EffectDescriptor.swift        Codable models, EffectChainSettings
AU/AUCatalog.swift               AudioComponent discovery and filtering
AU/AUHost.swift                  instantiate/prime/clone, fullState, latency KVO
AU/AUChainRT.swift               RT chain runner (planar buffers, bypass crossfade, tail, overrun)
AU/AURenderShim.h + .c           C shim for block invocation
AU/AUWatchdog.swift              hang/overrun detection, quarantine file
AU/AUWindowController.swift      plugin UI windows
```

### 13.2 Changed files

| File | Change |
|---|---|
| `Audio/Engine/AudioEngine.swift` (2683 lines) | routing entry points (`setDevice`, `updateTapForCurrentMode`, `ensureTapExists`, `ensureTapWithDevices`, `routeFollowsDefaultApps`, `recreateTap`, device connect/disconnect, `handleBTDeviceSampleRateChanged`, group activation) delegate to `BusCoordinator` when `useMixBus`; per-app setters (`setVolume`, `setBoost`, `toggleMute`, `setEQSettings`) write to a `ParamStore` which fans out via mailbox. `laneSettingsMap` becomes `ParamStore.laneSettings(for:bus:)` (logic kept) |
| `Audio/Engine/ProcessTapControlling.swift` | stays; implemented by a new `BusAppHandle` (volume/mute/EQ/meter/level) so `AppRowView` etc. do not change |
| `Audio/Engine/TapResources.swift` | reused for HAL handle bundles |
| `Audio/Engine/CrashGuard.swift` | 128 slots, kind tag, also taps |
| `Audio/Engine/OrphanedTapCleanup.swift` | pid-aware sweep, new name pattern |
| `Audio/Engine/CrossfadeState.swift` | curves reused by `GenerationFader`; per-app secondary logic unused by bus |
| `Audio/Lanes/LaneProcessor.swift` | add `setCompensation(frames:)` and the AU chain hook between AutoEQ and loudness; `LaneSet` is built per `BusGeneration` and gets `maxDelayMs` derived from compensation; remove the shared `source` pointer in favour of the bus `mix` |
| `Audio/Lanes/LaneLayout.swift` | unchanged |
| `Audio/Monitors/AudioProcessMonitor.swift` | expose `devices(for:)`, `isRunningOutput`, `isRunningInput` to the planner; keep the system-daemon filter lists; add allow list for system-sound daemons |
| `Models/OutputGroup.swift`, `LaneSettings` | add `balance`, `chainID`; unchanged semantics |
| `Services/SettingsManager` (or equivalent) | persist `EffectChainSettings`, schema bump, `engine.useMixBus` |
| `FineTuneTests/AggregatePlanTests.swift` | rewritten for `BusAggregateBuilder` |

### 13.3 Kept as is
`EQProcessor`, `BiquadProcessor`, `AutoEQProcessor`, `LoudnessCompensator`, `LoudnessEqualizer`, `SoftLimiter`, `GainComputer/GainSmoother`, device monitors, `DeviceVolumeMonitor`, `OutputGroup`, `LaneLayout`.

### 13.4 Removed only after the soak (phase 4)
`ProcessTapController`'s `processMappedBuffers`, `processLaneBuffers`, secondary-tap machinery, `OutputGate`/`advanceOutputGate`, per-app aggregates, `CrossfadeOrchestrator`'s per-app logic, the mixdown tap fallback. The output gate's only legitimate remnant (a 5 ms fade-in on the first buffer of a new generation, spec PS-6) is the `GenerationFader`.

### 13.5 Phases
1. HAL abstraction + FakeHAL + pure planner/registry + `MixMath` with tests (no behaviour change).
2. System bus with catch-all only, no slots (equivalent to a global tap) behind the flag; existing group lanes on top. Validate E4, E5, E7, E9.
3. Slot pool + handover + ad-hoc buses + per-app strips (E1, E2, E6, E8).
4. AU host: master chain first, then device, then app (E12, E13, E18).
5. Remove legacy.

---

## 14. Test plan (no hardware required unless stated)

### 14.1 Pure logic (unit, fast)
- **ClaimPlanner property tests** (swift-testing with generated inputs): for random sets of processes/routes/direct lists/devices: (1) every process has exactly one owner; (2) a process whose `playsOnDevices` contains no bus tap-source device is never in any tap description; (3) no `exclusive` description outside the system bus; (4) every direct/input-running process is in every exclusive exclusion list; (5) BetterTune's own pid is always excluded; (6) idempotence.
- **BusAggregateBuilder**: dictionary equality for single device, group of 2-3, BT clock, interface member (no buffer request), clock-domain follower flags; stream usage flags for `(inputCount, tapCount)` combos incl. zero hardware inputs and mismatch.
- **Lane alignment math**: `E_l`, `c_l`, clamping to ring capacity, rate changes, bypass-latency retention rules.
- **ParamMailbox / RTEventRing**: SPSC under TSan (two threads, 10^7 ops), full-ring policy, ordering.
- **RetireList**: no object freed before `retiredAt + 2`; stress with a fake RT clock.
- **GenerationFader**: states warm-up -> crossfade -> done; power sum of `sin^2 + cos^2 == 1` within 1e-6; fade completes in exactly N frames across arbitrary chunking.

### 14.2 RT render harness (drive `BusRT.render` directly with synthetic `AudioBufferList`s)
- **Zero extra latency**: unit impulse into slot 0 appears at output frame 0 (+ lane delay only).
- **Sum correctness**: N sine strips with gains -> output equals reference mixer within 1e-6.
- **Continuity under churn**: continuous 1 kHz in the catch-all; promote to slot mid-stream (with the synthetic overlap, with and without cancellation); max |sample step| bounded and spectral spikes below -80 dBc.
- **Handover cancellation**: C = other + S exactly -> residual < -120 dB; with 1-sample misalignment -> reports residual level (so the experiment threshold is known).
- **Lane alignment with a fake AU of latency L** (`FakeEffect: EffectRenderable`): two lanes, one with the fake: impulse arrives at the same output frame on both lanes after compensation, within 1 sample, across rate changes and during bypass toggles (no step).
- **Generation swap** (two `BusRT`s in one test): warm-up pre-fills the delay ring; crossfade of identical content yields amplitude within 0.1 dB of the single-gen reference; with a 50 ms lane delay there is no hole after the swap (compare to a never-swapped reference).
- **No allocation on the RT path**: install a `malloc_logger` hook (or interpose `malloc`) set only on the test's RT thread; render 10^5 cycles with randomised commands and AU chains of built-ins; assert 0 allocations, 0 `os_unfair_lock`s (via symbol interposition count), 0 `objc_msgSend` from the render function (checked by running under `DYLD_INSERT_LIBRARIES` counter in CI, or by a static `nm` check of the `BusRT` object for ObjC symbols).
- **Random command fuzz** vs a single-threaded reference model: random assign/release/gain/chain/lane-table commands with a seed; invariant checks (no NaN/inf, bounded output, no crash).
- **Chunking**: callbacks of 1, 64, 127, 512, 4096, 5000 frames produce identical output to one big block.

### 14.3 Coordinator state machine with `FakeHAL`
`FakeHAL` records every call (create tap, set description, create aggregate, create IOProc, set stream usage, start/stop, destroy, property writes) and can inject failures (tap creation error, aggregate not ready, description write error, device disappears, rate change event). Tests assert on call sequences:
- App appears/disappears 1000x (churn): zero aggregate/IOProc creations after the bus is live; description writes <= expected; rate limit honoured.
- Re-route app: B_x built before the app moves (make-before-break order in the log).
- Group member added/removed/clock disconnect, rate change, BT SCO flip with multiple notifications: exactly one swap after debounce; old gen destroyed after new gen's fade completes; failure in S0 leaves old gen untouched.
- Performance mode, resume, sleep/wake (service restart), `useMixBus` flag flip.
- Ladder: failures at each level lead to the next level; cooldown honoured.
- **Write guard**: any property write to a device outside `BusPlan.members` throws in `CoreAudioHAL` (tested by calling the guard directly).
- Crash cleanup: pid-aware sweep with a fake device list containing aggregates from a live and dead pid.

### 14.4 AU host (headless; uses Apple's built-in AUs which need no hardware)
- Instantiate `AUGraphicEQ` (`aufx greq appl`), `AUDynamicsProcessor` (`dcmp`), `AUPeakLimiter` (`lmtr`, reports lookahead latency), `AUDelay` (`dely`), `AUMatrixReverb` (`mrev`; long tail), `AUNBandEQ`. Test: render offline through `AUChainRT` with a tone; `fullState` round trip -> identical output; format/rate change -> new instance path; `latency` KVO -> recompute; tail flush (reverb) after input stops; NaN sanitiser; error-status -> bypass.
- **Test AUv3** (`AUAudioUnit` subclass registered with `registerSubclass` inside the test bundle) with configurable latency, a mode that sleeps 100 ms in render (watchdog), a mode that returns an error, a mode that outputs NaN, and one that crashes via `abort()` when run out-of-process (needs a helper extension target; marked as integration test).
- Bypass crossfade is latency matched: impulse through bypass on/off has no comb (measure with a 10 ms delay AU).
- Quarantine file state machine.

### 14.5 Non-functional
- Swift 6 strict concurrency build with warnings as errors on the new modules; TSan run of 14.1/14.2/14.3.
- Instruments "Time Profiler" budget test (xctest metric, not hard assertion): 8 strips x EQ + master EQ + 3 lanes at 128 frames < 10% of one core on M2 (baseline from the existing `ProcessingPipelineTests`).

---

## 15. Hardware experiments still needed

Ordered so that the early ones can kill the design cheaply. Equipment: only the built-in speakers is enough for E0-E9, E14-E16. Later: headphone jack device (E11), USB interface (E3b, E7b, E9b), Bluetooth (E10).

**Observation rig (E0).** A "probe": a separate tiny test app that records an *unmuted* device-scoped tap of **all** processes (including BetterTune) on the default output stream. The probe sees exactly what the HAL mixes towards the hardware: our processed signal, plus any raw leak or doubling. A test-tone generator process emits impulses/sine with host-time stamps. This gives us latency numbers, leak detection and handover quality without a microphone [?: relies on an unmuted all-process tap seeing BetterTune's own output; if not, use a second muted-when-tapped-free route: loop the output through BlackHole or measure acoustically].

| ID | Question | Method | Pass criterion | If it fails |
|---|---|---|---|---|
| E0 | Does the probe rig see processed output and raw leaks? | tone app -> bus on/off; probe tap | processed signal visible, raw absent when bus on | acoustic loop with built-in mic / BlackHole |
| E1 | Can `kAudioTapPropertyDescription` be rewritten live without IO restart or audible glitch? how long until effective? | IOProc counts cycles; write description; probe + cycle counter | no cycle gap, effective <= 2 cycles, probe shows <= 3 cycles of overlap, no drop | **Fallback F1**: pool slots bound by generation swap with a 250 ms debounce (apps without slot stay in the catch-all, which is fully functional); the catch-all + generation swap alone is already a valid product |
| E2 | Valid parked description? `processes=[]`, bogus `bundleIDs`, and ghost-helper candidates | create tap with each; start IO | tap creates, no capture, no mute of any process | helper `btparking` (always works) |
| E3 | How many sub-taps (K+1 = 9, 17) in one aggregate; input buffer order and `mNumberChannels`; CPU; hardware inputs not started (3b: with UMC202HD as member: `DeviceIsRunningSomewhere` on input scope and macOS mic indicator) | build aggregate with 1/9/17 taps; log AudioBufferList; Activity Monitor; Audio MIDI Setup | all taps arrive as trailing buffers in tap-list order; no input device running | lower K; stream-usage fallback |
| E4 | Exclusive device-scoped tap: captures system sounds/notifications, later-launched processes (browser helpers), respects live exclusion edits; process object appears before first audio? | play `afplay`, notification, new Chrome tab; time of process object vs first nonzero tap sample | all captured; excluded process never captured; object appears >= 5 ms before audio in > 95% | promotion handover handles the rest (more overlap) |
| E5 | Sample alignment of slot vs catch-all (cross-correlation lag = 0) with drift off; same for ad-hoc bus drift on (latency of resampler) | same process in S and C taps, white noise | lag 0, residual of C-S < -90 dB; ad-hoc resampler adds <= 1 cycle | accept overlap without cancellation; ad-hoc buses use clock = source device (E5b) |
| E6 | Two taps on one process: both muted? both full gain? (also across two generations) | tone through both taps | both copies equal to source, raw muted | handover = under-capture variant (exclude first), measure leak |
| E7 | End-to-end latency, bus vs today vs none at 64/128/256/512 and 44.1/48 | impulse timestamp -> probe (E0); repeat with per-app engine and with bus-off baseline. E7b: UMC202HD loopback with AmpliTube/DAW path before and after BetterTune running (must be identical +-0.1 ms, buffer size unchanged) | bus = today's value (+-0.2 ms); DAW path unchanged | investigate sample-phase of aggregate |
| E8 | Generation swap quality: two aggregates on one device, equal-power crossfade, warm-up with 0/23/200 ms lane delay | probe records during swap; compare to reference | no discontinuity above -70 dBc; no hole after swap; <= 0.2 dB level bump | longer overlap; swap via sub-device list rewrite (E17) |
| E9 | What happens on kill -9, SIGSTOP of the app (stalled IOProc), `coreaudiod` restart, sleep/wake | each case with a playing app | raw returns on kill; document stalled behaviour (silence vs raw); orphans cleaned | guardian agent; relauncher |
| E10 | BT A2DP <-> SCO (start a call): notifications and timing, sub-device format events, rebuild success | AirPods or other BT headset | one swap, no stuck bus, recovery < 1 s after SCO ends | satellite BT lane |
| E11 | Jack device: separate Core Audio device from speakers? simultaneous output? `ClockDomain` equal? does HAL latency compensation align jack and speakers (residual delay)? | probe each lane; ClockDomain read | alignment error < 1 ms or measurable constant | per-device calibration offset UI |
| E12 | OOP AU render cost and jitter at 128 frames; `.loadOutOfProcess` for AUv2; behaviour when the extension is SIGSTOPped | test AUv3 extension; measure per-call time distribution; `kill -STOP` | p99.9 < 30% of cycle; hang detected < 100 ms and IOProc recovers | default to Decoupled for OOP |
| E13 | AU `latency` KVO fires on mode change? tailTime accuracy | built-in limiter with look-ahead change; reverb | notification observed; alignment updates click-free | poll latency at 4 Hz |
| E14 | CPU/wakeups: 8 slots + master chain + 3 lanes at 128 frames | Instruments + `powermetrics` | < 10% of one core; no extra wakeups vs 1 IOProc | reduce K, skip idle strips earlier |
| E15 | `TapAutoStart=false`: does IO start and the first audio get captured? is `AudioDeviceStart` blocking with true? | start bus on silent system, then play | starts immediately, first buffer captured | use true with builder-queue start |
| E16 | Dead-tap signature (macOS 26.5 zero input bug): does `IsRunningOutput` + zero input false-positive during pauses? does poke (L1) fix it? | reproduce on this Mac if possible; long idle/playing cycles | false-positive rate ~0, L1 effective or not (decides the ladder) | skip L1 |
| E17 | Rewrite aggregate sub-device list / tap list live: how long is the gap, is raw audio leaked? (potential optimisation for membership change instead of a swap) | probe | gap < 20 ms and no raw leak | keep generation swap only |
| E18 | Plugin window rebind flicker after swap; AUv3 view controller lifetime | built-in views + one third-party | < 100 ms flicker, no crash | per-plugin "keep instance across swaps" opt-in |

Items to watch separately because they depend on the OS build: tap-related behaviours were reported broken on specific macOS 26 betas [R]; this Mac runs macOS 27.2, so every E-result is tagged with `sw_vers` and re-run on OS updates (store results in `docs/research/mixbus-experiments.md`).

---

## 16. Risks and honest weaknesses

1. **Three undocumented behaviours** (live description rewrite, parked slot, two taps on one process). Each has a fallback (section 15), but F1 turns slot assignment from a ~ms write into a ~250 ms-debounced swap, so per-app control of a freshly started app is delayed (still never raw, thanks to the catch-all).
2. **Catch-all over-capture:** exclusive tap includes any unknown process playing to the system device (a DAW not on the direct list). Mitigated by defaults + auto-direct on input + "listed apps only" mode, but a user who plays guitar through the **default output** device without declaring it direct will get one cycle of latency. This is the price of the zero-gap property; a per-app engine has the same exposure today (it taps all audible apps by default [R]).
3. **A stalled IOProc mutes everything on that device** (mutedWhenTapped). The only defence is the watchdog and relauncher; inline out-of-process AUs make this more likely, which is why Safe mode exists.
4. **Single IOProc per bus = single fault domain:** a slow AU in one app strip can glitch all apps on that bus. Mitigation: overrun-based auto-bypass, instance-count limits, per-bus CPU budget display.
5. **Master AU per bus duplication** on ad-hoc buses (CPU x buses; stateful effect state separate per bus). Documented behaviour.
6. **Warm-up latency for swaps with big delays (up to ~1.2 s)** means a device reconnect with a 1 s lane delay takes that long to become audible on that lane; other lanes are unaffected. Acceptable; can be cut by transplanting the ring (not planned).
7. **Complexity:** ~3-4 k new lines in `Bus/` and `AU/`. The phases in 13.5 are ordered so each is shippable behind the flag.

---

## 17. Why this and not the alternatives (specifics)

- **vs P (ring bus):** P's best property (app start/stop is a non-event) is obtained here by static composition + slot rewrites; P's price (>= 1 extra cycle, N IOProcs, N-clock drift) is avoided. 2 cycles at 128/44.1 is 5.8 ms, at 512/44.1 23 ms, more than doubling the per-device latency users already complain about [R: #98, #359].
- **vs S (naive sub-tap bus):** recomposing the tap list per app start leaks `mutedWhenTapped` audio during reconfiguration and restarts IO; with browser tabs and notifications this would happen several times a minute. The catch-all removes the dependence on timely slot creation entirely.
- **vs a pure global tap with no per-app strips:** simplest and most robust, but it cannot do per-app volume/EQ/AU/meters; the Slotted Bus degrades to exactly this when no slot is used, so it is also the safest first phase (13.5 phase 2).
- **vs a virtual driver:** excluded by spec (admin install, mute-on-death).
- **vs wiring AU chains into AVAudioEngine:** `AVAudioEngine` would own its own IO thread and graph mutation locks; hosting `AUAudioUnit.renderBlock` directly inside the IOProc keeps the single-callback, zero-latency property and one RT thread to reason about.

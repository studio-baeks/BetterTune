# BetterTune Mix Bus, Design 2: Shared Bus Aggregate

Status: design proposal, no repository changes. Date: 2026-11-30. Target: macOS 26+ (this Mac: macOS 27.2.1, MacBook Air M2).
Scope of this angle: ONE aggregate device per output target ("bus"). It contains every app tap for that target as a sub-tap, plus the output sub-devices. A single IOProc reads all tap input buffers, runs the per-app strips, sums them once, then runs the master chain and the per-device lanes.

Evidence tags used throughout:

- [H] read in the SDK headers on this Mac (`CoreAudio.framework/Headers`)
- [M] measured on this Mac on 2026-11-30 with the probes in `probe/` next to this file (raw output in section 16)
- [C] read in BetterTune / FineTune code
- [I] inference, needs an experiment (listed in section 14)
- [W] found on the web (Apple Developer Forums)

Contents

1. Summary and decisions
2. Core Audio facts this design rests on
3. Architecture
4. Bus model, partition invariant, tap taxonomy
5. Audio thread data flow
6. Threading, ownership, lock-free structures
7. Clocking and latency budget
8. Membership changes: how often, and how to make them glitch-free
9. Lifecycle for every event
10. Audio Unit hosting
11. Failure handling and crash safety
12. Migration plan from the current code
13. Test plan without hardware
14. Hardware experiments still needed
15. Rejected alternatives
16. Appendix: probe results

## 1. Summary and decisions

1. Bus = one private non-stacked aggregate per device set. Sub-devices = the bus devices (clock first). Sub-taps = one device-scoped tap per app slot, plus one "rest" tap (everything else going to the bus clock device, minus the apps that have their own slot). One IOProc (queue NULL) renders everything.
2. The DSP lives in a persistent `BusCore` object, separate from the HAL resources (`BusIO` generation = taps + aggregate + IOProc). A rebuild creates a new `BusIO` and a new `BusCore` clone, warms it, and crossfades. The old one is retired afterwards. Steady state has exactly one of each.
3. Changing the tap list of a RUNNING aggregate works but stalls IO for 87 to 110 ms [M]. Tap descriptions are immutable [M]. Therefore membership changes while audio plays use the double-buffered rebuild (make-before-break). In-place `TapList` writes are used only when the whole bus is silent (idle fast path).
4. Two aggregates on the same hardware device do NOT share an IO cycle phase [M] (offsets of 3.4 to 5.8 ms of an 11.6 ms cycle, random per aggregate). A sample-exact "ownership handoff" between generations is therefore impossible. The crossfade is time based (40 ms equal power), as in FineTune today, with a warm-up so the new core is not cold.
5. Added latency of the bus path versus today's per-app path: +0 IO cycles in steady state. Mixing and master/lane DSP run inside the same callback. Today's path costs one aggregate hop (1 cycle by the FineTune maintainer's estimate, 2 cycles by the timestamps measured here [M]); the bus keeps that. Only user-chosen things add latency: plugin-reported latency (compensated across lanes), user delay.
6. Rebuild frequency is driven by process-object birth and death, not by play/pause. A browser tab starting audio does not change the process set for the common browsers [I]. With bundle-ID taps (macOS 26 `bundleIDs` + `processRestoreEnabled`) rebuilds for known apps can drop to near zero [I, experiment E3].
7. Audio Units: AUAudioUnit instances, owned by chains in `BusCore`. Chains exist at three places (app strip, lane/device, master). Render on the IO thread through `renderBlock` with preallocated planar buffers. Out-of-process or untrusted plugins render on a watchdog worker thread with a hard deadline and auto-bypass. Plugin latency is folded into lane alignment (PDC). State is persisted with `fullState`.
8. Crash safety: `mutedWhenTapped` returns audio to hardware when taps are destroyed or the process dies. Added: an in-process watchdog thread independent of the main actor that destroys taps if the IOProc heartbeat stops, `CrashGuard` tracking taps too, orphan cleanup by name prefix.

## 2. Core Audio facts this design rests on

### 2.1 Measured on this Mac (probes in `probe/`)

| # | Fact | Evidence |
|---|---|---|
| M1 | `kAudioAggregateDevicePropertyTapList` (array of tap UUID CFStrings, set on the AGGREGATE, not the tap [W 798941]) is settable while the aggregate is running and IO is started. The same IOProcID keeps being called. `inInputData->mNumberBuffers` changes live (1, 2, 3, 2, 1 seen). `kAudioAggregateDevicePropertySubTapList` is read-only. `FullSubDeviceList`, `Composition`, `MainSubDevice`, `ClockDevice` report settable. | probe `taplist` |
| M2 | Each in-place tap list change stalls the callbacks for 87 to 110 ms (maxGap after change: 110.3, 86.8, 87.0, 92.7 ms against a normal 11.7 ms cycle; 1 to 4 callbacks in the first 60 ms instead of 5). The `AudioObjectSetPropertyData` call itself blocks the caller for 13.6 to 36.2 ms. On a bus that is playing, this is an audible dropout of everything on the bus. | probe `taplist` |
| M3 | A tap's description cannot be changed after creation. `kAudioTapPropertyDescription` reports settable = true, but setting it (changed processes, unchanged description, three encodings) returns `!hog` (560492391, a permissions error), standalone or inside a running aggregate. `kAudioTapPropertyFormat` and `UID` are read-only. Consequence: a tap's process list or exclusion list cannot be edited. A new process for an app means a new tap object. | probes `tapdesc`, `tapdesc2` |
| M4 | Build cost of a bus (global unmuted taps, built-in speaker, 44.1 kHz): N=1: taps 3 ms, aggregate 19 ms, IOProc 23 ms, `AudioDeviceStart` 46 ms, first callback 9 ms after start. N=4: 14 / 39 / 16 / 78 / 15. N=8: 24 / 62 / 18 / 31 / 11. N=16: 102 / 109 / 23 / 90 / 15. Teardown 5 / 13 / 18 / 59 ms. Total creation to first callback: about 100 ms (N=1) to 340 ms (N=16). | probe `build` |
| M5 | Two aggregates on the same hardware device, both running, get callbacks whose phase is arbitrary relative to each other: B minus nearest A callback was +4.26 ms, about -5 ms, about -5.4 ms, +3.36 ms in four runs (once exactly 0). Their `mSampleTime` lattices are unrelated (offsets of 604, 192, -192 frames). Both keep running; both receive tap data. | probe `phase` |
| M6 | In every callback `inOutputTime.mSampleTime - inInputTime.mSampleTime` equals exactly 2 x IO buffer (1024 frames at 512, 512 frames at 256). The tap stream is time-stamped two buffers before the output slot it is written to. | probes `phase`, `buf` |
| M7 | The AGGREGATE's buffer size can be set independently of the hardware device: requested 256 and 128 on the aggregate gave 256 (128 clamped to 256) while `MacBook Speakers` stayed at 512. Built-in speakers here: 44100 Hz, 512 frames, reported output latency 12048 frames, safety offset 0, buffer range 14 to 1024. | probe `buf` |
| M8 | A device-less global unmuted tap and a process mixdown tap can be created and read without any permission prompt from a command line tool run from this terminal (TCC audio capture already granted). Creating three taps and two aggregates concurrently on the same device works. | all probes |
| M9 | Same-cycle tap content of two taps on the same process in two aggregates differs (not bit identical) even when the cycle labels match; with drift compensation off the best-fit lag between the two taps was about 28 frames (modulo the 100-frame period of the test tone, so ambiguous), with drift on about 1 frame. Treat tap timelines of two generations as offset by up to a fraction of a millisecond. A noise-source re-run could not be aligned because lattices differed (M5). | probe `join` |

### 2.2 From headers and docs

- [H] `kAudioAggregateDeviceTapListKey` ("taps"), `kAudioAggregateDeviceTapAutoStartKey` ("tapautostart": `AudioDeviceStart` waits for the first tap that receives audio; requires private). Sub-tap keys: uid, drift, drift quality, extra input/output latency frames. Sub-tap properties `kAudioSubTapPropertyExtraLatency` (Float64 frames, "add to or subtract from the latency compensation"), drift compensation and quality.
- [H] `kAudioAggregateDeviceIsStackedKey` = 0 means sub-devices are fed the same data when stacked; non-stacked exposes one output stream per sub-device stream (basis of lanes, already used by `LaneLayout`).
- [H] `CATapDescription`: `initWithProcesses:andDeviceUID:withStream:` (include list, device stream scoped), `initExcludingProcesses:andDeviceUID:withStream:` (exclude list, device stream scoped), `initStereoGlobalTapButExcludeProcesses:`, `bundleIDs` and `processRestoreEnabled` (macOS 26). `muteBehavior = .mutedWhenTapped`: audio goes to hardware until the tap is read, and is muted only while it is being read. Private taps visible only to the creating process.
- [H] `kAudioDevicePropertyIOProcStreamUsage` selects which input streams the IOProc uses; unused streams give NULL `mData`. Already used to keep hardware inputs off (`disableHardwareInputStreams`).
- [H] `AudioDeviceCreateIOProcIDWithBlock` with a NULL queue invokes the block directly on the HAL IO thread. `kAudioDevicePropertyIOThreadOSWorkgroup` gives the workgroup for helper threads.
- [W] Forum 825780: tap delivering all zeros while audio is audible; only destroying BOTH the tap and the aggregate recovered it. Forum 798941: Apple's sample for modifying `TapList` targets the wrong object (must be the aggregate). Forum 806799: device-stream taps attenuate on multichannel devices (relevant for stream choice).

### 2.3 Current code facts that matter [C]

- One tap + one aggregate + one IOProc per app (`ProcessTapController`), `muteBehavior = .mutedWhenTapped`, `kAudioAggregateDeviceTapAutoStartKey = true`. A group app gets a non-stacked aggregate and `LaneSet` (one `LaneProcessor` per device, per app). Master EQ runs per app today. Crossfade on device switch builds a second tap + aggregate (`createSecondaryTap`) and promotes it.
- `processLaneBuffers` already shows the structure to generalize: per-app ramp, per-app EQ, master EQ, leveler into a stereo `source`, then each lane processes `source` into its output buffer, in sub-blocks of at most `maxFrames` (4096).
- RT primitives to reuse: `BiquadProcessor` (atomic setup swap, deferred destroy), `LaneProcessor` (Atomic parameters, delay ring with 20 ms crossfaded delay change, 10 ms gain ramp), `SoftLimiter`, `CrossfadeState`, `TapResources` teardown order, `CrashGuard` signal handler, `OrphanedTapCleanup` by name prefix.
- Known weak points: several `nonisolated(unsafe)` plain variables shared with the IO thread (spec 9.2 asks for Atomic or triple buffers), `AudioProcessMonitor` filters system daemons out of the app list (so system sounds are never tapped today).

## 3. Architecture

```
                            MAIN ACTOR (control plane)
  AudioEngine --(desired state)--> BusPlanner --(BusPlan per bus)--> BusController(bus)
        |                              |                                  |
        | per-app/device/master        | partition invariant,             | state machine:
        | settings, AU slots           | slot allocation, tap specs       | idle/building/warming/live/retiring
        v                              v                                  v
  ParamStore (settings) ---------> BusCore (persistent RT graph)   BusIO generation g (HAL resources)
                                          ^   ^                          |  taps[0..N-1], aggregate, IOProc
                                          |   |                          |
              snapshot swap (epoch RCU)---+   +--- Atomics, SPSC rings   |
                                                                         v
                                   HAL IO THREAD (one per live BusIO generation), no queue
  +--------------------------------------------------------------------------------------------+
  | IOProc(gen g, core c):                                                                     |
  |   enter(c)  -> heartbeat, epoch observe, gen gate (warm/live/retire gain)                  |
  |   for each sub-block (<= maxFrames):                                                       |
  |     for slot s in 0..<S:   ingest tap buffer s (map by position from the END of inputs)    |
  |        strip[s]: ramp gain*boost -> balance -> app EQ -> app AU chain -> app leveler       |
  |                  -> VU peak -> PDC delay -> accumulate into mix (vDSP_vadd)                |
  |     rest slot: same strip type ("System/Other")                                            |
  |     mix --> master: master gain -> master EQ -> master AU chain -> master leveler          |
  |     for lane l in 0..<L:   copy mix -> trim/channel/polarity/balance -> device EQ ->       |
  |        AutoEQ -> loudness comp -> device AU chain -> limiter -> delay(PDC+user) -> write   |
  |        into aggregate output buffer[laneRoute.bufferIndex], channels(left,right)           |
  +--------------------------------------------------------------------------------------------+

  Aggregate "BetterTune-bus-<id>-g<gen>" (private, non-stacked)
     sub-devices: [clock, member2, ...]   output streams: one per sub-device stream
     sub-taps:    [rest, app1, app2, ...] -> input streams (after hardware input streams, same order [I])
```

Objects (names are proposals):

| Type | Isolation | Role |
|---|---|---|
| `BusPlanner` | main | Pure function: desired routing + groups + direct list + process set -> `[BusPlan]` and an ordered list of operations. No Core Audio calls, fully unit-testable. |
| `BusPlan` | value | `BusKey` (device UIDs, clock first), `[TapSpec]`, slot assignment, lane layout, rates, buffer size, drift flags. |
| `BusController` | main | One per bus. State machine, owns `BusIO` generations and the `BusCore`. All HAL calls (create/destroy/start) go through an `AudioHAL` protocol so a simulator can replace it in tests. |
| `BusIO` | main (resources), IO thread (callback) | taps + aggregate + IOProc + generation id + `SlotMap`. Created by a background task, never on the IO thread. |
| `BusCore` | RT graph, `@unchecked Sendable` | Preallocated `AppStrip[MAXSLOTS]`, `MixBus`, `MasterChain`, `LaneChain[MAXLANES]`, scratch, atomics. Pointers only on the IO thread. |
| `AppStrip` | RT | Per-app processing. Slot index is stable across generations of the same core. |
| `AUChain` | RT + main | Up to 8 AU slots, bypass crossfade, PDC reporting. Used by strip, lane and master. |
| `AUHost` | main/background | Instantiation, state, UI windows, watchdog worker threads. |
| `BusTelemetry` | RT -> main | SPSC ring of fixed-size events plus per-slot atomics (peak, xruns, AU CPU). |
| `AppStripHandle` | main | Facade that implements the existing `ProcessTapControlling` API for one app and forwards to the bus. Keeps `AudioEngine` call sites stable. |

Capacity constants (preallocated, never grown on the IO thread): `MAXSLOTS = 32` app strips plus one rest strip, `MAXLANES = 8`, `MAXAU_PER_CHAIN = 8`, `maxFrames = 4096` (split longer HAL buffers, as `processLaneBuffers` does). Memory per core is dominated by delay rings (lane: up to 1.25 s x 2 channels x 4 bytes x rate: about 0.5 MB per lane at 48 kHz) and AU scratch.

## 4. Bus model, partition invariant, tap taxonomy

### 4.1 Bus identity

`BusKey` = the set of output device UIDs (clock first) after flattening user aggregates (reuse `planAggregate` expand logic). Examples for the user's machine:

| Bus | Devices | Apps |
|---|---|---|
| B0 "system" | active group (MacBook Speakers + headphone jack device, clock = speakers), or just the default device | every app that follows the default output, except direct apps |
| B1 | one device D (e.g. Bluetooth headphones) | apps explicitly routed to D |
| B2 | ad-hoc set {D1, D2} | apps explicitly routed to that set |
| none | UMC202HD | AmpliTube and other DAWs: never in any bus |

### 4.2 Invariants (checked by `BusPlanner` and asserted in debug builds)

- I1 Device disjointness: a physical device belongs to at most one bus. Two buses writing the same device would run device EQ, limiter and master chain on separate signals, which is the problem this design exists to remove. Equal sets share one bus. If a requested set partially overlaps an existing bus, the planner either (a) merges the app into the existing bus as a "masked send" when the request is a subset (the app feeds only the lanes in its mask, after the master chain, a documented limitation), or (b) rejects the routing with a UI message. Overlapping unions are not supported in v1.
- I2 Process partition: a process object is captured by at most ONE live tap across all buses (outside the overlap window of one rebuild). Two active taps on one process with `mutedWhenTapped` would play it twice. The rest tap of every bus excludes every process owned by an app slot of any bus and every direct process.
- I3 Direct apps are never in any `include` list and are always in the exclusion list of every rest tap. Direct apps by definition have no strip. Apps that output to a device outside every bus are never captured because taps are device-stream scoped (see 4.3), which is the structural guarantee for the AmpliTube -> UMC202HD path.
- I4 No hardware writes outside the bus: no sample rate, buffer, hog or input-stream-power change on a device that is not a sub-device of a live bus. The aggregate's own buffer size is not a hardware write [M7].

### 4.3 Tap taxonomy

| Tap | Constructor | Scope | Mute | Used for |
|---|---|---|---|---|
| App tap, follows default (B0) | `CATapDescription(processes: ids, deviceUID: clockUID, stream: s)` | only the app's audio going to the clock device's stream `s` | `.mutedWhenTapped` | per-app strip. A multichannel device stream keeps its channel layout (FineTune behaviour). |
| App tap, explicit route (B1, B2) | `CATapDescription(stereoMixdownOfProcesses: ids)` | all of the app's audio wherever it goes | `.mutedWhenTapped` | the app is moved here by us; its original device output is muted by the tap. |
| Rest tap | `CATapDescription(excludingProcesses: owned+direct, deviceUID: clockUID, stream: s)` | everything else going to the clock device | `.mutedWhenTapped` | system sounds, notifications, brand-new processes (so they get master/device processing immediately), helper processes not yet attached to an app. |
| Bundle tap (E3) | `bundleIDs` + `processRestoreEnabled = true` | the app's bundle IDs, past and future processes | `.mutedWhenTapped` | pre-registered slots that survive process restarts without rebuilds. Experimental, falls back to process-ID taps. |

Why the rest tap matters for glitch-freeness: a new process is captured by the rest tap without any HAL change (it is excluded from nothing), so there is never an unprocessed leak. It only misses its per-app strip (volume/EQ/AU) until a rebuild moves it into a slot. This removes FineTune's issue "first 0.2 to 0.5 s of a new app is unprocessed" (#170) and it also catches notification sounds.

Group case: a group bus has several output streams (one per member) but taps are scoped to the CLOCK device's stream. All members get the same mix through lanes. Apps routed to a member other than the clock are covered by I1.

### 4.4 Slot allocation

Slots are indices into `BusCore.strips`. A slot is bound to an app identity (persistence identifier), not to a process. `SlotMap` of a generation = for tap list position `k` (from the end of the input buffer list) -> slot index. Identity of strips survives rebuilds because the new core is cloned from the same `ParamStore`, so parameters (volume, EQ, AU chains) re-bind by app id.

Input buffer position: hardware input streams come first (disabled via stream usage when not needed), tap streams trail, in the order of `TapList` [I, E5 verifies with `kAudioAggregateDevicePropertySubTapList` + stream owners]. The IOProc maps by counting from the end: tap `k` of `N` is `inputs[count - N + k]` (the current code's "trailing buffers" rule, which has a regression test).

## 5. Audio thread data flow

### 5.1 Per-callback pseudo-code (RT safe)

```swift
// Captured by the IOProc block: unmanaged pointers only, no ARC traffic inside the block.
nonisolated func busCallback(_ ctx: UnsafeMutablePointer<BusIOContext>,
                             _ inList: UnsafePointer<AudioBufferList>,
                             _ outList: UnsafeMutablePointer<AudioBufferList>,
                             _ outTime: UnsafePointer<AudioTimeStamp>) {
    let core = ctx.pointee.core                       // UnsafeMutablePointer<BusCoreStorage>
    core.pointee.heartbeat.store(mach_absolute_time(), ordering: .relaxed)

    // 1. generation gate: warm (silent out), live, retiring (fade to 0), dead (zero + return)
    let gate = ctx.pointee.gateGain(frames: frames)   // atomic phase + ramp, see 8.3
    guard core.pointee.tryEnter() else { zero(outList); return }   // CAS on busy flag, never blocks

    // 2. graph snapshot (epoch RCU): one acquire load
    let g = core.pointee.graph.load(ordering: .acquiring)          // BusGraph*
    core.pointee.epochSeen.store(g.pointee.epoch, ordering: .releasing)

    // 3. parameter snapshots are read inside the strips/lanes from triple buffers or atomics

    zero(outList)
    var offset = 0
    while offset < frames {
        let n = min(maxFrames, frames - offset)
        mix.clear(n)
        for s in 0..<ctx.pointee.slotCount {                         // fixed array from SlotMap
            guard let tap = tapBuffer(inList, slotMap[s]) else { continue }   // NULL mData -> skip
            strip[s].process(tap: tap, offset: offset, frames: n, into: mix)  // 5.2
        }
        master.process(mix, n)                                       // 5.3
        for l in 0..<laneCount { lane[l].render(mix, n, into: outList, route[l], offset) }  // 5.4
        offset += n
    }
    core.pointee.leave()
}
```

Rules: no allocation, locks, logging, ObjC, Swift runtime generics on existential containers (use `final class`es held in `ContiguousArray` created before start and accessed through `UnsafeMutablePointer`), `Atomic` from `Synchronization` for every cross-thread scalar, `.relaxed` for parameters, `.acquiring`/`.releasing` for pointers and flags. FTZ/DAZ set at callback entry (`fesetenv`-level on arm64 via FPCR bit 24, done once per IO thread and cached by thread-local flag read from the context).

### 5.2 App strip order

```
tap (interleaved Float32, N channels)  -> stereo-ize (take first two, mono dup)
  -> ramped gain  (volume * boost * mute * gen gate * crossfade multiplier)   [10-30 ms ramp, existing coefficient]
  -> balance (equal power pan law, ramped)
  -> app EQ (EQProcessor, interleaved biquad)
  -> app AU chain  (planar conversion only if chain has an enabled AU, 10.3)
  -> per-app leveler (LoudnessEqualizer, existing)
  -> VU peak (vDSP_maxmgv before gain for "input" meter and after for "output" meter, stored in Atomic<UInt32> bit pattern)
  -> PDC delay (aligns apps whose AU chains report different latency, 7.4)
  -> mix += strip   (vDSP_vadd)
```

Skipping: a strip whose tap buffer is all-zero (peak below -90 dBFS for 2 consecutive blocks and gain ramp settled and chain tail time elapsed) is skipped entirely (no DSP) but keeps its delay ring fed with silence, so the first sound after silence is not clipped (no output gate: PS-6 stays; only the very first block of a new generation gets the 5 ms fade-in).

### 5.3 Master chain (runs ONCE per bus per block)

`master gain/mute ramp -> master EQ (EQProcessor) -> master AU chain -> master leveler (LoudnessEqualizer)`. Stateful effects (compressor, limiter, reverb, leveler) therefore act on the mix, not on each app. Loudness compensation is NOT in the master chain: it depends on the listening level of each device, so it stays in the lane (as `LaneProcessor` does today).

### 5.4 Lane chain (per device, once per block)

`copy of mix -> gain ramp (trim x software volume x mute/solo) -> channel mode -> polarity -> balance -> device EQ -> AutoEQ -> loudness compensation -> device AU chain -> limiter -> delay line -> write to the aggregate output buffer for that device`.

Differences from `LaneProcessor` today: balance and the AU chain are new; delay is the LAST stage and carries `userDelay + PDC` (7.4); the input comes from the shared mix, so N apps cost N strips plus ONE master plus L lanes instead of N x (master + L lanes).

Limiter placement: per lane, after all gain-changing stages, before the delay (so the delay line stores limited samples and the limiter's envelope is not affected by delay changes).

### 5.5 Cost model

Existing bench numbers on this Mac (spec 9.1): 10-band EQ 0.08 to 0.17 % of a core, delay 0.04 to 0.06 %. Per cycle at 128 frames / 48 kHz the budget is 2.67 ms. Rule used by the engine: measure `busyTime / cycleTime` per block with `mach_absolute_time` (two reads per block); EMA over 64 blocks. If EMA > 0.45 for 2 s, request a larger aggregate buffer (never touching the hardware buffer: M7) and raise a warning; > 0.85 triggers AU auto-bypass of the heaviest chain (10.6).

## 6. Threading, ownership, lock-free structures

### 6.1 Threads

| Thread | Does | Never does |
|---|---|---|
| Main actor | settings, UI, `BusPlanner`, `BusController` state machine, AU UI, listener callbacks (device/process lists) | blocking HAL calls (create/destroy/start take 5 to 100 ms [M4] and `TapList` set blocks 14 to 36 ms [M2]) |
| `bus-hal` serial queue (utility QoS) | all HAL mutations: `AudioHardwareCreate*`, `AudioDeviceStart/Stop`, destroy, `TapList` set, property reads that can block. One queue per `AudioHAL` so ordering is global (prevents create/destroy interleaving between buses). | RT work |
| HAL IO thread (one per live generation) | `busCallback`. Direct call, queue NULL. | anything in 5.1 forbids |
| AU worker threads (watchdog mode, 10.6) | render out-of-process or untrusted AUs, joined to the IO workgroup | UI, allocation after setup |
| Watchdog thread | pthread (not GCD), wakes every 250 ms, reads heartbeats, destroys taps on stall (11.2) | touches `BusCore` DSP state |
| Telemetry reader | main actor timer at 30 Hz only while a UI is visible, plus 2 s slow poll | allocation on RT side |

### 6.2 Parameters (main -> RT)

- Scalars (gain targets, mute, channel mode, polarity, balance, delay target, bypass flags): `Atomic<UInt32>` (float bit patterns), `Atomic<UInt8>`, `Atomic<Int>`, `.relaxed`. Existing `LaneProcessor` already does this.
- Coefficient sets (biquad setups, AutoEQ, loudness contours): keep the existing atomic pointer swap with deferred destroy, but replace the 500 ms timer with epoch reclamation (6.3), because a 4096-frame block at 44.1 kHz is 93 ms, fine, but a stalled IO thread is not.
- Structured parameters (EQ band arrays, AU chain layout): triple buffer (`TripleBuffer<T>`): writer fills the back slot and publishes by `Atomic<Int>` exchange; the reader takes the latest at block start. No allocation on either side after construction (fixed-size POD structs).

### 6.3 Graph snapshots and reclamation (epoch RCU)

Structural changes that are not rebuilds (an app strip enabled/disabled, an AU chain gets an extra AU slot, a lane muted by solo) swap a `BusGraph` pointer (a POD describing active slots, chain layouts, route table) in `Atomic<UnsafeMutableRawPointer?>`.

```
main:  new = BusGraph(epoch: e+1); core.graph.store(new, .releasing); retired.append((old, e))
RT:    every callback: epochSeen.store(graph.epoch, .releasing)
main (reclaim timer, 100 ms): free retired entries with epoch <= min(epochSeen of every live generation) - 1
```

If a generation is dead (no callbacks for 1 s) its `epochSeen` is ignored. `Atomic` of pointer types and `Optional<UnsafeMutableRawPointer>` are `AtomicRepresentable` in `Synchronization` (verify in the toolchain; fall back to `Atomic<UInt>` with `UInt(bitPattern:)`).

### 6.4 RT -> main

- Peak levels: one `Atomic<UInt32>` per slot (bit pattern), overwritten per block (smoothing done on main at read). Replaces the shared plain `Float` fields.
- Events (AU timeout, xrun, buffer mismatch, device format change seen in callback): SPSC ring of 64 fixed 32-byte records, producer = IO thread, consumer = main timer. Full ring drops the newest (counted).
- Heartbeat `Atomic<UInt64>` host time per generation; `hasRecentAudioCallback` reads it.

### 6.5 Ownership

- `BusController` owns `BusIO` generations (HAL ids) and holds one strong reference to `BusCore`. The IOProc block captures `Unmanaged<BusCore>` as a raw pointer inside a `BusIOContext` allocated with `UnsafeMutablePointer.allocate`, freed only after `AudioDeviceDestroyIOProcID` returned (it blocks until the in-flight callback finishes, existing `TapResources.destroy` order). No `[weak self]` in the block (a weak load takes a lock-ish side table on every callback).
- AU instances are owned by `AUChain` slots inside `BusCore`; the `AUHost` owns the editor instance (10.4).
- `ParamStore` (main) is the single source of truth for settings and is what a cloned core is built from.

## 7. Clocking and latency budget

### 7.1 Clocking

- Aggregate main and clock device = the bus clock device (default: built-in, then wired, Bluetooth last; user can pin). All other sub-devices: drift compensation ON only when `kAudioDevicePropertyClockDomain` differs from the clock's (existing logic), quality max (0x7F).
- Sub-tap drift compensation: OFF for taps scoped to the clock device's stream (same clock domain by construction), OFF for Bluetooth clock and virtual sources (existing reasoning), ON only for mixdown taps (explicit routes, B1/B2) whose source device differs from the clock [I, E6 measures the latency cost of ON versus OFF; M9 shows the tap timeline moves by about 28 frames between the two settings].
- Sample rate: the bus runs at the clock device's current nominal rate. The IOProc never converts. Rate change on ANY sub-device or the clock = rebuild (9.9). Rates are listened on every sub-device of a live bus (including wired USB; FineTune only listens on Bluetooth, bug #463).
- IO buffer: aggregate buffer size requested per bus from settings (64/128/256/512). The HAL may clamp (128 became 256 on the built-in speaker [M7]); the real value is read back and used for all latency numbers. Hardware device buffers are never written (I4), and interface-class members (USB/Thunderbolt) get no request at all, as spec section 15 already decided.
- AutoStart: do NOT set `kAudioAggregateDeviceTapAutoStartKey` on the bus aggregate. With it, `AudioDeviceStart` blocks until some tapped process produces audio, which would stall bus (re)builds when everything is quiet. The bus starts immediately and keeps IO running (see 9.1 for the idle policy).

### 7.2 Latency of the bus path

Measured structure [M6]: the tap stream handed to the IOProc is time-stamped exactly two IO buffers before the output slot (1024 frames at 512). The FineTune maintainer's estimate for the whole tap hop is one IO cycle [R, #98]. Which of 1 or 2 cycles is the true added latency against the app's direct path depends on where the HAL places the app's own output; only a loopback measurement decides (experiment E1). Either way the bus equals today's per-app path:

| Item | Today (per-app aggregate) | Bus aggregate |
|---|---|---|
| Tap hop | H cycles (H = 1 by estimate, up to 2 by timestamps) | same H |
| Sum of N apps | not applicable (each app separate) | 0 cycles (done inside the callback) |
| Master chain | per app, 0 | 0 (no look-ahead; AU latency extra, see 7.4) |
| Lane chain | per app, 0 + user delay | 0 + user delay + PDC |
| Crossfade / warm-up | none steady state | none steady state |
| Added by bus relative to today | | 0 cycles |

Absolute numbers (one IO cycle = frames / rate, two = double):

| IO buffer | 44.1 kHz 1 cycle | 44.1 kHz 2 cycles | 48 kHz 1 cycle | 48 kHz 2 cycles |
|---|---|---|---|---|
| 128 | 2.90 ms | 5.80 ms | 2.67 ms | 5.33 ms |
| 256 | 5.80 ms | 11.61 ms | 5.33 ms | 10.67 ms |
| 512 | 11.61 ms | 23.22 ms | 10.67 ms | 21.33 ms |

Everything an engineer should say to users: apps going to a bus pay the tap hop (same as FineTune); direct apps pay 0.

Transient latency during a rebuild: none added to the playing generation; the new generation is silent while warming and the old keeps its latency. At the crossfade instant the two generations have different phase (M5, up to one cycle) and the tap timelines differ by a fraction of a millisecond (M9), so the 40 ms equal-power crossfade can colour the sound slightly (comb effect of a sub-millisecond offset between two copies of the same signal), which is inaudible on program material but visible in a null test. The fade length is a setting (20 to 100 ms).

### 7.3 Device latency alignment

Per-device reported latency is aligned by the aggregate itself (`kAudioSubDevicePropertyExtraLatency` semantics, spec section 15 DL-5, verified by T5). The lane delay line adds the user's delay on top. No change from the current design.

### 7.4 Plugin latency compensation (PDC)

Definitions: `La[s]` = sum of reported latencies (frames) of the enabled AUs in strip s; `Lm` = master chain; `Ld[l]` = device chain of lane l.

- Pre-sum alignment: every strip is delayed by `max_s(La) - La[s]` so all apps are time-aligned at the mix. Cost: a ring per strip of that size (allocated at plan time for the worst case 1 s; zero when no AU has latency). This keeps apps phase coherent when only some have a latency-reporting plugin.
- Master latency `Lm` applies to everything equally; it adds to the total path latency (`max La + Lm`) and is shown to the user.
- Lane alignment: `delay[l] = userDelay[l] + (max_l Ld[l]) - Ld[l]` so devices with a heavy device plugin do not drift out of alignment with other members. The delay ring capacity includes this term (the existing `LaneSet.capacityMs` becomes `capacity = max(userDelay + pdc) + 250 ms`).
- Total added path latency of a bus (reported in the UI, IN-2): `H cycles + max_s La + Lm + max_l Ld + userDelay[l]` for the slowest lane.
- Latency changes (plugin switches preset, user inserts an AU): recompute, publish new delay targets; existing 20 ms crossfaded delay change in `LaneProcessor` hides the step; strip PDC rings use the same crossfaded read.
- Latency source: `AUAudioUnit.latency` (seconds) x rate, rounded up, KVO observed on main. Plugins that lie are measurable offline (impulse test in AU unit tests, section 13).

### 7.5 Processing deadline

IOProc work must finish well inside one cycle. At 128 frames / 48 kHz the deadline is 2.67 ms; the DSP budget (without AUs) for 8 apps, master EQ, 2 lanes with EQ + AutoEQ + loudness is far below 5 % of a core by the spec 9.1 bench; AUs dominate. 5.5 defines the load meter and the automatic reactions.

## 8. Membership changes: how often, and how to make them glitch-free

### 8.1 What changes the tap list

A tap list change is needed when the SET of taps of a bus changes:

| Cause | Tap change | Frequency (see 8.2) |
|---|---|---|
| New process object of a known app (helper, new renderer) | new app tap (its include list grows) | rare, bursty at app launch |
| New app (first audio ever from this process) | add slot + shrink-or-recreate the rest tap's exclusion | once per app launch that makes sound |
| App process object gone | drop or recreate its tap | once per app quit |
| Re-route app to another bus | both buses change | user action |
| Direct list edit, auto-direct (app starts audio input, `kAudioProcessPropertyIsRunningInput`) | exclusion list change on every rest tap, app tap removed | user action / app starting a call |
| Group membership / device set change | new aggregate (sub-devices change) | user action, device (dis)connect |
| Rate or format change | new aggregate | device events |

Not a change: play/pause/stop of an existing process, volume, mute, EQ, AU edits, delay, group on/off for apps that stay in the same bus, a browser tab starting audio when audio lives in one persistent audio process [I].

Because a tap's process list and exclusion list are immutable [M3], "an app gets one more helper process" and "a new app appears" both require NEW tap objects: a new app tap, and a new rest tap whose exclusion list includes the new owner (the old rest tap object cannot be edited).

### 8.2 How often rebuilds happen in normal use (estimates plus the measurement that settles them)

I could not observe real usage in this session. Estimates from how the HAL creates process objects (`kAudioHardwarePropertyProcessObjectList`: an object exists while the process holds a HAL client connection) and from the FineTune logic that keys everything on the process object list:

| Typical hour of use | Process-object births/deaths | Rebuilds without mitigation | With 8.4 batching and pre-registration |
|---|---|---|---|
| Music app playing, browser open, notifications arriving | 0 to 2 (music app launch, browser audio service starts once) | 0 to 2 | 0 to 1 |
| Browser tabs start/stop audio all hour | 0 [I]: Chrome and Safari render audio in one persistent audio/GPU process, tab audio toggles `IsRunning` only | 0 | 0 |
| Video call app starts and ends | 2 to 6 (app + helpers) | 2 to 6 | 1 to 2 (apps that capture input become direct anyway) |
| Launching a game or a DAW session | 2 to 10 | up to 10, bursty within seconds | 1 (batched) |
| Notifications, system sounds | 0 (daemons are long lived and are in the rest tap) | 0 | 0 |

So rebuilds should be tens per day at most, concentrated at app launches. `BusTelemetry` counts `rebuild.reason` so E2 turns the estimate into data. The design does not depend on the estimate being right; it makes every rebuild invisible.

### 8.3 Glitch-free rebuild: make before break, warm, crossfade

State machine of one `BusController` (main actor; HAL work on `bus-hal`):

```
live(g) --plan diff needs new taps--> building(g+1)
building: createTaps -> createAggregate -> waitReady -> createIOProc -> disable hw inputs -> set aggregate buffer
          -> clone BusCore(g+1) from ParamStore (+ AU clones, 10.5) -> start IO (gate = SILENT_WARM)
warming(g+1): g+1 renders with output gain 0 for W ms; strips/lanes/AU settle
              W = max(300 ms, max lane delay + PDC, min(2 s, max AU tailTime))
crossfading:  gate(g) 1->0, gate(g+1) 0->1, equal power cos/sin over F = 40 ms (settable 20 to 100)
retiring(g):  gate(g)=0, wait 2 cycles, stop IO, destroy proc, aggregate, taps (TapResources order)
live(g+1)
```

Gate: `Atomic<UInt8> phase` + `Atomic<Int> rampSamples`, advanced by the generation's own callback (single writer per generation), as `CrossfadeState` does, but per generation instead of primary/secondary roles. Output of both generations is summed by the HAL on the same device, as the existing secondary-tap crossfade already relies on.

While both generations exist, the same process can be captured twice (old and new taps). Both are `mutedWhenTapped` and both read, so the process stays muted and each generation gets the audio: no leak. Overlap duration W + F + 2 cycles (roughly 0.4 to 2.1 s). The invariant I2 is relaxed only for this window and only inside one bus.

During warm-up the new generation's strips receive live input, so EQ, leveler, limiter, delay rings and compressor envelopes converge, and the crossfade has no cold-start step. For reverb with a long tail the old tail is cut in 40 ms (accepted, documented); `AU.tailTime` extends W only up to 2 s.

Why not more tricks (all rejected, details in 15): a sample-exact ownership handoff needs a shared cycle lattice and M5 shows there is none; double-buffering inside one aggregate (spare taps) is impossible because tap descriptions are immutable [M3]; changing `TapList` in place stalls 90 to 110 ms [M2].

In-place fast path (only when safe): if every process of the bus is not running IO (`kAudioProcessPropertyIsRunning` false for all), all slot peaks are below -80 dBFS for 500 ms, and no AU tail is active, the controller writes the new `TapList` into the running aggregate (14 to 36 ms call on `bus-hal`, then up to 110 ms stall [M2]) instead of building a second aggregate. Risk: audio arriving during the stall may reach the hardware directly for up to ~100 ms (taps are not being read) [I, E1b]. Because the bus is silent by definition this is rare, and it can be disabled in settings.

### 8.4 Reducing and batching rebuilds

1. Debounce and coalesce: process-list events open a 250 ms collection window; all births/deaths and settings changes inside the window produce ONE `BusPlan`. A bus already in `building` finishes first; further events are merged into one follow-up plan (never a queue of rebuilds).
2. Prefer the rest tap: a new process is captured immediately by the rest tap, so the rebuild is not urgent. Start it at once if the new app has persisted non-default settings (volume != 1, EQ, AU chain) so those apply as early as possible (rebuild total about 0.15 to 0.5 s plus W [M4]); otherwise wait for idle (all slots below -60 dBFS for 300 ms) up to a 10 s deadline, then rebuild anyway.
3. Pre-created taps are NOT possible as spare slots (immutable [M3]). Two real mechanisms instead:
   a. Bundle-ID taps for apps the user has ever configured or that have produced audio before (macOS 26 `bundleIDs`, `processRestoreEnabled`): a tap that already exists adopts a restarted process. Expected effect: relaunch of a known app causes no rebuild. [I, E3]
   b. Keep slot taps for recently seen apps (LRU of 24) even when their process exited: an exited process costs a zero buffer in the input list. A relaunch then needs a rebuild only if bundle-ID taps do not work.
4. Exclusion by bundle ID for the rest tap where possible (`bundleIDs` on an exclusive tap) so exclusion lists name apps, not volatile process objects [I, E3].
5. In-place idle fast path (8.3).
6. Rebuild budget: at most one rebuild per bus per 2 s; excess events wait. A rebuild storm (more than 4 in 30 s) switches the bus to "settling" mode: new apps stay in the rest tap for 30 s.

### 8.5 Stateful effects across a rebuild

| State | Handling |
|---|---|
| Biquad (EQ, AutoEQ), loudness, leveler envelope | converge during warm-up W |
| Lane delay rings | prefilled by warm-up (W >= max delay); new core output stays muted until full |
| Limiter, compressor | converge during warm-up |
| Reverb/delay AU tails | cut at crossfade (documented), tail time extends W up to 2 s |
| AU parameter values and presets | cloned via `fullState` before warm-up, kept in sync via parameter observers during the overlap (10.5) |
| Volume ramps | new strips start at target (no ramp), covered by the gate fade |

## 9. Lifecycle for every event

Legend: HAL work always on `bus-hal`; `plan` = `BusPlanner` output; "fade" = per-generation gate.

### 9.1 App start / stop (cold start of the bus, idle)

- First bus use (any app makes sound, or the group is turned on): build a bus with rest tap + known app slots. `createTaps -> createAggregate -> waitUntilReady(2 s) -> createIOProc(queue nil) -> disableHardwareInputStreams -> setBufferSize -> AudioDeviceStart`. Gate: 5 ms fade-in on the first block only (PS-6). About 100 to 340 ms [M4].
- Idle policy: keep IO running as long as the bus has any tap. Stopping IO un-mutes tapped processes (they play unprocessed) and the restart costs 46 to 90 ms start plus first callback [M4], so the first sound after idle would leak unprocessed (volume 10 % would blare). Option "deep idle" (off by default): after 10 minutes without any running process, stop IO and rely on the `IsRunning` listener to restart; documents the leak window.
- Bus teardown when no apps and no group: only when the bus has no taps at all.

### 9.2 Apps start/stop audio (frequent: notifications, browser tabs)

No HAL operation. The process object persists, `IsRunning` toggles. The strip sees samples or zeros. VU shows level. Strip skipped when silent (5.2). Notification sounds (daemons) are in the rest tap and processed by master and lanes immediately; `systemsoundserverd` and friends are NOT filtered from audio, only from the app list UI (as today). GR-7 "include system sounds" off = the rest tap is replaced by a rest tap that also excludes system daemons (only possible by rebuild, so the switch is `plan` change, once).

### 9.3 New process / app appears

Captured by the rest tap at once (processed by master + lanes). `BusPlanner` computes the new plan; per 8.4 it rebuilds immediately if the app has non-default stored settings, else on idle. Rebuild per 8.3. When the new generation goes live the app moves from the rest strip to its own strip with its saved volume, EQ, AU chain.

### 9.4 App re-routed (bus A to bus B, or to direct, or to follow-default)

1. Plan diff touches two buses. Execute B first (adds the app's tap, mixdown scope for explicit routes), A second.
2. B's new generation warms with the app audible only after crossfade; at that moment A's old generation still has the app. The overlap makes the app play on both for up to W+F: avoided by ordering: A's replacement generation (without the app) crossfades at the SAME moment B's goes live. Implemented by a small coordinator that starts both crossfades from one main-actor tick (error between the two is bounded by one cycle, a brief overlap is acceptable and symmetrical).
3. Direct: remove the app from every bus; A's new generation lists the process in the rest tap's exclusion. Taps destroyed on retire un-mute the app (it then plays through its own device path).
4. Per-app route changes that keep the app in the same bus (e.g. follows default -> same device explicit) cost nothing.

### 9.5 Group membership changes (member added/removed in settings)

Bus key changes -> a new bus controller is created for the new key with its own aggregate; the old bus retires after the new one is live (make-before-break). Both write to the shared clock device during the overlap, which is fine for the HAL (M5, M8); the shared non-clock members get both generations summed during the fade only. Lane parameters (delay, trim, EQ) of members that remain are cloned from `ParamStore`.

### 9.6 Device disconnect

- Non-clock member removed: the old aggregate loses a sub-device; IO may stall or continue with silence on that stream [I, E7]. Controller reacts to the device-list listener within one main-actor hop: immediately plans the group without it ("keep going with the rest", GR-6) and rebuilds; the audible gap is the stall until the new generation is live (0.15 to 0.5 s) because the old cannot be trusted; mitigation: the old generation's lane for the dead device is gated to zero and its other lanes keep playing while it is still alive, so only the lost member goes silent.
- Clock device removed: same, new clock chosen by `resolvedClockUID`; macOS also moves the default output, which `routeFollowsDefaultApps` already handles; the new bus is built on the new default.
- No audio leak: rest and app taps remain `mutedWhenTapped` while any generation reads them.

### 9.7 Device connect

Auto-activate logic (GR-5) runs unchanged and produces a plan with the new member; 9.5. A connected device that is not part of any bus is not touched (I4); the bus never adds a device by itself.

### 9.8 Sample-rate change of a sub-device

FineTune finding [C]: in-place rate or buffer writes silence a running aggregate's IOProc. So: on `kAudioDevicePropertyNominalSampleRate` change of any member of a live bus: gate fade-out of the old generation (the callback may already be receiving garbage, so silence is forced immediately, 3 ms), build a new generation at the new rate, no overlap possible. `BusCore` is rebuilt (biquad coefficients, rings, AU `allocateRenderResources` at the new rate on the `bus-hal` thread). Expected silence 0.3 to 0.8 s plus 5 ms fade-in. AUs: instances are reused (`deallocateRenderResources`, set formats, `allocateRenderResources`) since the old core is dead; this avoids re-instantiating plugins.

### 9.9 Bluetooth A2DP <-> SCO switch

Same path as 9.8 (rate and channel count change; SCO may add an input stream which stays disabled through `IOProcStreamUsage`). Extra rules: Bluetooth is never chosen as clock when another member exists; tap drift compensation off for BT clock; delay the rebuild by 300 ms after the profile event so the link settles (FineTune uses 300 ms for BT warm-up). Silence during the profile change is inherent to the link.

### 9.10 Crossfaded device switch (existing FineTune feature)

Becomes a plan change (bus key changes) and is executed as 8.3, so the "secondary tap/promote" machinery in `ProcessTapController` disappears. The fade length setting keeps FineTune's feel (50 ms; Bluetooth warm-up 300 ms).

### 9.11 Performance mode (guitar mode)

Turn on: mark every app direct, plan = no buses, retire generations with 10 ms output fade then destroy taps. Because taps are destroyed after the fade, apps are un-muted at destruction: a 10 to 100 ms dip is possible [I]. Turn off: rebuild buses (9.1). Auto-direct (app starts capturing input) is a plan change handled as 9.4.

### 9.12 System sounds / alert volume

The hardware alert volume property handling in `DeviceVolumeMonitor` (F15) is unchanged. In the bus the rest strip carries a "system sounds" gain (applies to the whole rest tap: it cannot separate system sounds from other unowned processes, documented).

### 9.13 Health monitoring and recovery

Per generation: heartbeat. Per slot: "expected audio" (process `IsRunning` true) but all-zero input for 5 s [W 825780]. Recovery: rebuild the whole generation (destroy BOTH tap and aggregate, as the forum report requires), not just restart IO. Cooldown per bus 30 s. Existing `isHealthCheckEligible` logic is kept per bus; per-app health becomes per-slot.

### 9.14 Tap prewarm

FineTune prewarms taps for apps that are about to play. In the bus world the equivalent is 8.4 point 3: known apps keep slots/bundle taps. A separate "prewarm" no longer exists.

### 9.15 Per-app volume ramps, VU meters

Ramps: unchanged (per strip, exponential coefficient from the bus rate). VU: per slot atomics (6.4). The rest strip has its own meter ("System").

### 9.16 App quit

Process object disappears; the strip receives zeros (NULL or zero buffers). A rebuild is scheduled by 8.4 only to drop the dead tap (idle priority); slot keeps its LRU place.

### 9.17 Several buses at once

Each bus has its own controller, aggregate, IOProc and core; independence guaranteed by I1 and I2. A global coordinator serializes HAL mutations and executes cross-bus plans (9.4).

### 9.18 App quit of BetterTune itself

Orderly: fade 20 ms, stop, destroy proc, aggregates, taps for all buses. Crash: 11.1.

## 10. Audio Unit hosting

Effect chains exist at three locations with identical machinery: app strip (per app), lane (per output device), master (per bus). Instrument/generator AUs are out of scope. v1 supports effect AUs (type `aufx`) and music effects (`aumf`) with stereo input and output.

### 10.1 Discovery and instantiation

- Discovery: `AVAudioUnitComponentManager.shared().components(matching:)` for `kAudioUnitType_Effect` and `kAudioUnitType_MusicEffect`, list shows name, manufacturer, version, AUv2/AUv3 (`AudioComponentDescription.componentFlags` and `isSandboxSafe`), plus a per-plugin policy (trust level).
- Instantiate off the main and off the IO thread, async: `AUAudioUnit.instantiate(with: desc, options: opts) { au, error in ... }`.
  - AUv3 extensions: `.loadOutOfProcess` (default, crash isolation).
  - AUv2 components: `.loadOutOfProcess` where the system supports it (hosted by the system's out-of-process AU service) [I, E9]; `.loadInProcess` only for plugins the user marks trusted, or for Apple's own AUs. In-process third-party code needs the `com.apple.security.cs.disable-library-validation` entitlement under the hardened runtime; out-of-process does not. Decision: ship with the entitlement OFF; in-process third-party AUv2 is a later opt-in.
  - Instantiation time budget: 50 to 2000 ms is normal; a 10 s timeout marks the slot "failed" and leaves it bypassed.
- A chain slot stores: `componentDescription` (type, subtype, manufacturer), name, manufacturer, version, `fullState` blob, bypass, enabled, mix (dry/wet) for plugins without their own mix, trust policy.
- Missing plugin on load: the slot stays as a disabled placeholder with its stored state; never dropped silently.

### 10.2 Format and resources

```swift
let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: busRate, channels: 2, interleaved: false)!
try au.inputBusses[0].setFormat(fmt); try au.outputBusses[0].setFormat(fmt)
au.maximumFramesToRender = AUAudioFrameCount(core.maxFrames)   // 4096; set BEFORE allocate
try au.allocateRenderResources()                                // on bus-hal, never on the IO thread
```

- Planar Float32 is the AU standard. The DSP core stays interleaved stereo (existing code); an `AUChain` converts at its boundary once per block (deinterleave in, interleave out, `vDSP` strided copies), only when at least one AU in the chain is enabled and not bypassed. Cost is two strided copies per chain per block.
- Channel capabilities: `au.channelCapabilities` checked against 2 in / 2 out; mono-only plugins get mono sum in and dual-mono out (or are rejected in v1 with a message).
- Format or sample-rate change: the bus is rebuilt (9.8) and each AU gets `deallocateRenderResources`, new formats, `allocateRenderResources` while no IOProc runs. Failure to allocate = slot bypassed + event.
- `maximumFramesToRender` smaller than the HAL buffer is impossible because the IOProc splits blocks to `maxFrames`.

### 10.3 Render on the IO thread

Per AU slot, preallocated: `renderBlock: AURenderBlock` copied once at allocate time into the slot (an `@convention(block)` value held as a raw `Unmanaged` context so calling it does no retain/release on the hot path), planar buffer list `AudioBufferListN` with `mData` pointing into chain-owned scratch (`2 x maxFrames` floats), and a static pull-input block.

```swift
// per block, per enabled AU i in chain
var flags = AudioUnitRenderActionFlags()
slot.timestamp.mSampleTime = chain.sampleClock          // monotonic, advanced by frames
inputPlanarPtr = stage[i]                               // previous stage output, planar
let st = slot.renderBlock(&flags, &slot.timestamp, AUAudioFrameCount(n), 0, &slot.abl, slot.pullInput)
// pullInput (preallocated closure over an unmanaged context) points inputData.mBuffers[c].mData at stage buffers
// and sets mDataByteSize; no copy.
```

- In-place: output ABL `mData` set to the same planar scratch the pull block supplies; plugins that cannot render in place write their own pointer into `mData`, which the chain then adopts for the next stage (so `mData` is re-read after each call).
- Status handling: non-zero status or `flags` containing error => treat as a dropout: output the dry input for this block and increment the slot's error counter; 3 errors in 50 blocks => bypass.
- `isRenderingOffline = false`. No MIDI or parameter events from the IO thread: parameter changes from UI go through `AUParameter.setValue(_:originator:)`, which the AU framework schedules itself on a lock-free path (documented AU contract); the host never calls parameter APIs from the IO thread.
- Allocation check: `renderBlock` of well-behaved AUs is RT safe by contract; the load meter and the malloc probe in the test plan (13.4) detect violators on Apple's AUs; third-party plugins are covered by the watchdog.
- Transport/musical context blocks: set to a constant (120 bpm, playing) so tempo-synced plugins do not misbehave; they are rarely used as insert FX.

### 10.4 State persistence and UI

- Persist `au.fullState` (a property list dictionary) as binary plist `Data` inside the same settings entry as the chain slot (app id / device UID / bus master). Save debounced 1 s after a parameter change observed through `au.parameterTree?.token(byAddingParameterObserver:)` and on quit. Restore sets `fullState` after instantiate and BEFORE `allocateRenderResources`.
- Preset menu: `au.factoryPresets` and `userPresets` surfaced as a picker; `currentPreset` observed.
- UI: `au.requestViewController { vc in ... }`; host in a floating `NSPanel` per instance (title "<plugin> - <app/device/master>"), one window per instance. For out-of-process AUv3 the view is a remote view; for in-process AUv2 Cocoa views the same API wraps them. Windows live on main; closing a window does not free the instance.
- The EDITOR instance is the authoritative one in `AUHost`; clones used by a warming generation mirror its parameters (10.5).

### 10.5 Duplicating instances when a bus or path is rebuilt

During 8.3 the new core needs its own AU instances (an instance cannot render on two IO threads, and its internal state would be shared). Procedure on `bus-hal`:

1. For every AU slot in the new plan: `AUAudioUnit.instantiate` (parallel, up to 4 at once) with the same description and options. To make this fast, `AUHost` keeps a "hot spare" instantiated (not allocated, so no CPU) for each enabled slot of each live bus; instantiation then costs only `fullState` + allocate (typically 5 to 50 ms). If no spare exists the rebuild waits for instantiation (plugin dependent, up to 2 s), still invisible because the old generation plays.
2. Copy `fullState` from the authoritative instance (read on main, applied before allocate).
3. Attach parameter observers so edits on the editor instance are mirrored to the clone with `setValue(_:originator: token)` until the old generation retires.
4. After retirement, the old instances are deallocated on `bus-hal`; the former clone becomes the new editor instance and the UI window is re-bound (`requestViewController` on the new instance, window stays open).
5. If instantiation fails, the new generation starts with that slot bypassed and the old generation keeps the working one until the crossfade, so a plugin that cannot be cloned (single-instance licence) degrades to "bypass after rebuild" with a warning, never to silence.
6. A plugin with `supportsMPE` or heavy sample memory (sampler-like effects) may be too slow to clone; the host measures instantiation time per component and extends W accordingly (W is already max with tail time).

Rebuild count for AUs is minimized because 8.4 lowers rebuilds, and because AU edits (insert/remove/reorder/bypass) never rebuild the bus: they change only the chain layout through a `BusGraph` snapshot (6.3) after the new AU is instantiated and allocated off-thread, inserted with a 10 ms dry/wet crossfade.

### 10.6 Crash, hang and timeout handling

Layers:

1. Out-of-process isolation (default): a plugin crash kills only its host process; `renderBlock` returns an error status (or the XPC render connection invalidates). The slot is bypassed and an event is raised. The AU is re-instantiated later on user request.
2. Per-block timing in the chain: `t0/t1 = mach_absolute_time()` around every `renderBlock`; EMA per AU of `t1 - t0` over cycle time. If one call exceeds 80 % of the cycle, or the EMA exceeds 50 % for 2 s, auto-bypass with a 10 ms dry/wet crossfade and an event. Bypassing keeps the plugin instance alive (still allocated) but not called.
3. Hard deadline mode for out-of-process and untrusted AUs: the chain calls the AU from an AU worker thread (joined to the bus IO workgroup via `kAudioDevicePropertyIOThreadOSWorkgroup` / `os_workgroup_join`), the IO thread signals it with a preallocated semaphore equivalent (`os_sync_wake_by_address_any` / `os_sync_wait_on_address_with_timeout` on an `Atomic<UInt32>`) and waits at most 60 % of the cycle. On timeout the IO thread proceeds with dry audio for that AU for this block and marks the worker "late"; the late render result is discarded when the worker finishes (sequence number check). Two consecutive timeouts => bypass. This bounds the damage of a stuck plugin to dry audio instead of a missed IO deadline. Cost: two thread wake-ups per AU per block (about 20 to 60 us each [I]); one worker per chain can render all AUs of that chain sequentially. In-process Apple AUs and trusted plugins skip this and call directly.
4. In-process crash (SIGSEGV inside a plugin on the IO thread) is a host crash: covered by 11.1 (CrashGuard). This is why in-process third-party hosting is opt-in.
5. After 3 auto-bypasses of the same plugin in a session the slot is disabled and flagged "unstable" in the UI.

### 10.7 Plugin latency and tail

`au.latency` (seconds) -> frames -> PDC (7.4). `au.tailTime` extends warm-up (8.3) and the strip skip-silence rule (5.2: skip only after the tail elapsed).

### 10.8 Where chains run (order and why)

App strip: after app EQ, before the leveler. Master: after master EQ. Lane: after AutoEQ and loudness compensation, before the limiter (a plugin at device level sees the device-corrected signal and the limiter still protects the output). Chain order inside a location is the user's order.

## 11. Failure handling and crash safety

### 11.1 If BetterTune dies

- All taps are `mutedWhenTapped` and private. Audio is muted only while the tap is READ. When our process dies the HAL destroys its private taps and aggregates and audio returns to hardware. For a hang (process alive, IOProc dead) see 11.2.
- Crash signal handler (`CrashGuard`): extend the tracked set to taps: `gTrackedAggregates` and `gTrackedTaps` in the same fixed C arrays (signal-safe), destroy aggregates first, then taps. Current code only tracks aggregates.
- Orphan cleanup at launch: destroy aggregates whose name starts with `BetterTune-bus-` (and the old `BetterTune-` prefix during migration). Taps are private and die with the process; a tap list from a dead process cannot be enumerated, so only aggregates need cleanup.
- Normal quit: fade, stop, destroy, as 9.18.

### 11.2 Watchdog

A pthread (not GCD) wakes every 250 ms and reads each generation's `heartbeat`. Rules:
- A generation that should be running has no callback for 1.5 s: destroy its taps and aggregate from the watchdog thread (`AudioHardwareDestroyAggregateDevice`, `AudioHardwareDestroyProcessTap` are IPC to coreaudiod and safe to call from any thread) and post a recovery request. Destroying the taps un-mutes the processes, so audio returns even if the main actor is deadlocked.
- A generation with callbacks but all-zero input while a mapped process is `IsRunning` for 5 s [W 825780]: recovery request (rebuild whole generation).

### 11.3 Failure table

| Failure | Detection | Reaction |
|---|---|---|
| `AudioHardwareCreateProcessTap` fails for an app | OSStatus | app stays in the rest tap; retry with exponential backoff (2 s, 10 s, 60 s); UI warning |
| Aggregate not ready in 2 s | `waitUntilReady` | destroy partial, retry once, then fall back to single-device bus |
| `AudioDeviceStart` error | OSStatus | destroy, retry after 500 ms, then 5 s; bus reported "failed" |
| Permission revoked (tap creation -> `kAudioCodecIllegalOperationError`-class errors [W 784955]) | OSStatus pattern | existing `AudioRecordingPermission` flow |
| New generation never delivers first callback in 1 s | timer | abort new, keep old, retry |
| Old generation dies during overlap | heartbeat | promote new immediately without waiting for fade |
| Callback sees buffer shape different from `SlotMap` (count or channels) | cheap check at block start | output silence for the block, post event, controller rebuilds |
| AU error or timeout | 10.6 | bypass slot |
| IOProc deadline overruns (HAL reports overload through non-zero `kAudioDeviceProcessorOverload` events) | listener | increase aggregate buffer; bypass heaviest AU |
| Rebuild storm | 8.4 | settling mode |
| Device vanishes mid-IO | listener + stall | 9.6 |
| Settings with 33 apps | planner | extra apps stay in rest tap |

### 11.4 No leak guarantees

A process is audible directly (unprocessed) only if no tap reads it. Cases: IO stopped, generation gap (never planned: new is started before old is destroyed), in-place TapList change stall (idle only), crash/hang cleanup. The design never lets IO stop on a bus that has taps except in deep-idle (off by default).

## 12. Migration plan from the current code

Principle: keep `AudioEngine`'s call sites. Introduce the bus behind a feature flag (`engine.bus = true`), keep the old per-app path until parity, then delete.

### 12.1 New files (proposed folder `FineTune/Audio/Bus/`)

| File | Contents |
|---|---|
| `BusKey.swift`, `BusPlan.swift`, `TapSpec.swift` | value types |
| `BusPlanner.swift` | pure planning, invariants I1 to I4, slot allocation, plan diff, rebuild reasons |
| `AudioHAL.swift` | protocol (`createTap`, `createAggregate`, `setTapList`, `createIOProc`, `start`, `stop`, `destroy*`, listeners) + `CoreAudioHAL` implementation extracted from `ProcessTapController` / `TapResources` |
| `BusController.swift` | state machine (8.3), generations, coordinator for cross-bus plans |
| `BusIO.swift` | resources of one generation + `BusIOContext` and the IOProc block |
| `BusCore.swift`, `BusGraph.swift` | persistent RT graph, snapshots, epoch reclamation |
| `AppStrip.swift`, `MixBus.swift`, `MasterChain.swift` | strip, mix, master |
| `LaneChain.swift` | evolved from `LaneProcessor` (delay ring, gain, channel mode, EQ, AutoEQ, loudness, AU chain, limiter) |
| `AUChain.swift`, `AUHost.swift`, `AUWatchdogWorker.swift`, `AUChainSettings.swift` | section 10 |
| `RTPrimitives.swift` | `TripleBuffer`, `SPSCRing`, epoch reclaimer, heartbeat helpers |
| `BusTelemetry.swift` | peaks, events, load meter |
| `AppStripHandle.swift` | facade implementing `ProcessTapControlling` |
| `BusWatchdog.swift` | pthread watchdog |
| `Tests` | section 13 |

### 12.2 Changed files

- `ProcessTapController.swift` (1967 lines): shrinks to the facade `AppStripHandle` API surface or is deleted at the end of the migration. Removed: `processMappedBuffers`, `processLaneBuffers`, `processAudioCallback`, secondary tap crossfade (`createSecondaryTap`, `performCrossfadeSwitch`, `promoteSecondaryToPrimary`, `performDeviceSwitch`, `performDestructiveDeviceSwitch`, output gate state machine except the 5 ms first-block fade), per-app master/device EQ processors. Moved: `planAggregate`, `buildAggregateDescription` (to `BusPlanner`/`CoreAudioHAL`), `inputStreamUsageFlags`, `disableHardwareInputStreams`, `createProcessTap`, `applyIOBufferIfSafe`.
- `AudioEngine.swift`: `taps[pid]` becomes `handles[pid]` (`AppStripHandle`); `ensureTapExists`, `ensureTapWithDevices`, `routeFollowsDefaultApps`, `handleDeviceDisconnected/Connected`, `activateOutputGroup` produce "desired state" instead of building taps; `tapInitialState`, `laneSettingsMap`, `prepareLanes`, `refreshAllLaneSettings` write to `ParamStore`; the health monitor reads per-bus heartbeats and per-slot expectations; `CrossfadeOrchestrator` and `CrossfadeState` are folded into the bus gate.
- `AudioProcessMonitor.swift`: emit process-object births/deaths with bundle IDs and the full process set (input of `BusPlanner`); keep system daemon filtering for the UI list only.
- `CrashGuard.swift`: also tracks taps. `OrphanedTapCleanup.swift`: new prefix.
- `TapResources.swift`: generalize to N taps (`[AudioObjectID]`), same teardown order.
- `BiquadProcessor.swift` / `EQProcessor.swift` / `AutoEQProcessor.swift` / `LoudnessCompensator.swift` / `LoudnessEqualizer.swift` / `SoftLimiter.swift`: kept; replace `nonisolated(unsafe)` flags with `Atomic`, replace the 500 ms deferred destroy with epoch reclamation.
- `LaneProcessor.swift`, `LaneLayout.swift`, `OutputGroup.swift`: `LaneLayout` kept as is; `LaneProcessor` becomes `LaneChain` (adds balance, AU chain, PDC delay term); `LaneSet` is replaced by the lane array inside `BusCore`.
- `SettingsManager.swift`: schema for AU slots (app/device/master), per-app/device balance, bus settings (fade length, buffer). Backwards compatible decoding.
- UI: AU chain editor, bus latency readout (IN-2), diagnostics (IN-3).

### 12.3 Kept unchanged

Device monitors, volume monitor, DDC, EQ math, AutoEQ parser/fetcher/manager, loudness math, URL scheme, HUD, shortcuts, group model, direct-app list logic, permission flow.

### 12.4 Phases (each one shippable behind the flag; ordered by reversibility)

1. Extract `AudioHAL` and `RTPrimitives`; `ProcessTapController` uses them (no behaviour change).
2. `BusPlanner` + tests (pure).
3. `BusCore` / `AppStrip` / `MasterChain` / `LaneChain` with offline-render tests; single bus, one device, no AU.
4. `BusController` + `BusIO` with the HAL simulator; then the real HAL on the built-in speaker. Group buses.
5. Rebuild machinery (8.3), process churn handling, crossfade.
6. Multiple buses, explicit routes, direct apps through the bus plan, performance mode.
7. Audio Units (10).
8. Watchdog, crash tracking, telemetry UI; remove the old path.

## 13. Test plan without hardware

All tests run in `FineTuneTests`; no audio device needed except where stated.

### 13.1 Pure logic (fast)

- `BusPlannerTests`: property tests on random routing/process/direct inputs: I1 (device disjointness), I2 (process partition), I3 (direct never included, always excluded in rest tap), slot stability across plans, plan diff minimality (identical plan gives no operation), debounce coalescing with a virtual clock (events inside 250 ms yield one plan), rebuild budget and settling mode.
- `BusPlanDiffTests`: which reasons require rebuild versus parameter push.
- PDC math tests: given strip/lane latencies, delays are non-negative, aligned, and ring capacity sufficient.
- `SlotMap` tests: trailing-buffer mapping with and without hardware input buffers (port of the existing regression test) and NULL `mData`.

### 13.2 Offline DSP (deterministic, no HAL)

Render `BusCore.process` with synthetic `AudioBufferList`s:
- Mix correctness: N sine strips against a reference sum (tolerance 1e-6), per-strip gain/balance ramps (no step larger than a bound), mute ramps to zero.
- Master and lane run once: count calls with a probe processor (N apps -> 1 master call per block, L lane calls).
- Delay: impulse through lane with user delay d and PDC p arrives at d + p samples exactly; delay change crossfade has bounded derivative.
- Silent-strip skipping keeps delay rings consistent (compare with skipping disabled).
- Block-size independence: render 4096 frames as one block and as 17 blocks of odd sizes: bit-identical (within float tolerance) output.
- Denormal test: decaying signal into EQ, runtime stays flat.
- Glitch detector: sine through a rebuild simulation; maximum sample-to-sample difference stays under a bound (second derivative metric).

### 13.3 Rebuild and lifecycle against a simulated HAL

`SimulatedHAL: AudioHAL` models measured behaviour with a virtual clock: create costs (M4), start-to-first-callback, TapList-set stall of 100 ms (M2), tap description immutability error (M3), independent IO phases (M5), device removal, rate change, errors injected by seed. It drives `BusController` plus `BusCore` through simulated IO cycles. Scenarios (each also run with randomized event times, thousands of seeds):

1. Cold start, rest tap only, then app birth during build.
2. Process births during `warming`, during `crossfading`, during `retiring` (coalesced into exactly one follow-up).
3. App re-route A to B with simultaneous crossfades.
4. Group member add/remove, clock removal, device disconnect during rebuild.
5. Sample-rate change during warm-up (new generation aborted, restart).
6. HAL errors at every step (tap create, aggregate create, ready timeout, start) -> always converges to a live bus or a reported failure; never leaks.
7. Watchdog: simulated frozen generation -> taps destroyed.
Invariants asserted after every event: live taps + aggregates equal the plan's expectation (no leak: `SimulatedHAL.liveObjects` empty after teardown), no process captured by two live taps outside an overlap window, at most 2 generations per bus, the output never has a block of silence longer than X ms while an input is non-silent (audio continuity metric), crossfade gains satisfy cos^2 + sin^2 = 1.

### 13.4 RT safety tests

- Allocation check: run `busCallback` 10,000 times on a dedicated thread with `malloc_logger` (libsystem_malloc hook) counting allocations on that thread; expected 0, including AU blocks with Apple's built-in AUs (`AUDynamicsProcessor`, `AUGraphicEQ`, `AUDelay`, `AUReverb2`).
- Lock check: ThreadSanitizer run of the concurrent test (main thread hammering parameters, snapshot swaps, plan changes while the IO thread loops), plus the epoch reclaimer stress (no use-after-free: ASan with poisoned frees).
- Static lint script (CI): fail if RT-marked files (`Bus/*RT*`, `AppStrip`, `LaneChain`, `MixBus`, `AUChain`) reference `DispatchQueue`, `Logger`, `os_log`, `NSLock`, `os_unfair_lock`, `print`, `String(`, `Array(` growth methods, `async`.
- Atomic/ordering model test: a small model checker style test enumerating interleavings of `tryEnter/leave`, gate phase, graph swap and epoch reclaim for two generations.

### 13.5 AU hosting tests (no UI)

- Instantiate Apple effects in process by `AudioComponentDescription` (`kAudioUnitSubType_Delay`, `GraphicEQ`, `DynamicsProcessor`, `Reverb2`, `Distortion`), render offline through `AUChain`, compare to direct `AUAudioUnit` render (bit exact for a single AU).
- Latency: render an impulse through a latency-reporting AU (e.g. delay AU with a fixed delay/linear-phase setting), verify measured group delay equals `au.latency` within 1 frame; verify PDC aligns two strips.
- `fullState` round trip: set parameters, save, new instance, restore, compare parameter values and rendered output.
- Format change: allocate at 44.1, then re-allocate at 48 kHz, render, no error.
- Fault injection: a test `AUAudioUnit` subclass (registered with `AUAudioUnit.registerSubclass`) that (a) sleeps 3x the cycle, (b) returns an error, (c) writes NaN, (d) allocates in render. Expect timeout bypass, error bypass, NaN sanitation (clamp and bypass), and detection by the malloc probe.
- Clone test: duplicate an instance via `fullState`, mirror a parameter change, verify both outputs match.
- Out-of-process: instantiate with `.loadOutOfProcess` an Apple AU and render in watchdog mode; kill the host service process (`kill -9` of the AU service PID found by name) and verify bypass without IO thread stall.

### 13.6 Static data

Golden JSON of `BusPlan` for scripted scenarios (guitar scenario: AmpliTube -> UMC202HD never appears in any plan; group of speakers + jack; app routed to Bluetooth) to catch regressions in review.

## 14. Hardware experiments still needed

Doable on this Mac now (built-in speakers only) unless noted. Each lists the decision it unlocks.

| ID | Experiment | Hardware | Pass criteria | Decides |
|---|---|---|---|---|
| E1 | Added latency loopback: play a click through (a) direct path, (b) a bus path with the rest tap, record both with a microphone close to the speaker or with a loopback cable; buffers 256/512 (and 128 on a device that allows it); drift compensation on/off | built-in + mic (or jack loopback later) | measure H in cycles; bus equals per-app aggregate | whether H is 1 or 2, drift setting default |
| E1b | In-place `TapList` change while a click train plays: record the output | built-in + mic | gap length and whether tapped processes leak during the stall | whether the idle fast path (8.3) is safe |
| E2 | Rebuild frequency log: ship a counter build that logs process-object births/deaths and reasons over a week of normal use (Chrome/Safari tabs, Music, Slack, Zoom, DAW) | any | numbers for 8.2 | pre-registration worth |
| E3 | `bundleIDs` + `processRestoreEnabled` taps: create a tap by bundle ID before the app runs, launch the app, verify capture from the first sample; relaunch; helper processes (Chrome helpers have separate bundle IDs); exclusion by bundle ID in a rest tap | built-in | capture starts with no HAL change and no leak | whether pre-registration replaces rebuilds |
| E4 | Tap timeline comparison of two generations with a noise source: cross-correlate tap content by `inInputTime.mHostTime` for drift on/off (M9 only managed a periodic tone) | built-in | offset below 1 ms | crossfade length, comb effect |
| E5 | Input buffer order: confirm that tap `k` of the TapList is input buffer `count - N + k`; check `kAudioAggregateDevicePropertySubTapList` order and stream owners; with a duplex USB device (hardware inputs first) | built-in now, USB interface later | order stable across in-place changes and rebuilds | `SlotMap` rule |
| E6 | Drift compensation latency/quality for device-scoped taps vs mixdown taps | built-in; USB/BT later | no audible artifacts, latency difference quantified | per-tap drift defaults |
| E7 | Remove a sub-device from a running non-stacked aggregate (unplug jack device/USB DAC/BT off): does IO continue, stall, or die; `FullSubDeviceList` in-place gap | jack device or USB later | behaviour class | 9.6 reaction speed |
| E8 | Two aggregates, same two devices (speakers + jack/USB): phase and drift between generations over 30 min; confirm HAL sums outputs without clipping logic issues | speakers + second device | stable | overlap crossfade for groups |
| E9 | Out-of-process AUv2 hosting with `.loadOutOfProcess`; AUv3 extension crash behaviour; render deadline behaviour under `kill -9` of the plugin host; watchdog worker overhead per cycle | built-in | bypass without missed deadline | 10.1, 10.6 defaults |
| E10 | Rate change on built-in (Audio MIDI Setup 44.1 -> 48) while the bus plays; the same on USB; BT A2DP <-> SCO (start a call) | built-in now; USB, BT later | recovery time, no crash | 9.8, 9.9 timing |
| E11 | Guitar safety re-test: UMC202HD running with AmpliTube while the bus rebuilds repeatedly: no change of rate/buffer, round-trip latency unchanged (spec T6), no mic prompt | UMC202HD | zero change | I3/I4 confirmation |
| E12 | CPU: 8 strips + master EQ + 2 lanes + 3 AUs at 128/256/512; deadline margin | built-in | below 45 % of cycle | default buffer, AU limits |
| E13 | Device-stream tap scoping: with a second device present, an app outputting to it is not captured by a tap scoped to the speaker stream and keeps playing untouched | speakers + second device | no capture, no mute | structural guitar guarantee |
| E14 | Idle/leak: stop IO on a bus with a tap and play a sound: confirm it plays unprocessed (the leak that forbids idle stop) and measure time to restore | built-in | confirm | deep idle policy |
| E15 | Headphone jack on the same built-in codec: do speakers and jack play simultaneously as separate sub-devices (spec T1/T2) | jack plug | yes | whether group buses exist for the built-in pair |

## 15. Rejected alternatives

| Alternative | Why rejected |
|---|---|
| Edit the tap list in place for every change | 87 to 110 ms stall of the whole bus [M2], audible. Kept only for the silent-bus fast path. |
| Spare slot taps re-pointed to new processes | Tap description immutable [M3]. |
| Sample-exact ownership handoff between generations (one persistent DSP core, switch at a cycle boundary) | Two aggregates on one device have independent cycle phase [M5] and slightly different tap timelines [M9]; a hard handoff would repeat or skip up to a cycle of samples. It would have kept AU instances and reverb tails, which is attractive; revisit if an experiment shows a shared lattice with drift OFF on specific devices. |
| Stop IO when idle | Leaks unprocessed audio for the restart time (46 to 90 ms start [M4]). |
| Using tap autostart on the bus | Blocks `AudioDeviceStart` until a tapped process makes sound, stalling rebuilds. |
| One bus per app-device pair with shared AU instances | Stateful effects would again process each app separately. |
| Global tap + per-app separation in software | Per-app volume/meter needs separate streams; the HAL gives no per-process split of a global tap. |
| One aggregate holding apps of different devices | Violates I1/I3 and could touch devices outside the bus. |
| Interleaved-to-planar everywhere | Larger rewrite of biquad code; convert only at AU chain boundaries. |

## 16. Appendix: probe results (this Mac, 2026-11-30)

Probe sources and outputs are in `probe/` (`taplist.swift`, `tapdesc.swift`, `tapdesc2.swift`, `build.swift`, `phase.swift`, `buf.swift`, `join.swift`). Each probe uses private unmuted taps, an aggregate of the default output only, and writes zeros, so no audible change and no device outside the default output was touched. Built-in speaker temporarily ran a probe IOProc; hardware buffer size stayed 512.

taplist (aggregate with 1 to 3 global unmuted taps, 44.1 kHz, 512 frames):

```
settable TapList: true   SubTapList: false   FullSubDeviceList: true   Composition: true   Main: true   Clock: true
add tap2:           set err=0 setTime=23.4ms inBuffers=2 maxGap=110.3ms (callbacks in first 60 ms: 2)
add tap3:           set err=0 setTime=36.2ms inBuffers=3 maxGap= 86.8ms
remove tap2:        set err=0 setTime=13.6ms inBuffers=2 maxGap= 87.0ms
remove all but tap3 set err=0 setTime=16.6ms inBuffers=1 maxGap= 92.7ms     (normal cycle 11.7 ms)
```

tapdesc: `set kAudioTapPropertyDescription` -> 560492391 (`!hog`) for unchanged and changed descriptions, in a running aggregate and standalone; description read returns processes, mixdown flag, mute behaviour.

build (create taps / create aggregate / create IOProc / start / first callback after start):

```
N=1 : 3.0 / 19.0 / 23.2 / 45.8 / 8.6 ms    teardown 4.8
N=4 : 14.1 / 38.7 / 15.7 / 78.4 / 15.0     teardown 13.1
N=8 : 23.9 / 62.1 / 18.0 / 31.4 / 11.1     teardown 17.6
N=16: 101.8 / 109.1 / 22.7 / 89.9 / 15.3   teardown 58.6
```

phase (two aggregates, same device): B minus nearest A callback 4.18..4.41 ms; -5.27..6.39 ms (aggregate lattices drift relative to each other within the run in that case); -5.79..5.83 ms; 3.24..3.47 ms. One earlier run was exactly aligned (identical `mSampleTime` and host time, offset about 0.02 ms). Output minus input sample time 1024 frames at 512.

buf: hardware 44100 Hz, buffer 512, output latency 12048 frames, safety 0, range 14..1024. Aggregate buffer requests: 512 -> 512 (delta 1024), 256 -> 256 (delta 512), 128 -> 256 (clamped), hardware stays 512.

join: two taps of one process in two aggregates, same-cycle blocks not bit identical; best-fit lag about 28 frames with tap drift OFF, about 1 frame with ON (tone, ambiguous by the 100-frame period).

Sources used for [W] items:

- https://developer.apple.com/forums/thread/798941 (TapList sample targets the tap instead of the aggregate)
- https://developer.apple.com/forums/thread/825780 (all-zero buffers, must recreate tap and aggregate)
- https://developer.apple.com/forums/thread/806799 (device-stream tap attenuation)
- https://developer.apple.com/forums/thread/784955 (tap creation illegal-operation error)

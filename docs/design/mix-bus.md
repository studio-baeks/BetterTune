# BetterTune Mix Bus: Final Design (shared bus aggregate, hardened)

Status: design, no repository changes. Date: 2026-11-30. Target: macOS 26+ (this Mac: macOS 27.2.1, MacBook Air M2, built-in speakers only).
Base: design-2 (one aggregate per bus, one IOProc, strips + one master + lanes inside the callback). Grafted: design-1 (sentinel, containment types, epoch reclamation, AU offload pipeline, callback-schedule simulator, tail handling), design-3 (C shim for the render block, latency-matched bypass, quarantine file, pid-aware sweep, degradation ladder, ClaimPlanner-style property tests, "listed apps only" mode).

Evidence tags: [H] SDK headers, [M] measured on this Mac on 2026-11-30 (probes and raw output in `probe/`, `probe/out2.txt`), [C] BetterTune/FineTune code, [I] inference that an experiment must confirm (section 14), [W] Apple Developer Forums.

Contents

0. Decision record and flaw resolution
1. Facts the design rests on
2. Architecture, bus model, invariants
3. Tap taxonomy (device-stream taps only)
4. Audio thread data flow
5. Threading, lock-free structures, C shim
6. Latency budget (quantified)
7. Membership changes and glitch-free rebuild
8. Lifecycle for every event
9. Audio Unit hosting (app strip, device lane, master)
10. Failure handling and crash safety
11. FineTune feature preservation
12. Incremental implementation plan
13. Feature flags and rollback
14. Hardware experiments and pass criteria
15. Rejected alternatives and residual risks

## 0. Decision record and flaw resolution

### 0.1 Shape

One private non-stacked aggregate per bus. Sub-devices = the bus's output devices (clock first). Sub-taps = one device-stream tap per app slot plus one "rest" tap. One IOProc (queue NULL) does: per-app strips (volume, boost, balance, app EQ, app AU chain, leveler, VU) -> ONE sum -> master chain (master EQ, master AU chain, master leveler) ONCE -> per-device lanes (trim, channel mode, polarity, balance, device EQ, AutoEQ, loudness compensation, device AU chain, limiter, delay) ONCE per device. Stateful effects therefore act on the mix, CPU cost of master and device effects is independent of the number of apps, and there is no extra IO cycle versus today.

Why this base: it is the only candidate whose mechanism is consistent with the measurements on this Mac (tap descriptions are immutable [M3], in-place tap list edits stall 87 to 110 ms [M2], same-device aggregates have unrelated phase [M5]). The ring-bus (design-1) pays at least 0.25 and realistically 1.25 IO cycles and rests on a phase-stability assumption that M5 contradicts. The slot-pool (design-3) rests on live tap description rewriting, which M3 shows is impossible.

### 0.2 How every flaw raised by the judges is resolved

| Flaw (source) | Resolution in this design | Section |
|---|---|---|
| Explicit routes use `stereoMixdownOfProcesses`, capturing and muting the app on every device, which breaks the guitar/DAW guarantee (design-2, both judges) | Mixdown and unscoped taps are forbidden outright. Every tap is a device-stream tap scoped to a "capture source device" that must be in the user's processed set. An app's output to any other device (UMC202HD) is structurally never captured. A `CaptureSourceUID` / `BusMemberUID` type system plus an HAL write guard make this a compile-time and runtime property. | 2.3, 3 |
| Every membership change needs a second aggregate: 100 to 340 ms build, double CPU, cloned AU instances, cut reverb tails (design-2) | Rebuild stays the only correct mechanism [M2, M3] but is made rare and cheap: rest tap absorbs new processes without any HAL change; debounce + coalescing + budget; bundle-ID taps (experimental); tail-aware deferral; state transplant for biquad/leveler state so warm-up shrinks; AU rendezvous path for expensive plugins; opportunistic silent switch (hard cut inside a quiet window instead of a crossfade). | 7 |
| Crossfade between two unrelated phases combs (design-2) | Prefer the silent-window hard switch (no comb possible); forced 40 ms equal-power fade only after a timeout. Comb magnitude is measured by E4. | 7.3 |
| Idle in-place TapList edit can leak raw audio for about 100 ms (design-2) | Default OFF. It becomes available only after E1b passes with a numeric leak bound. | 7.5 |
| Timed wait on the IO thread for out-of-process AUs blocks the IOProc up to 60% of a cycle per timeout, wake-ups cost 20 to 60 us (design-2) | Replaced by design-1's offload pipeline: the IOProc never waits. One-block pipeline on offloaded chains only, dry substitution with a latency-matched dry path, PDC includes the block. | 9.6 |
| Added latency "as small as possible" (design-1 fails) | 0 extra IO cycles in steady state versus the current per-app path. Only user-chosen things and offloaded-AU chains add latency, all quantified. Cross-app PDC is NOT applied (it would add latency to apps without plugins). | 6 |
| One IOProc = one fault domain; a stalled bus mutes everything (design-2/3) | Sentinel pthread (design-1) fails open within about 400 ms by destroying the generation's taps. Offload pipeline removes the most likely stall (out-of-process plugin). Degradation ladder to the legacy per-app engine. | 10 |
| Live tap description rewrite is impossible (design-3 fatal flaw) | Not used. No parked slots, no handover cancellation, no catch-all exclusion edit. | 15 |
| Unmeasured assumptions (E1 to E3 of design-1, E1/E2/E6 of design-3) | Every [I] item maps to an experiment with a numeric pass criterion, and the design degrades safely when it fails. | 14 |
| Overlapping device sets unsupported (design-2) | Kept as an explicit v1 rule with UI messaging, not silently ignored. | 2.2 I1 |
| No runtime fallback to the legacy engine (design-2) | Ladder L0 to L5, legacy engine kept behind a flag and as runtime level L4. | 10.4, 13 |
| Per-app state lost across rebuild (design-2) | `AppDSPState` is keyed by app identity in `ParamStore`; a rebuild clones it and transplants filter and envelope state from the old core. | 7.4 |
| Orphan sweep by prefix kills a second instance's aggregates (current code, design-3 finding) | pid-aware names `BetterTune-bus-<pid>-<bus>-g<gen>`, swept only if `kill(pid,0)` fails. | 10.3 |

## 1. Facts the design rests on

Measured on this Mac (probe sources and raw output in `probe/`, `probe/out2.txt`):

| # | Fact | Consequence |
|---|---|---|
| M1 | `kAudioAggregateDevicePropertyTapList` is settable on a running aggregate; same IOProcID keeps being called; `mNumberBuffers` changes live. | In-place edit possible. |
| M2 | Each in-place tap list change stalls callbacks for 87 to 110 ms; the set call blocks the caller 13.6 to 36.2 ms. | In-place edit is audible on a playing bus. Idle-only, default off. |
| M3 | A tap's description is immutable. `kAudioTapPropertyDescription` reports settable, but a set returns `!hog` (560492391), even with an identical description. | No spare slots to re-point. A process-list or exclusion-list change means a new tap object, hence a new generation. |
| M4 | Bus build cost: N=1 about 100 ms to first callback; N=4 about 160 ms; N=8 about 150 ms; N=16 about 340 ms. Teardown 5 to 59 ms. | Rebuild is affordable when hidden by make-before-break. |
| M5 | Two aggregates on the same device have unrelated callback phase (up to about 5.8 ms of an 11.6 ms cycle) and unrelated `mSampleTime` lattices. | No sample-exact handoff between generations. No shared-phase ring bus. |
| M6 | `inOutputTime.mSampleTime - inInputTime.mSampleTime` equals exactly 2 IO buffers. | The tap hop is 1 or 2 cycles (E1 decides); the bus keeps it, it does not add to it. |
| M7 | The aggregate's buffer size is settable independently of the hardware (256 honored, 128 clamped to 256, hardware stayed 512). | Latency numbers must use the read-back value; hardware buffers are never written. |
| M8 | Private taps and aggregates on the default output work from this terminal without a prompt; several taps/aggregates on one device coexist. | Overlap of two generations is feasible. |
| M9 | Two taps on the same process in two aggregates are not bit identical; relative offset up to a fraction of a millisecond (about 28 frames with drift off). | Crossfade can colour slightly; measured by E4. |

From headers [H]: `CATapDescription` initialisers (`initWithProcesses:andDeviceUID:withStream:`, `initExcludingProcesses:andDeviceUID:withStream:`), `bundleIDs` and `processRestoreEnabled` (macOS 26), `muteBehavior = .mutedWhenTapped` (audio reaches hardware unless the tap is being read), `kAudioAggregateDeviceTapAutoStartKey` (blocks `AudioDeviceStart` until a tap receives audio), `kAudioDevicePropertyIOProcStreamUsage`, `kAudioDevicePropertyIOThreadOSWorkgroup`, `kAudioAggregateDeviceIsStackedKey`.

From code [C]: today one tap + one aggregate + one IOProc per app, `mutedWhenTapped`, secondary-tap crossfade for device switches, `processLaneBuffers` already shows the strip -> master -> lanes order, `LaneProcessor` has Atomic parameters and a crossfaded delay ring, `CrashGuard` tracks aggregates only, `OrphanedTapCleanup` sweeps by prefix.

## 2. Architecture, bus model, invariants

### 2.1 Diagram

```
                              MAIN ACTOR (control plane)
 AudioEngine --desired state--> BusPlanner --[BusPlan]--> BusController(bus)   (state machine)
      |                              |  pure                 |
      v                              v                       v
 ParamStore (settings, AU slots) -> BusCore (persistent RT graph)   BusIO generation g (HAL resources)
                                        ^                              taps[0..N-1], aggregate, IOProc
                         snapshot swap / atomics / SPSC rings

                     HAL IO THREAD (one per live generation, queue NULL)
  IOProc(gen g):
    heartbeat; gate (warm / live / retiring); epoch observe
    per sub-block (<= maxFrames 4096):
      for slot s: ingest tap buffer -> strip[s]: ramp(vol*boost*mute) -> balance -> app EQ
                  -> app AU chain -> leveler -> VU -> mix +=
      rest strip: same type ("System")
      master: gain -> master EQ -> master AU chain -> master leveler          (once)
      for lane l: copy mix -> trim/channel/polarity/balance -> device EQ -> AutoEQ
                  -> loudness comp -> device AU chain -> limiter -> delay(user + PDC) -> out buffer

 Aggregate "BetterTune-bus-<pid>-<bus>-g<gen>" (private, non-stacked, no tap autostart)
   sub-devices: [clock, member2, ...]    sub-taps: [rest, app1, app2, ...] (device-stream scoped)
```

### 2.2 Bus model and invariants (enforced by `BusPlanner`, asserted in debug, checked in `SimulatedHAL`)

Bus examples for the user's machine:

| Bus | Devices | Apps |
|---|---|---|
| B0 "system" | active group (speakers + jack, clock = speakers) or just the default device | everything that follows the default output, except direct apps |
| B1 | one device D (e.g. Bluetooth) | apps explicitly routed to D |
| B2 | ad-hoc set {D1, D2} | apps explicitly routed to the set |
| none | UMC202HD | AmpliTube and other DAWs: never captured, never in a plan |

- I1 Device disjointness. A physical device belongs to at most one bus. Equal sets share a bus. An overlapping but different set is rejected with a UI message (v1). A masked per-lane send is a documented later feature.
- I2 Process partition. A process is read by at most one live tap across all buses, except during one bus's own rebuild overlap window. The rest tap of every bus excludes every process owned by an app slot of any bus and every direct process.
- I3 Direct apps never appear in an include list and are always in every rest tap's exclusion list.
- I4 No hardware writes outside the bus: no sample rate, buffer, hog or input power change on a device that is not a sub-device of a live bus. Aggregate buffer size is not a hardware write [M7]. Interface-class members (USB/Thunderbolt) get no buffer request at all.
- I5 No unscoped tap exists in the codebase. Constructors for mixdown/global taps are not callable from bus code (section 2.3).
- I6 Never two engines on one process: legacy per-app taps and bus taps are mutually exclusive per process (mode switch tears one down before building the other).

### 2.3 Containment by types (graft from design-1 and design-3)

- `BusMemberUID` is a wrapper that only `BusPlanner` can mint. Every `AudioHAL` write method (`setIOBuffer`, `setNominalRate`, `setStreamUsage`, `createAggregate(subDevices:)`) accepts `BusMemberUID`, never `String`. Writing to a non-member device does not compile.
- `CaptureSourceUID` is the device whose output stream a tap is scoped to. `BusPlanner` mints it only for (a) the clock device of the bus the app belongs to, or (b) the current default output device when it is not in the user's "protected devices" set (interfaces the user marked, plus any device that is not a system-default candidate). A tap is read-only with respect to the source device (tap creation does not write device properties).
- `SimulatedHAL` and the HAL driver (`CoreAudioHAL`) record every property write with its target device; a test and a debug assertion check `writtenDevices ⊆ busMembers`.
- Performance mode and "listed apps only" mode (section 3.3) are expressed as plans, so the guarantee is the same code path.

## 3. Tap taxonomy (device-stream taps only)

| Tap | Constructor | Scope | Mute | Used for |
|---|---|---|---|---|
| App tap | `CATapDescription(processes:, deviceUID: source, stream: s)` | only that app's audio going to the source device stream | `.mutedWhenTapped` | per-app strip, for apps following the source (default) device |
| Rest tap | `CATapDescription(excludingProcesses: owned+direct, deviceUID: source, stream: s)` | everything else going to the source device stream | `.mutedWhenTapped` | system sounds, notifications, new processes, helper processes not yet attached to an app |
| Bundle tap (experimental, E3) | as above with `bundleIDs` + `processRestoreEnabled = true` | an app's past and future processes | `.mutedWhenTapped` | pre-registered slots that survive relaunch without a rebuild; falls back to process-ID taps |

Forbidden (I5): `stereoMixdownOfProcesses`, `initStereoGlobalTap*`, any tap without a device scope.

### 3.1 Explicit routes (B1, B2) without mixdown taps

An app routed to bus B1 (device D) while it plays on the default device S: its tap is scoped to S's stream (the device the app actually plays on), the aggregate of B1 holds D as sub-device and that tap in its tap list. The app is muted only on S (it would otherwise play twice) and rendered on D. Output of the same app to any other device is untouched. Drift compensation on for that tap (S and D clocks differ), cost measured by E6.
Whether a tap scoped to a device that is not a sub-device of its aggregate works is unverified [I, E16]. Fallback: add S as a stream-disabled sub-device (the "clock sub-device K" idea from design-1; S is already the source the app plays to, so no new device is touched; verified side-effect free by E16b) or route explicit apps through a second bus aggregate whose clock is S and whose lane writes D.

If an app plays to a device that is neither S nor any bus member (AmpliTube -> UMC), it has no eligible source: it is classified `.external` and never tapped.

### 3.2 System sounds and new processes

The rest tap captures them with no HAL change. They get master + lane processing immediately (no raw leak of the first 0.2 to 0.5 s, FineTune issue #170). Daemons are filtered from the app list for the UI only. A "system sounds gain" applies to the rest strip as a whole (cannot split system sounds from other unowned processes; documented). GR-7 "include system sounds off" is a plan change: rest tap additionally excludes system daemons.

### 3.3 "Listed apps only" mode (graft from design-3)

Per bus: `restTap = off`. Unlisted apps and system sounds play raw on hardware, never muted, never delayed. Intended for users who drive a protected device through the default output and want zero interference. Master/lane processing then affects listed apps only (UI states it).

### 3.4 Slot allocation

A slot is bound to an app identity (persistence identifier), not to a process. `SlotMap` of a generation: tap list position `k` of `N` -> `inputs[count - N + k]` (trailing buffers; hardware input streams, disabled by stream usage, come first; E5 verifies). Slots exist for apps that are configured or have produced audio recently (LRU 24); beyond `MAXSLOTS = 32` the remaining apps stay in the rest strip.

## 4. Audio thread data flow

### 4.1 Callback skeleton (RT safe)

```swift
func busCallback(ctx: UnsafeMutablePointer<BusIOContext>, inList, outList, outTime) {
    let core = ctx.pointee.core                               // raw pointer, no ARC
    core.pointee.heartbeat.store(mach_absolute_time(), ordering: .relaxed)
    guard core.pointee.tryEnter() else { zero(outList); return }   // CAS, never blocks
    let g = core.pointee.graph.load(ordering: .acquiring)          // epoch RCU snapshot
    core.pointee.epochSeen.store(g.pointee.epoch, ordering: .releasing)
    applyGate(ctx)                                              // warm / live / retire, per generation
    zero(outList)
    var off = 0
    while off < frames {
        let n = min(maxFrames, frames - off)
        mix.clear(n)
        for s in 0..<slotCount { strip[s].process(tapBuffer(inList, slotMap[s]), off, n, into: mix) }
        master.process(mix, n)
        for l in 0..<laneCount { lane[l].render(mix, n, into: outList, route[l], off) }
        off += n
    }
    core.pointee.leave()
}
```

Rules: no allocation, locks, logging, ObjC or ARC. Final classes in preallocated `ContiguousArray`s accessed through unmanaged pointers. `Atomic` from `Synchronization` for every cross-thread scalar (`.relaxed` parameters, `.acquiring/.releasing` for pointers and flags). FTZ/DAZ at entry. Fixed capacities: `MAXSLOTS = 32 + rest`, `MAXLANES = 8`, `MAXAU_PER_CHAIN = 8`, `maxFrames = 4096`.

### 4.2 Strip

`tap (N ch) -> stereo-ize -> ramped gain (volume*boost*mute*gate) -> balance (equal-power) -> app EQ -> app AU chain -> per-app leveler -> VU peak -> mix +=`. A strip with silent input (below -90 dBFS for 2 blocks, ramp settled, AU tails elapsed) is skipped but keeps feeding silence to its rings. No cross-app delay alignment (section 6.4).

### 4.3 Master (once per bus per block)

`master gain/mute -> master EQ -> master AU chain -> master leveler`. Loudness compensation is NOT here: it depends on each device's listening level and stays in the lane.

### 4.4 Lane (once per device per block)

`copy of mix -> trim x volume x mute/solo -> channel mode -> polarity -> balance -> device EQ -> AutoEQ -> loudness compensation -> device AU chain -> limiter -> delay line (user delay + PDC) -> aggregate output buffer`. The limiter sits before the delay so its envelope is independent of delay changes. The per-app limiter of FineTune is dropped; the lane limiter protects the output (documented behaviour change; loudness compensation now follows the mix).

### 4.5 Load meter

`busy/cycle` via two `mach_absolute_time()` reads per callback, EMA over 64 blocks. EMA > 0.45 for 2 s: request a larger aggregate buffer (never the hardware buffer) and warn. EMA > 0.85: auto-bypass the heaviest AU chain. `kAudioDeviceProcessorOverload` listener counts overloads.

## 5. Threading, lock-free structures, C shim

| Thread | Does | Never does |
|---|---|---|
| Main actor | settings, UI, `BusPlanner`, `BusController` state machine, AU UI | blocking HAL calls (5 to 100 ms [M4], 14 to 36 ms for a TapList set [M2]) |
| `bus-hal` serial queue (utility) | all HAL mutations: create/destroy/start, AU instantiate and allocate, `waitUntilReady`. One queue globally so ordering across buses is total. | RT work |
| HAL IO thread, one per live generation | `busCallback` | allocation, locks, logging, ObjC |
| AU offload worker (per offloaded chain), joined to the bus IO workgroup | renders out-of-process/untrusted AUs | UI, allocation after setup |
| Sentinel pthread (not GCD, no main dependency) | 100 ms heartbeat poll, fail-open (section 10.2) | touches DSP state |
| Telemetry reader (main timer) | 30 Hz only while UI visible, 2 s slow poll | allocation on RT side |

Parameters main -> RT: scalars as `Atomic<UInt32>` float bit patterns; coefficient sets as atomic pointer swap; structured parameters (EQ band arrays, chain layouts) via `TripleBuffer<T>` of fixed-size POD; structural commands via `ParamMailbox` (SPSC ring, main -> RT) with an RT -> main SPSC event ring (64 fixed 32-byte records, drop-newest, counted).

Reclamation: epoch RCU. `BusGraph` (POD: active slots, chain layouts, route table) published with release; RT stores `epochSeen`; main frees retired entries with `epoch < min(epochSeen of live generations)`. A generation with no callback for 1 s is ignored. Replaces FineTune's 500 ms timed deferred frees.

Ownership: the IOProc block captures an `Unmanaged<BusCore>` inside a `BusIOContext` allocated with `UnsafeMutablePointer.allocate`, freed only after `AudioDeviceDestroyIOProcID` returns. No `[weak self]` in the block.

C shim (graft from design-3): `AURenderShim.h/.c` (a tiny C target in the Xcode project) stores the `AURenderBlock` and the pull block in a C struct and exposes `bt_au_render(ctx, flags, ts, n, bus, abl)` through a function pointer. Swift RT code never loads or retains a block object, so no ObjC message and no ARC traffic happen on the IO thread.

## 6. Latency budget (quantified)

### 6.1 Added latency of the bus path versus today

Everything (sum, master, lanes, per-app strips) runs inside the one IOProc of the generation. Let H = the tap hop, the latency of the capture-and-re-render path against an app's direct hardware path. H is 1 IO cycle by the FineTune maintainer's estimate and 2 cycles by the `mSampleTime` structure measured here [M6]; E1 decides. Today's per-app path pays H; the bus path pays the same H.

| Component | Today (one aggregate per app) | Bus |
|---|---|---|
| Tap hop | H | H |
| Sum of N apps | none | 0 cycles |
| Master chain | per app, 0 | 0 |
| Lane chain | 0 + user delay | 0 + user delay + AU PDC |
| Rebuild warm-up / crossfade | none steady state | none steady state |
| Added by the bus relative to today | | 0 IO cycles |

Absolute value of one and two IO cycles (cycle = frames / rate):

| IO buffer (frames) | 44.1 kHz, 1 cycle | 44.1 kHz, 2 cycles | 48 kHz, 1 cycle | 48 kHz, 2 cycles |
|---|---|---|---|---|
| 128 | 2.90 ms | 5.80 ms | 2.67 ms | 5.33 ms |
| 256 | 5.80 ms | 11.61 ms | 5.33 ms | 10.67 ms |
| 512 | 11.61 ms | 23.22 ms | 10.67 ms | 21.33 ms |

The user-facing statement: apps in a bus pay H (the same as in FineTune today); direct and external apps pay 0. Note [M7]: a requested 128 frames is clamped to 256 on the built-in speaker, so the 128 row is reachable only on devices whose range allows it; read the value back and display that.

### 6.2 What does add latency (all opt-in or visible)

| Source | Added | When |
|---|---|---|
| Offloaded AU chain (out-of-process/untrusted, section 9.6) | exactly 1 IO cycle on that chain only (table above, 1-cycle columns) | per chain; app chain affects that app only, master affects the whole bus |
| Inline AU | plugin-reported latency only | always |
| Lane user delay | user value | user |
| Lane PDC | `max_l(Ld) - Ld[l]` on the faster lanes, 0 on the slowest | only with device AU chains |
| Aggregate buffer larger than before (load meter reaction) | one cycle difference | only under overload |
| Rebuild | none on the playing generation | n/a |

### 6.3 Comparison point

The ring design (design-1) costs +1.25 cycles (3.3 to 14.5 ms) on every processed app by construction; this design costs 0 extra cycles. That is the reason the shared aggregate was chosen over the ring bus.

### 6.4 PDC rules

- App chains: latency delays only that app. No pre-sum alignment across apps (design-2's pre-sum alignment is removed: it would delay plugin-free apps and add latency for nothing; apps are independent sources). The UI shows per-app plugin latency.
- Master chain latency `Lm` applies to the whole bus and is displayed (`H + Lm + ...`).
- Lanes: `delay[l] = userDelay[l] + (max_l Ld - Ld[l])`; ring capacity = `max(userDelay + pdc) + 250 ms`; the existing 20 ms crossfaded delay change hides latency steps. A user-bypassed AU keeps its latency in the budget (latency-matched dry path) so toggling bypass neither combs nor re-aligns lanes; removing it re-aligns with the delay crossfade.
- Hardware sub-device latency is aligned by the aggregate itself (spec DL-5); AU latency is invisible to the HAL, hence the lane term.
- Total reported latency per bus (UI IN-2): `H + Lm + max Ld + userDelay (slowest lane)` plus offload cycles.

## 7. Membership changes and glitch-free rebuild

### 7.1 What requires a new generation

A change of the SET of taps (new or dead owner process of a slotted app, new slot, exclusion list change from a direct-list edit or auto-direct, route change, group/device set change) and any format change. Not a change: play/pause, volume, mute, EQ, AU edits (graph snapshot), delay, a browser tab starting audio when audio lives in one persistent audio process [I, E2], system sounds (rest tap).

### 7.2 Frequency (estimate, replaced by data in E2)

Tens per day at most, bursty at app launches (browser audio service once, video-call helpers 2 to 6, games or DAW launches 2 to 10 within seconds). Telemetry counts `rebuild.reason`. The design does not depend on the estimate: every rebuild is hidden, budgeted and coalesced.

### 7.3 Rebuild state machine (make before break)

```
live(g) -> building(g+1): createTaps -> createAggregate -> waitReady(2 s) -> createIOProc
           -> disable hw inputs -> set aggregate buffer -> clone BusCore from ParamStore
           -> transplant state -> instantiate/clone AUs -> start IO (gate = SILENT_WARM)
warming(g+1): renders with output gain 0 on live input
              W = max(150 ms, max lane delay + PDC, min(2 s, max AU tail/settle))
switching:    pick the moment (below), then
retiring(g):  gate 0, wait 2 cycles, stop, destroy proc, aggregate, taps (TapResources order)
live(g+1)
```

Switch moment, in order of preference:
1. Silent-window hard switch: wait for a block where the old generation's mix is below -60 dBFS for 20 ms and no AU tail is active; switch gates in one block (new = 1, old = 0). No comb, no crossfade. Window timeout 1.0 s for urgent rebuilds, 10 s for idle-priority ones.
2. Forced equal-power crossfade F = 40 ms (settable 20 to 100) after the timeout. Phase differs by up to one cycle [M5] and tap timelines by a fraction of a millisecond [M9]; comb is sub-millisecond, inaudible on program material, visible in a null test (E4).

During the overlap the same process is read by both generations' taps (both muted-when-tapped), so there is no raw leak. I2 is relaxed only here, only within one bus. Overlap length: W + switch wait + 2 cycles.

### 7.4 State continuity across a rebuild

- `AppDSPState` (volume, boost, balance, EQ, leveler, AU slot descriptors) lives in `ParamStore` keyed by app identity (graft from design-1), so a new core re-binds by identity.
- State transplant: at clone time the old core is asked (one `ParamMailbox` command handled inside its own callback) to copy biquad delay lines, leveler envelope, limiter envelope and ramp positions into a preallocated mailbox; the new core initialises from it. Warm-up for these then needs only a few blocks; W is dominated by delay-ring prefill and AU settle.
- Delay rings: prefilled by warm-up (output stays muted until full).
- AU instances: section 9.7. Reverb/delay tails are not cut when the switch happens in a silent window; they are cut in the forced-fade case (documented), and non-urgent rebuilds are deferred while a tail is active (up to the 10 s idle deadline).

### 7.5 Reducing and batching rebuilds

1. Debounce and coalesce: process-list events open a 250 ms window; one `BusPlan` results. A bus already building finishes first; later events merge into exactly one follow-up plan.
2. Rest tap first: a new process is captured immediately by the rest tap, so the rebuild is not urgent. It starts at once if the new app has persisted non-default settings (volume, EQ, AU chain, route); otherwise on idle (all slots below -60 dBFS for 300 ms) up to a 10 s deadline.
3. Bundle-ID taps and bundle-ID exclusion for the rest tap (experimental, flag `bus.bundleTaps`, E3): relaunch of a known app causes no rebuild.
4. Keep slots of recently seen apps (LRU 24); an exited process costs a zero buffer.
5. Budget: at most one rebuild per bus per 2 s. More than 4 rebuilds in 30 s switches the bus to settling mode: new apps stay in the rest tap for 30 s.
6. In-place `TapList` fast path (flag `bus.inPlaceFastPath`, default OFF): only when every process of the bus is not running, all peaks are below -80 dBFS for 500 ms and no AU tail is active; 14 to 36 ms call plus up to 110 ms stall [M2]. Enabled only after E1b shows the leak during the stall is within the numeric bound.

## 8. Lifecycle for every event

HAL work always on `bus-hal`. "Switch" is the silent-window or forced-fade mechanism of 7.3.

| Event | Behaviour |
|---|---|
| First use / bus cold start | Build rest tap + known-app slots: createTaps, aggregate, waitReady, IOProc, disable hw inputs, set buffer, start (about 100 to 340 ms [M4]). Gate: 5 ms fade-in on the first block only. No `TapAutoStart`. |
| Idle | IO keeps running while the bus has any tap (stopping IO un-mutes and leaks raw audio for the restart time 46 to 90 ms [M4]). Optional "deep idle" (off by default) after 10 minutes. |
| App starts/stops audio (notifications, browser tabs) | No HAL operation. `IsRunning` toggles, strip sees samples or zeros, VU shows level. |
| New process / app | Rest tap captures at once; rebuild per 7.5. |
| App re-routed A -> B / direct / follows default | Plan diff touches two buses; a coordinator starts both switches from one main-actor tick (bounded error one cycle). Direct: removed from all buses, listed in rest-tap exclusions; destroying its tap un-mutes it. Same-bus changes cost nothing. |
| Group membership change | New bus key -> new controller and aggregate, old retires after the new switches (make-before-break). Lane parameters of remaining members cloned from `ParamStore`. |
| Device disconnect | Non-clock member: the old generation's lane for the dead device is gated to zero while other lanes keep playing; plan without the member and rebuild at once (GR-6). Clock device removed: new clock via `resolvedClockUID`; macOS also moves the default; new bus on the new default. Taps stay muted-when-tapped, no leak. |
| Device connect | Auto-activate logic unchanged yields a plan; a connected device not in any bus is not touched (I4). |
| Sample-rate change of any member | In-place rate change silences a running aggregate [C]. Old generation hard-gated to silence in 3 ms, new generation built at the new rate, no overlap; AUs reuse instances (`deallocate`, set formats, `allocate`). Expected silence 0.3 to 0.8 s plus 5 ms fade-in. Rate listeners on every member, including wired USB (FineTune only listened on Bluetooth, bug #463). |
| Bluetooth A2DP <-> SCO | Same path, rebuild delayed 300 ms after the profile event; BT never chosen as clock when another member exists; tap drift off for a BT clock; SCO input stream stays disabled by `IOProcStreamUsage`. |
| Crossfaded device switch (FineTune feature) | Becomes a plan change executed as 7.3. The secondary-tap machinery is deleted. 50 ms feel preserved by setting F; BT warm-up 300 ms. |
| Performance mode | Mark every app direct, plan = no buses, 10 ms fade then destroy taps (a 10 to 100 ms dip at un-mute is possible [I]). Off: rebuild. Auto-direct (app starts capturing input, `IsRunningInput`) is a plan change. |
| Health | Per generation heartbeat; per slot "process running but all-zero input for 5 s" [W 825780] -> rebuild whole generation (destroy BOTH tap and aggregate), 30 s cooldown. |
| Tap prewarm | Replaced by known-app slots/bundle taps (7.5). |
| App quit of BetterTune | Fade 20 ms, stop, destroy proc, aggregates, taps. |
| Several buses | One controller per bus; global HAL serialisation on `bus-hal`; independence guaranteed by I1, I2. |

## 9. Audio Unit hosting

Chains exist at three locations with identical machinery: app strip (per app), lane (per output device), master (per bus). Effect AUs (`aufx`) and music effects (`aumf`) with stereo in/out; instruments, sidechain-required units and MIDI-input units are rejected in v1.

### 9.1 Discovery and instantiation

- Discovery: `AVAudioUnitComponentManager.shared().components(matching:)` for `kAudioUnitType_Effect` and `kAudioUnitType_MusicEffect`; list shows name, manufacturer, version, AUv2 or AUv3 (`kAudioComponentFlag_IsV3AudioUnit`), sandbox-safe flag, and a per-plugin trust policy.
- Instantiate asynchronously on `bus-hal`, never on main or the IO thread: `AUAudioUnit.instantiate(with:options:)`.
  - Apple built-in AUs: `.loadInProcess`, inline.
  - AUv3 extensions: `.loadOutOfProcess` (default), rendered through the offload pipeline.
  - AUv2 third-party: `.loadOutOfProcess` where the system supports it [I, E9]; in-process only as a per-plugin opt-in labelled "faster, can crash BetterTune". In-process third-party code needs `com.apple.security.cs.disable-library-validation`; ship with the entitlement OFF, so the opt-in is a later, separate decision.
  - Timeout 10 s: slot marked failed and bypassed.
- A chain slot stores: `componentDescription`, name, manufacturer, version, `fullState` blob, bypass, enabled, dry/wet mix (for plugins without their own), mode (inline/offload), trust. A missing plugin stays as a disabled placeholder with its state; never dropped silently.

### 9.2 Format and resources

```swift
let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: busRate, channels: 2, interleaved: false)!
try au.inputBusses[0].setFormat(fmt); try au.outputBusses[0].setFormat(fmt)
au.maximumFramesToRender = AUAudioFrameCount(maxFrames)     // 4096, set BEFORE allocate
try au.allocateRenderResources()                             // bus-hal only
```

Planar Float32 non-interleaved; the DSP core stays interleaved stereo and an `AUChain` converts once per chain per block (deinterleave in, interleave out) only when at least one AU in the chain is enabled and not bypassed. The IOProc splits blocks to `maxFrames`, so `maximumFramesToRender` is never exceeded. Channel capabilities are checked (2 in/2 out; mono-only units get a mono sum and dual-mono out or are rejected with a message). Format or rate change: the bus is rebuilt (section 8) and each AU is deallocated, reformatted and reallocated while no IOProc runs; a failure bypasses the slot and posts an event. Priming: render about 8 blocks of silence on `bus-hal` before attaching to a generation to force lazy allocations.

### 9.3 Render on the audio thread (inline chains)

Per slot, preallocated and created once: planar `AudioBufferList` with `mData` pointing into chain scratch (`2 x maxFrames` floats, ping-pong), a static pull-input block that aliases the previous stage's planes, and the render block held in the C shim (section 5). Per block per enabled AU:

```
shim.render(ctx, &flags, &ts(sampleTime += n), n, 0, &abl)    // timed with two mach_absolute_time reads
re-read abl.mBuffers[c].mData after the call (plugins may substitute their own pointer)
non-zero status | non-finite output (vDSP_sve) | |peak| > 100  -> output dry for this block, bump error counter
3 errors in 50 blocks, or a call > 70% of cycle for 8 consecutive blocks -> auto-bypass (10 ms dry/wet crossfade), RT event
```

Bypass and dry/wet are done by the host (latency-matched dry path), not via `shouldBypassEffect`. Tail: after input goes idle keep rendering silence for `tailTime` (cap 10 s), then skip. `isRenderingOffline = false`; `musicalContextBlock` returns a fixed 120 bpm playing context; no MIDI or parameter events from the IO thread (UI parameter changes go through `AUParameter.setValue(_:originator:)`).

### 9.4 State persistence and UI

- Persist `au.fullState` as binary plist `Data` in the same settings entry as the slot (keyed by app id, device UID, or bus master). Save debounced 1 s after `parameterTree` observer changes, on window close, before a rebuild clone, and on quit. Restore: instantiate -> set `fullState` -> `allocateRenderResources` (state before allocation; some AUs need the format first, order verified per Apple AU in tests). Version mismatch with the stored plugin version falls back to defaults with a UI badge. For out-of-process instances `fullState` is a synchronous XPC call: wrap in a 2 s timeout on `bus-hal`.
- Presets: `factoryPresets`, `userPresets`, `currentPreset`. Whole chains can be saved as named chain presets and applied to any location.
- UI: `au.requestViewController` hosted in a floating utility `NSPanel` per instance, frame persisted per slot id. The window binds to the instance of record; closing it does not free the instance; windows are hidden in performance mode; a crashed extension closes the window and shows the badge.

### 9.5 Latency and tail

`au.latency` (seconds) x rate rounded up, KVO observed on main, feeds PDC (6.4). `au.tailTime` extends rebuild warm-up and the strip silent-skip rule. Offloaded chains add their one-block pipeline latency to `latencyFrames`.

### 9.6 Crash, hang and timeout handling

Three modes per chain; the IOProc never waits on another process in the default policy.

| Mode | Runs | Added latency | Failure |
|---|---|---|---|
| Inline in-process (Apple AUs, trusted) | inside the IOProc | 0 | crash = host crash (10.1 covers audio return; relaunch quarantines the plugin) |
| Offload (default for out-of-process and untrusted) | worker thread joined to the bus IO workgroup (`kAudioDevicePropertyIOThreadOSWorkgroup`), one-block SPSC pipeline | exactly 1 IO cycle on that chain (6.1 table) | hang or crash never blocks the IOProc |
| Inline out-of-process (user opt-in "low latency") | IOProc calls the proxy render block | XPC hop | a hang stalls the IOProc; Sentinel fails open within 400 ms |

Offload pipeline: the IOProc writes block n into an SPSC input ring and wakes the worker (`os_sync_wake_by_address_any` on an `Atomic<UInt32>`); it reads block n-1's result. If the result is late the IOProc substitutes the latency-matched dry block (the dry path of an offloaded chain is also delayed one block, so substitution does not step in time) with a 10 ms crossfade and counts a miss; 3 misses in 50 blocks = bypass. Late results are discarded by sequence number. No timed wait exists on the IO thread.

Common to all modes:
1. Out-of-process crash: `kAudioComponentInstanceInvalidationNotification` or a non-zero status marks the slot faulted; dry passes; one auto re-instantiate after 3 s from the last good `fullState`, then user confirmation.
2. Quarantine file (graft from design-3): before the first render of a third-party instance, `au-inflight.json` (`~/Library/Application Support/BetterTune/`) records `{componentID, mode}`, removed after 3 s of clean rendering. A launch that finds a stale entry marks the component quarantined (disabled until re-enabled) and notifies.
3. `inRenderSince` host time set before and cleared after each inline call; the Sentinel flags a hang when exceeded 50 ms on an inline chain (bypass flag via atomic); a plugin hang beyond 300 ms of bus heartbeat triggers fail-open (10.2).
4. After 3 auto-bypasses of one plugin in a session the slot is disabled and flagged "unstable".
5. Retire protocol: main sets `mode = retiring`, spins on `inRender == 0` (main only, bounded 50 ms, then force-stops the owning IOProc), then deallocates.

### 9.7 Duplicating instances when a bus or path is rebuilt

An instance cannot render on two IO threads, so the new generation needs its own.
1. `AUHost` keeps a hot spare per enabled slot (instantiated, not allocated, no CPU). A rebuild then costs `fullState` + allocate (typically 5 to 50 ms) instead of instantiation (up to 2 s, still hidden because the old generation plays).
2. `fullState` is read on main from the instance of record and applied to the clone before allocate; the clone is primed.
3. During the overlap parameter edits are mirrored (`setValue(_:originator:)` with the observer token).
4. After retirement the clone becomes the instance of record; the open UI window re-binds (`requestViewController` on the new instance, same run-loop turn, frame restored).
5. Rendezvous path (graft from design-3) for plugins whose measured instantiation exceeds 400 ms, single-instance licences, or sampler-like memory: for rebuilds that keep the format, the instance moves to the new generation at the switch instant instead of being cloned; the cost is one block of dry on that chain.
6. If instantiation fails the new generation starts with that slot bypassed and the old generation keeps the working plugin until the switch; the worst case is "bypass after rebuild" with a warning, never silence.
7. Instances are per (bus, location, owner): each bus has its own master instance, so a compressor sees that bus's mix.
8. Plugin insert/remove/reorder/bypass never rebuilds the bus: the new AU is instantiated and allocated off-thread, then published via a `BusGraph` snapshot with a 10 ms dry/wet crossfade.

## 10. Failure handling and crash safety

### 10.1 If BetterTune dies

All taps are `mutedWhenTapped` and private. A tap mutes only while it is being read; when the process dies the HAL destroys its private taps and aggregates and audio returns to hardware [H]. `CrashGuard` is extended to track taps as well as aggregates (fixed signal-safe arrays, 128 entries with a `kind` tag), destroying aggregates first, then taps. A SIGSTOPped or deadlocked-but-alive process is the one case where `mutedWhenTapped` yields silence rather than raw audio; the Sentinel covers a deadlocked main actor, and E17 measures the SIGSTOP case.

### 10.2 Sentinel (graft from design-1; replaces the 250 ms / 1.5 s watchdog)

A pthread started before any tap exists. Every 100 ms it reads each generation's `heartbeat`. A generation that is marked live with no callback for 300 ms, or with a lapped/no-progress counter growing three cycles in a row, is failed open: the Sentinel calls `AudioHardwareDestroyProcessTap` for that generation's taps (Mach IPC, safe from any thread), un-muting its processes within about 400 ms, then flips `state = .failed` to wake the main actor. It never waits for main and never calls `AudioDeviceStop` on a possibly stuck aggregate. A healthy overlapping generation keeps its own taps and keeps processing. All-zero input while a mapped process runs for 5 s is a separate recovery request [W 825780].

### 10.3 Orphans

Names `BetterTune-bus-<pid>-<bus>-g<gen>`. `OrphanedTapCleanup` at launch destroys aggregates matching the pattern only if `kill(pid, 0) != 0` (owner dead); it keeps those of a live second instance, and still destroys legacy `BetterTune-` prefixed aggregates left by older builds. Taps are private and die with the process. Optional hardening (only if E17 shows a kill -9 repair is needed sooner than next launch): a 150-line LaunchAgent guardian waiting on the app PID with `kqueue EVFILT_PROC NOTE_EXIT` and running the same sweep.

### 10.4 Degradation ladder (graft from design-3)

```
L0 healthy
L1 rebuild same plan (generation swap, recovers HAL-side corruption)
L2 reduced plan (drop the failing member / AU / slot class)
L3 bus without AU chains
L4 legacy per-app engine for the apps of this bus (existing ProcessTapController, kept behind the flag)
L5 direct: no taps, raw audio, notification
```
Backoff on build failures 0.5, 2, 8 s then the next level. The ladder moves one bus at a time and applies I6 (tear the bus down before building legacy taps for its processes).

### 10.5 Failure table

| Failure | Detection | Reaction |
|---|---|---|
| Tap create fails for an app | OSStatus | app stays in rest tap, retry 2 s, 10 s, 60 s, UI warning |
| Aggregate not ready in 2 s | `waitUntilReady` | destroy partial, retry once, then single-device bus |
| `AudioDeviceStart` error | OSStatus | destroy, retry 500 ms then 5 s, bus "failed" |
| Permission revoked [W 784955] | OSStatus pattern | existing `AudioRecordingPermission` flow |
| New generation no first callback in 1 s | timer | abort new, keep old, retry |
| Old generation dies during overlap | heartbeat | promote new immediately, skip the wait for a silent window |
| Buffer shape differs from `SlotMap` | check at block start | silence for the block, event, rebuild |
| AU error/timeout | 9.6 | bypass slot |
| Processor overload | listener + load meter | larger aggregate buffer, bypass heaviest AU |
| Rebuild storm | budget | settling mode |
| More than 32 slotted apps | planner | extras stay in the rest tap |

### 10.6 No-leak guarantee

A process is audible unprocessed only if no tap reads it: IO stopped, a gap between generations (never planned: the new one starts before the old is destroyed), the optional in-place stall (default off), crash/hang cleanup. The bus never stops IO while it has taps except in deep idle (off by default).

## 11. FineTune feature preservation

| Feature | In the bus design |
|---|---|
| Per-app VU | `Atomic<UInt32>` per slot, plus a "System" meter for the rest strip; smoothing on main. Apps still in the rest tap show their meter once slotted (pending badge). |
| Health monitoring/recovery | per-generation heartbeat + per-slot expectation (9.13 of 8), rebuild of the whole generation |
| Tap prewarm | known-app slots, bundle taps (7.5) |
| Crossfaded device switching | plan change executed as 7.3 |
| Per-app volume ramps | per strip, same exponential coefficient |
| System sounds | rest strip, system-sounds gain |
| Performance mode | all-direct plan, no taps |
| Output groups, lanes | `LaneLayout` unchanged; `LaneProcessor` becomes `LaneChain` (adds balance, AU chain, PDC term) |
| Behaviour changes (documented) | loudness compensation follows the mix per device; per-app limiter replaced by lane limiter |

## 12. Incremental implementation plan

Rules for every step: lands on `dev` behind `engine.mode = legacy` default, builds and passes the full existing test target, adds the listed tests, and changes nothing a legacy user can observe unless noted. Steps are ordered by reversibility. New files live in `FineTune/Audio/Bus/` and tests in `FineTuneTests/`.

### S0. Engine mode flag and scaffolding
- Files: `FineTune/Settings/SettingsManager.swift` (add `EngineMode { legacy, bus }`, `BusSettings`, additive Codable keys), `FineTune/Audio/Engine/AudioEngine.swift` (factory seam only, still always legacy).
- Tests: `EngineModeSettingsTests` (decode old settings, default legacy, round-trip, unknown keys ignored).

### S1. Extract the HAL seam (no behaviour change)
- Files: new `Bus/AudioHAL.swift` (protocol: createTap, createAggregate, setTapList, createIOProc, start, stop, destroy*, property writes taking `BusMemberUID` where device writes occur, listeners), `Bus/CoreAudioHAL.swift` (extracted from `ProcessTapController`: `createProcessTap`, `buildAggregateDescription`, `inputStreamUsageFlags`, `disableHardwareInputStreams`, `applyIOBufferIfSafe`), `Engine/TapResources.swift` (generalise to N taps, same teardown order), `Engine/ProcessTapController.swift` (calls through the protocol).
- Tests: existing `AggregatePlanTests` and engine tests unchanged and green; `AudioHALContractTests` against a minimal fake (teardown order, no write to non-member).

### S2. RT primitives
- Files: `Bus/RTPrimitives.swift` (`TripleBuffer`, `SPSCRing`, `ParamMailbox`, `EpochReclaimer`, heartbeat helpers).
- Tests: `RTPrimitivesTests` (ordering, overflow drop-newest, epoch reclamation with a stalled reader), TSan job running a producer/consumer stress, ASan poisoned-free test for reclamation, an Atomic-pointer representability check (`Atomic<UnsafeMutableRawPointer?>` or the `UInt(bitPattern:)` fallback).

### S3. BusPlanner and containment types (pure)
- Files: `Bus/BusKey.swift`, `BusPlan.swift`, `TapSpec.swift`, `BusMemberUID.swift`, `BusPlanner.swift`. Inputs: routing, groups, direct list, protected devices, process set, rates. Output: `[BusPlan]` + operations.
- Tests: `BusPlannerPropertyTests` (random inputs): I1 disjoint, I2 partition, I3 direct never included and always excluded, I5 no unscoped tap constructible, external apps (AmpliTube -> UMC202HD) never appear in any plan, slot stability across plans, identical plan -> no operation, debounce coalescing on a virtual clock, rebuild budget and settling mode, overlapping set rejected. Golden JSON plans for the guitar scenario, speakers+jack group, app routed to Bluetooth, listed-apps-only bus.

### S4. DSP core, offline
- Files: `Bus/BusCore.swift`, `BusGraph.swift`, `AppStrip.swift`, `MixBus.swift`, `MasterChain.swift`, `LaneChain.swift` (from `Lanes/LaneProcessor.swift`; `LaneLayout.swift` untouched), PDC math; `EQ/BiquadProcessor.swift` and related processors get `Atomic` flags and epoch reclamation instead of the 500 ms timer.
- Tests: `BusCoreRenderTests` (N sines vs reference sum 1e-6; master called once per block and lanes L times; impulse arrives at `d + p` samples; delay-change derivative bound; block-size independence 4096 vs 17 odd blocks; silent-strip skip consistency; denormal runtime flat; unrouted lane never written), `PDCMathTests`, `SlotMapTests` (trailing-buffer mapping with/without hardware input buffers, NULL `mData`), allocation probe via malloc logger on a dedicated thread (0 allocations in 10,000 callbacks), lint script (no `DispatchQueue`, `Logger`, locks, `String(` in RT files).

### S5. Simulators and BusController state machine
- Files: `Bus/BusController.swift`, `BusIO.swift` (context + IOProc block), `Tests/Support/SimulatedHAL.swift` (measured costs: M4 build times, M2 stall, M3 immutability error, M5 independent phase, device removal, rate change, seeded error injection), `Tests/Support/CallbackScheduleSimulator.swift` (deterministic logical clock with phase offset, jitter, missed cycles; graft from design-1).
- Tests: `BusControllerScenarioTests` over thousands of seeds: cold start; process births during build, warm, switch, retire (coalesced into exactly one follow-up); app re-route A -> B with simultaneous switches; group member add/remove; clock removal; disconnect during rebuild; rate change during warm-up; HAL error at every step converges to a live bus or reported failure with `liveObjects` empty after teardown; Sentinel on a frozen generation. Invariants after every event: no process read by two live taps outside an overlap, at most 2 generations per bus, no silence block longer than X ms while input is non-silent, cos^2 + sin^2 = 1 for forced fades, `writtenDevices ⊆ busMembers`.

### S6. Real HAL, single bus on the built-in speaker (flag off by default)
- Files: `Bus/BusIO.swift` real path, `Bus/AppStripHandle.swift` (implements the existing `ProcessTapControlling` API for one app), `AudioEngine.swift` (when `engine.mode == bus`: build B0 with rest tap + app slots), `Monitors/AudioProcessMonitor.swift` (emit process-object births/deaths with bundle IDs and the full process set; daemon filter for the UI list only).
- Tests: `AudioEngineBusModeTests` against `SimulatedHAL` (handles keep the old API); manual hardware run E1, E1b, E5, E13, E14 (section 14) on the built-in speaker. Exit: E1 and E5 pass, nothing else touched.

### S7. Rebuild machinery, sentinel, crash tracking
- Files: `Bus/BusController.swift` (state machine, silent-window switch, forced fade, state transplant, coalescing, budget), `Bus/BusSentinel.swift`, `Engine/CrashGuard.swift` (taps, 128 entries, `kind` tag), `Engine/OrphanedTapCleanup.swift` (pid-aware), `Bus/BusTelemetry.swift`.
- Tests: `SentinelTests` (frozen heartbeat -> taps destroyed within 400 ms on the simulated clock), `CrashGuardTrackingTests` (taps tracked and destroyed in order), `OrphanSweepTests` (live-pid names kept, dead-pid names destroyed, legacy prefix destroyed), transplant correctness (output continuity across a switch, derivative bound), E4 data feeds the forced-fade default.

### S8. Multi-bus, explicit routes, groups, direct, performance mode
- Files: `Bus/BusPlanner.swift` (explicit routes via source-scoped taps), `AudioEngine.swift` (`routeFollowsDefaultApps`, `activateOutputGroup`, `handleDeviceDisconnected/Connected` produce desired state, not taps), `Models/OutputGroup.swift` unchanged contract, cross-bus coordinator.
- Tests: scenario tests for re-route, group changes, auto-direct, performance mode; the guitar scenario asserts zero taps and zero property writes on the UMC; hardware E15, E16, E11 when devices exist.

### S9. Feature parity and settings schema
- Files: VU, system-sounds gain and alert volume (`Monitors/DeviceVolumeMonitor.swift` unchanged), health recovery per slot, crossfaded device switch as plan change, Bluetooth handling, `Settings/SettingsManager.swift` (per-app/per-device balance, bus fade length and buffer size), UI latency readout (IN-2) and diagnostics (IN-3).
- Tests: parity matrix tests (each FineTune feature in section 11 has a bus-mode test), settings migration tests (old files decode, new keys ignored by legacy).

### S10. AU hosting core + master chain
- Files: `Support/AURenderShim.h/.c` (new C target), `Bus/AUChain.swift`, `Bus/AUHost.swift` (discovery, instantiate, state, hot spares), `Bus/AUChainSettings.swift`; master chain only (smallest blast radius), flag `bus.auHosting` off.
- Tests: `AUChainTests` with Apple AUs (`Delay`, `GraphicEQ`, `DynamicsProcessor`, `Reverb2`, `Distortion`): bit-exact single-AU render versus a direct `AUAudioUnit` render; impulse group delay equals `au.latency` within 1 frame; `fullState` round trip; format change 44.1 -> 48 allocate again; fault-injection `AUAudioUnit` subclass (sleeps 3 cycles, returns error, writes NaN, allocates in render) -> timeout bypass, error bypass, NaN sanitation, malloc probe flags the allocator; clone with parameter mirroring; allocation probe with AUs enabled.

### S11. AU in app and lane chains, offload, PDC, quarantine, UI
- Files: `Bus/AUOffloadWorker.swift` (SPSC pipeline, workgroup join, dry substitution), `Bus/AUQuarantine.swift`, `Bus/LaneChain.swift` (device AU chain, PDC), `Bus/AppStrip.swift` (app AU chain), plugin window host (`UI/AUPluginWindow*.swift`), chain editor UI.
- Tests: offload tests (late result -> dry substitution without a step; worker hang does not delay the IOProc on the simulated clock; sequence-number discard), PDC alignment of two lanes with different AU latency, bypass toggling does not move lane alignment, quarantine file written and cleared, out-of-process Apple AU render and `kill -9` of the host service -> bypass with no IOProc stall (E9), UI window re-bind after clone.

### S12. Soak and default flip
- Telemetry counters reviewed (E2), E-series exit criteria met, `engine.mode` default flipped to `bus` for new installs only, legacy kept as L4 and as the setting. Legacy removal is a separate later release (`ProcessTapController` shrinks to the facade or is deleted; `CrossfadeOrchestrator`/secondary-tap code removed).

## 13. Feature flags and rollback

| Flag | Default | Purpose |
|---|---|---|
| `engine.mode = legacy | bus` | `legacy` | master switch; changing it live fades 20 ms, tears one engine down completely, then builds the other (I6) |
| `bus.auHosting` | off until S10 soak | AU chains at all three locations |
| `bus.offloadAU` | on for out-of-process/untrusted | offload vs inline for out-of-process units |
| `bus.bundleTaps` | off | bundle-ID taps (E3) |
| `bus.inPlaceFastPath` | off | idle in-place TapList (E1b) |
| `bus.restTap` per bus | on | off = "listed apps only" mode |
| `bus.deepIdle` | off | stop IO after 10 min idle |
| `bus.forcedFadeMs` | 40 | 20 to 100 |
| `bus.silentWindowTimeoutMs` | 1000 urgent / 10000 idle | switch moment |
| `bus.bufferFrames` | 256 | read-back displayed |

Rollback layers, fastest first:
1. Runtime ladder L1 to L5 per bus (10.4), automatic.
2. Per-bus kill switch in the UI: sends that bus to L4 (legacy per-app taps).
3. Launch argument `--legacy-engine` or `--safe-mode` (also disables all AUs), and Option-held launch.
4. Crash-loop breaker: two crashes within 60 s of launch in `bus` mode set `engine.mode = legacy` and `bus.auHosting = off` for the next launch and show a notice; the AU quarantine file names the culprit plugin.
5. Settings are additive: legacy decodes bus-era settings and ignores unknown keys; chain presets survive a downgrade.
6. Release-level: one release ships with `bus` available but off; the legacy engine is kept until two releases of clean telemetry (zero L4/L5 events, rebuild rate within E2's budget).

## 14. Hardware experiments and pass criteria

Hardware now: built-in speakers only. Later: headphone jack device (J), USB interface (UMC202HD or similar, U), Bluetooth headphones (BT). Each pass criterion is numeric where possible; on failure the "if fails" column is the fallback already designed.

| ID | Hardware | Experiment | Pass criterion | If it fails |
|---|---|---|---|---|
| E1 | built-in + microphone or loopback cable | Added latency: play a click through (a) direct path, (b) per-app aggregate (today), (c) bus path with rest tap; buffers 256, 512 (128 where the device allows); drift on/off | (c) equals (b) within 0.25 IO cycle; H determined as 1 or 2 cycles | If the bus is worse than (b) by more than 0.25 cycle, investigate sub-block splitting and aggregate buffer; update section 6 |
| E1b | built-in + mic | In-place `TapList` change while a click train plays; record output | leak (raw audio heard) shorter than 150 ms and a gap that does not repeat; otherwise fast path stays off | `bus.inPlaceFastPath` stays off (default already) |
| E2 | any, one week | Counter build: process births/deaths and rebuild reasons during normal use (Chrome/Safari tabs, Music, Slack, Zoom, DAW) | median under 20 rebuilds per day; no storm (more than 4 in 30 s) in normal use | stronger batching: longer idle waiting, settling mode default |
| E3 | built-in | Bundle-ID tap before the app runs; launch, relaunch, helper processes (Chrome helpers have separate bundle IDs); bundle-ID exclusion in the rest tap | capture from the first sample with no HAL change and no raw leak across 10 relaunches | `bus.bundleTaps` stays off; rely on rest tap + idle rebuild |
| E4 | built-in | Cross-correlate two generations' tap content with a noise source (host time aligned); drift on/off; measure comb in the forced fade | offset under 1 ms; forced-fade null residual below -30 dB relative | longer fade or prefer silent-window only |
| E5 | built-in now, U later | Tap `k` of the TapList is input buffer `count - N + k`; check `SubTapList` order and stream owners; with a duplex USB device | order stable across rebuilds and in-place edits | per-buffer stream-owner lookup instead of position |
| E6 | built-in; U, BT later | Drift compensation latency/quality for tap source S differing from bus clock D | added latency and artifacts quantified; no audible artifacts at default | per-tap drift defaults by device class |
| E7 | J, U, or BT | Remove a sub-device from a running non-stacked aggregate (unplug) | classify: IO continues, stalls or dies; stall under 500 ms | gate the dead lane, rebuild immediately (8) |
| E8 | built-in + J/U | Two aggregates on the same two devices for 30 minutes: phase, drift, HAL summing | stable, no xruns | longer silent-window preference |
| E9 | built-in | Out-of-process AUv2 (`.loadOutOfProcess`) and AUv3 hosting; `kill -9` of the plugin host service while rendering; offload overhead | bypass with no missed IOProc deadline; offload worker overhead under 5% of a cycle at 256 | AUv2 third-party limited to Apple AUs + AUv3 until resolved |
| E10 | built-in; U, BT later | Rate change (Audio MIDI Setup 44.1 -> 48) while the bus plays; same on USB; BT A2DP <-> SCO (start a call) | recovery under 1 s, no crash, no leak | per-device delay before rebuild |
| E11 | U (UMC202HD) | Guitar safety re-test: AmpliTube on the UMC while the bus rebuilds repeatedly | zero rate/buffer/hog writes (HAL write log), round-trip latency unchanged, no mic prompt, no change to the UMC meter | block release; the guarantee is a hard requirement |
| E12 | built-in | CPU: 8 strips + master EQ + 2 lanes + 3 AUs at 256 and 512 (128 where possible) | busy/cycle below 45% | default buffer 512 for AU-heavy plans, AU limits |
| E13 | built-in + second device | Device-stream scoping: an app playing to the second device is neither captured nor muted by a tap scoped to the speaker stream | app audible and unprocessed on the second device, no tap data | feature would be unsafe; fall back to listed-apps-only on the default device |
| E14 | built-in | Idle/leak: stop IO on a bus with a tap, play a sound | confirm raw leak and measure restart time (expect 46 to 90 ms start) | confirms the deep-idle default of off |
| E15 | J | Speakers and jack on the same built-in codec play simultaneously as separate sub-devices (spec T1/T2) | yes | group bus for the built-in pair not offered |
| E16 | built-in | Tap scoped to device S inside an aggregate whose sub-devices do not include S; E16b: S as a stream-disabled sub-device | E16: taps deliver audio; E16b: no side effect on S (no rate/buffer change, no input power) | route explicit apps through a bus whose clock is S |
| E17 | built-in | Process death modes: `kill -9`, SIGSTOP, deadlocked main actor, quick relaunch | `kill -9`: audio raw within 1 s, no orphan after next launch; SIGSTOP/deadlock: Sentinel or guardian returns audio within 400 ms (SIGSTOP: documented if not recoverable) | add the guardian LaunchAgent |
| E18 | built-in | Sentinel fail-open: stall the IOProc artificially (sleep in callback) | taps destroyed and audio raw within 400 ms; main actor rebuilds afterwards | tighten poll, lower threshold |
| E19 | built-in + BT | Tap-hop latency with BT clock vs wired clock (drift off for BT) | difference quantified, no dropouts for 30 min | pin non-BT clock when possible |
| E20 | built-in | Exclusive vs shared rest tap: system sounds and late-launched helper processes are captured by the device-scoped exclusion tap | notifications and helpers captured from the first sample | rest tap rebuilds on helper birth only |

## 15. Rejected alternatives and residual risks

| Alternative | Why rejected |
|---|---|
| Ring-buffer playthrough bus (design-1) | +1.25 cycles by construction; offset-only same-domain model contradicted by M5; large new RT surface (ring, ASRC, lag controller). Ideas kept: sentinel, containment types, epoch reclamation, offload pipeline, simulator. |
| Slot pool with live tap rewrite (design-3) | Description write fails with `!hog` [M3]; the fallback collapses to this design with extra machinery. Ideas kept: C shim, quarantine, pid-aware sweep, ladder, latency-matched bypass. |
| Mixdown or global taps for explicit routes | Captures and mutes the app on every device; violates the DAW guarantee. |
| In-place TapList edit for every change | 87 to 110 ms stall [M2]. Idle-only, default off. |
| Spare slot taps | Immutable descriptions [M3]. |
| Sample-exact generation handoff | No shared lattice [M5]. Revisit only if an experiment shows a stable shared lattice with drift off. |
| Stop IO when idle | Leaks raw audio for the restart time [M4]. |
| `TapAutoStart` on the bus | Blocks `AudioDeviceStart` until a tapped process makes sound. |
| Cross-app PDC | Adds latency to plugin-free apps; apps are independent. |
| Timed wait on the IO thread for out-of-process AUs | Can consume 60% of a cycle per timeout; replaced by the offload pipeline. |
| Interleaved-to-planar everywhere | Larger rewrite of the biquad code; conversion only at AU chain boundaries. |

Residual risks (honest list): the tap-hop value H and whether a tap scoped to a non-member device works (E1, E16); rebuild frequency in real use (E2); comb or phase artefacts when a forced fade is needed (E4); one IOProc is one fault domain (mitigated by offload, Sentinel and the ladder, not eliminated); SIGSTOP of the whole process cannot be handled in-process (E17); AU instance duplication cost for heavy or single-instance plugins (rendezvous path accepts one block of dry); overlapping device sets are unsupported in v1.

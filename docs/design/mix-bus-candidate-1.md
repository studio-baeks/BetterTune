# BetterTune Mix Bus — Design 1: Ring-Buffer Playthrough Bus

Status: design proposal, no code changed. Date: 2026-11-30. Repository: `~/Projects/Side Projects/BetterTune` (branch `dev`).

Evidence tags used throughout:

- **[code]** read in this repository (file given).
- **[hdr]** read in the macOS SDK headers (`CoreAudio.framework/Headers`).
- **[spec]** stated in `docs/spec.md` or `docs/research/*.md`.
- **[est]** my estimate from first principles, not measured.
- **[UNVERIFIED]** depends on Core Audio behaviour nobody has measured on this Mac yet. Each one maps to an experiment in section 17 (E1 to E20).

---

## 0. Summary

**Idea.** Split today's "one tap + one aggregate + one IOProc per app" path into two halves that meet in lock-free rings.

1. **Capture path (per app, plus one "system" path per source device).** A private aggregate that contains one process tap and one clock device, and whose IOProc never produces audible output. Its IOProc does the per-app stages (gate, volume ramp, boost, balance, app EQ, app AU chain, per-app leveler, VU peak) and writes the result into that app's **ring**, indexed by the capture aggregate's own sample time.
2. **Mix bus (per output target).** One long-lived aggregate (or, for a single device, one IOProc directly on the hardware device) that contains **only output devices**. Its IOProc reads every ring routed to it, sums them **once**, then runs the master chain (master volume, master EQ, master AU chain, master leveler, bus limiter) and the per-device lanes (the existing `LaneProcessor`: trim, channel mode, polarity, device EQ, AutoEQ, loudness compensation, device AU chain, balance, limiter, delay) and writes the hardware buffers.

Rings are **single-writer, multi-reader broadcast** buffers with no consumer-owned cursor. That one property gives most of the benefits asked for:

- Re-routing an app is a route-table edit plus a 10 ms gain crossfade on the readers. No tap, aggregate or IOProc is created or destroyed.
- Rebuilding a bus (member added, device lost, rate change) is a crossfade between two bus aggregates that read the same rings. Today that costs N taps + N aggregates; here it costs one aggregate and a warm-up of the master/device AU instances.
- One ring can feed two buses (an app routed to two targets) with no second capture.

**Added latency (section 10).** Today's path is one IO cycle of tap hop [spec]. The ring hand-off between two callbacks that are not phase-locked adds a lag `L` on top.

| | 44.1 kHz, B=128 / 256 / 512 | 48 kHz, B=128 / 256 / 512 |
|---|---|---|
| Today: tap hop only (1 cycle) | 2.90 / 5.80 / 11.61 ms | 2.67 / 5.33 / 10.67 ms |
| Mix bus, robust default, `L = B + G` (+1.25 cycles) | 6.53 / 13.06 / 26.12 ms (+3.63 / +7.26 / +14.51) | 6.00 / 12.00 / 24.00 ms (+3.33 / +6.67 / +13.33) |
| Mix bus, tuned, `L = G + phase` (+0.25 to +0.75 cycles) | 3.63 to 5.08 / 7.26 to 10.16 / 14.51 to 20.32 ms | 3.33 to 4.67 / 6.67 to 9.33 / 13.33 to 18.67 ms |

(`G = max(32, B/4)` frames. Tuned range is `phase` from 0 to B/2. The tap-hop figure is an assumption until T3/E5 measures it.)

The guitar path is untouched at any setting: it is never tapped (section 9.4) and no device outside a bus is touched (invariant I1).

**Honest verdict.** This angle buys the cleanest routing and rebuild story and the best multi-core scaling (per-app DSP runs on the capture threads, the bus thread only mixes and runs master/device work). It pays with a mandatory extra lag of at least about 0.25 cycles and in practice about 1.25 cycles, one extra IO thread wake-up per bus, and three Core Audio behaviours that nobody has measured (E1, E2, E3). If E1 or E2 fail, section 18 says which fallback keeps the ring design alive.

---

## 1. What the code does today (constraints this design must respect)

[code] unless noted.

| Fact | Where | Consequence |
|---|---|---|
| One `CATapDescription` + one private aggregate + one IOProc per app; `muteBehavior = .mutedWhenTapped`, `isPrivate = true` | `ProcessTapController.activate`, `createProcessTap` | Mute semantics give us crash safety for free (audio returns to hardware when we stop reading). |
| Follow-default apps use a stream tap `CATapDescription(processes:deviceUID:stream:)` bound to the default device; explicitly routed apps use `stereoMixdownOfProcesses` | `createProcessTap`, `AudioEngine.preferredTapSourceDeviceUID` (l.1876) | The tap's source device and the route's target device are currently coupled through the aggregate. This design decouples them. |
| Multi-device output = non-stacked aggregate + `LaneSet` in the IOProc; single device = `processMappedBuffers` | `planAggregate`, `processLaneBuffers`, `processMappedBuffers` | A single `LaneSet` path (one lane when there is one device) replaces both. |
| IOProc created with NULL dispatch queue | `ProcessTapController.swift` l.30 comment, `AudioDeviceCreateIOProcIDWithBlock(..., nil, ...)` | Keep NULL for every IOProc [hdr: "If this value is NULL, then the IOBlock will be directly invoked"]. |
| Device switch = dual tap/aggregate crossfade (`createSecondaryTap`, `promoteSecondaryToPrimary`, `CrossfadeState`, warm-up 50 ms, 300 ms for Bluetooth) | `performCrossfadeSwitch` l.1031 ff. | Replaced by route crossfade and bus crossfade (section 9). |
| Aggregate rate changes silence a running IOProc, so BT rate change = destructive rebuild | `recreateForOutputRateChange` comment | Same rule applies to bus and capture aggregates. |
| Sub-tap drift compensation off for BT and virtual sources, on for wired | `buildAggregateDescription` | Capture aggregates keep this rule. |
| Clock domain read per device; followers sharing the clock domain skip drift comp | `clockDomain(for:)`, `buildAggregateDescription` | Reused to decide ASRC need for ring readers. |
| Health monitor: 2 s tick, 3 misses of `hasRecentAudioCallback(within: 3)`, 20 s recovery cooldown; paused apps (no `kAudioProcessPropertyIsRunning`) are not checked | `AudioEngine.startHealthMonitor` l.1961 | Kept, now fed by capture heartbeats. Note it implies capture callbacks may stop when an app is idle (E3). |
| `CrashGuard` (signal handler destroying tracked aggregates), `OrphanedTapCleanup` (prefix `BetterTune-`) | `Engine/CrashGuard.swift`, `OrphanedTapCleanup.swift` | Kept, prefixes extended (`BetterTune-cap-`, `BetterTune-bus-`). |
| Lane delay: ring + 20 ms crossfade on delay change; gain ramp 10 ms; per-lane device EQ/AutoEQ/loudness/limiter | `LaneProcessor` | Reused unchanged as the last stage of the bus. |
| `LaneLayout.make` maps non-stacked aggregate buffers to per-device stereo pairs | `LaneLayout.swift` | Reused unchanged. |
| Per-app `SoftLimiter` and per-app lane set | `processLaneBuffers` | Per-app soft limiter is dropped; one limiter after the sum (section 5.2). |
| No Audio Unit code exists anywhere in `FineTune/` or `docs/` (grep) | n/a | AU hosting is greenfield (section 12). |
| Aggregate keys available: `kAudioAggregateDeviceTapListKey`, `...TapAutoStartKey`, `kAudioSubTapDriftCompensationKey`, `kAudioSubTapExtraInputLatencyKey`, `kAudioSubDevicePropertyExtraLatency` | `AudioHardware.h` | [hdr] |
| `kAudioTapPropertyDescription` "can be used to modify and set the description of an existing tap" | `AudioHardware.h` l.~2020 | Possible in-place process-list edits without recreating a tap (E4). |
| `kAudioDevicePropertyIOThreadOSWorkgroup` exists | `AudioHardware.h` l.987 | Needed for any helper real-time thread (AU offload, section 12.6). |
| `kAudioAggregateDevicePropertyTapList` / `FullSubDeviceList` are properties of an aggregate (header does not say whether they are settable on a running private aggregate) | `AudioHardware.h` | Not relied upon (E19 checks). |

---

## 2. Invariants

These are the rules the implementation must make impossible to violate, not guidelines.

- **I1. Device containment.** Every aggregate, IOProc and property write BetterTune creates references only devices that are members of some bus (or, for the tap itself, the one *source* device the tapped app is already playing to; a tap description names that device but the capture aggregate's sub-device list never contains it unless it is also a bus member). No sample-rate, buffer-size, hog-mode or stream-usage write ever targets a non-bus device. Enforced by a single type: `BusMemberUID` (a `String` wrapper that can only be produced by `BusPlanner`), and the only functions that accept a device UID for a write take `BusMemberUID`.
- **I2. No tap for direct apps.** `CaptureManager.create(for:)` refuses a PID that is in `directApps`, in the auto-direct set (live `kAudioProcessPropertyIsRunningInput`), or whose process object reports no output stream on the intended source device (`kAudioProcessPropertyDevices`, output scope). Performance mode stops every capture.
- **I3. Fail open.** If the bus cannot consume audio, tapped apps must become audible natively again within 400 ms (section 13.2).
- **I4. RT purity.** On every IOProc and helper RT thread: no allocation, no locks, no logging, no ObjC messaging (AU `renderBlock` calls excepted, see 12.4), no Swift existential boxing in hot paths. Shared state is `Atomic` (Synchronization) fields in `final class` storage or immutable-after-publish snapshots.
- **I5. Bus stability.** A bus aggregate is created from a member list and never edited. Apps come and go through the input table only.
- **I6. Single writer per ring.** Exactly one capture IOProc writes a ring. Any number of bus IOProcs read it. A ring never has a consumer cursor.
- **I7. Retire protocol.** Memory read by an RT thread is freed only after that thread has proven (epoch counter) that it no longer holds it, or after its IOProc has been stopped. No deferred-by-wall-clock frees (FineTune's 500 ms rule is replaced).
- **I8. Rate honesty.** Every ring carries its sample rate and clock domain; every reader compares them to its own and inserts ASRC when they differ. Nothing assumes equal rates.
- **I9. Idle means off.** A bus with no live input and no armed capture for `idleStopDelay` stops its IO (power assertions, issue #465 in the FineTune research); a bus is started before any capture that feeds it can begin reading (section 11, "start").
- **I10. Latency is reported.** Every stage with algorithmic latency (AU, lookahead) publishes it in frames; lanes align on it (12.5).

---

## 3. Architecture (text diagram)

```
                     MAIN ACTOR (all setup / teardown / settings)
 ┌──────────────────────────────────────────────────────────────────────────────────────────────┐
 │ AudioEngine ── RoutePlanner ── BusManager ── CaptureManager ── AUChainController ── Sentinel │
 │     │             (desired)    (physical)     (physical)        (instances/state)   (thread) │
 └──────┬─────────────────┬───────────┬──────────────┬────────────────────┬────────────┬────────┘
        │ settings atomics│ RCU       │ create/start │ AU specs           │ heartbeats │ AudioDeviceStop
        ▼                 ▼ snapshot  ▼              ▼                    ▼            ▼ (fail-open)
═══════════════════════════════════ real-time side ═════════════════════════════════════════════════

 apps ──► HAL tap (mutedWhenTapped) ──► CAPTURE AGGREGATE (per app / per system-source)
          stream tap bound to source        members: [K clock device] + [tap]
          device D_src                      IOProc A_i  (own HAL IO thread, NULL queue)
                                            ┌──────────────────────────────────────────────┐
                                            │ gate → vol/boost ramp → balance → app EQ     │
                                            │ → app AU chain → per-app leveler → VU peak   │
                                            │ → write ring R_i at capture sampleTime       │
                                            └───────────────────────┬──────────────────────┘
                                                                    │ commit (release)
                                         ┌──────────────────────────▼───────────────────────────┐
                                         │ RingTable: 64 slots, each AudioRing (SPMC broadcast)  │
                                         │ R_1 R_2 R_3 … R_sys(D)                                │
                                         └───────┬───────────────────────────────┬───────────────┘
                                          acquire│read                           │read
                              ┌──────────────────▼─────────────┐   ┌─────────────▼──────────────────┐
                              │ BUS 1 (system: group {D,J})    │   │ BUS 2 (apps routed to BT E)   │
                              │ BusInputTable snapshot (RCU)   │   │ …same structure…              │
                              │ per input: lag, ASRC?, gain    │   └───────────────────────────────┘
                              │ Σ inputs → mix (stereo)        │
                              │ master vol → master EQ         │
                              │ → master AU chain → leveler    │
                              │ → bus limiter                  │
                              │ → LaneSet: per device lane     │
                              │   trim/chan/pol → device EQ →  │
                              │   AutoEQ → loudness → device   │
                              │   AU chain → balance → limiter │
                              │   → delay(+AU PDC) → buffers   │
                              └───────┬────────────────┬───────┘
                                      ▼                ▼
                              hardware D (speakers)  hardware J (jack)       UMC202HD: never referenced
```

Key structural facts:

- Capture aggregates and bus aggregates are **different HAL devices with different IO threads**. They hand off through memory only.
- The bus aggregate's sub-device list never contains a tap. It never changes while running.
- "System path" = one extra capture per source device D whose tap is `initExcludingProcesses:andDeviceUID:withStream:` (everything except apps that already have their own capture, direct apps, and BetterTune itself). It carries notifications, system sounds and brand-new apps during their first 0.2 to 0.5 s (the FineTune #170 gap) and feeds the same bus.

---

## 4. Data structures

### 4.1 `AudioRing` (single writer, many readers, indexed by capture sample time)

```swift
final class AudioRing: @unchecked Sendable {
    // immutable per generation
    let capacityFrames: Int            // power of two
    let mask: Int
    let data: UnsafeMutablePointer<Float>   // interleaved stereo, capacityFrames*2 floats
    let sampleRate: Double
    let clockDomain: UInt32            // 0 = unknown; then unique id of the clock device
    let generation: UInt32             // ABA guard, matches the BusInput that references it

    // writer -> readers
    let committedEnd: Atomic<Int64>    // exclusive absolute capture sample index (release store)
    let epoch: Atomic<UInt32>          // bumped on every discontinuity (idle gap, HAL overload)
    let epochStart: Atomic<Int64>      // first valid sample index of the current epoch
    let anchor: Atomic<WordPair>       // (sampleTime of first frame of last block, hostTime) from inInputTime
    let rateScalarBits: Atomic<UInt64> // Float64 bits of mRateScalar
    let lastCommitHost: Atomic<UInt64> // mach host time of last commit (idle detection)
    let state: Atomic<UInt8>           // 0 free, 1 live, 2 retiring
    let meterPeakBits: Atomic<UInt32>  // post-chain peak (VU)
}
```

- Absolute index `s` lives at `data[(s & mask) * 2 ..< +2]`. `s = Int64(inInputTime.mSampleTime.rounded())` of the capture aggregate (device sample count since that aggregate started). Same-device aggregates share a clock, so two rings of the same clock device have a constant integer offset between their `s` axes.
- Capacity: `nextPow2(max(8192, 8 * maxIOFrames))`. 8192 frames = 170 ms at 48 kHz, 64 KB per ring. 64 slots = 4 MB total. The writer's headroom over the reader lag (`L <= 2B + G`) is 4B or more.
- **Writer algorithm** (capture IOProc, per block of `n` frames, start `s0`):
  1. `expected = committedEnd.load(.relaxed)`. If `abs(s0 - expected) <= 1` then `s0 = expected` (absorb rounding). Else it is a discontinuity: if `s0 > expected` and gap `<= capacity/2` zero-fill `[expected, s0)`; in all cases `epochStart = s0; epoch += 1`.
  2. Copy/process `n` frames into `data` at `s0 & mask` (two segments on wrap).
  3. `anchor.store((s0, host), .relaxed)`, `lastCommitHost.store(host, .relaxed)`.
  4. `committedEnd.store(s0 + n, ordering: .releasing)`.
- **Reader algorithm** (bus IOProc): `end = committedEnd.load(.acquiring)`; for the range `[a, a+n)` require `a >= max(epochStart, end - capacity + n)` and `a + n <= end`; copy; reload `committedEnd` and re-check `a >= end2 - capacity` (seqlock-style lap check). Failure classes are `.late` (needs frames beyond `end`), `.lapped` (writer overwrote), `.beforeEpoch` (range precedes the current epoch and is silence by definition).
- Memory-model note: payload stores are plain; the release store of `committedEnd` publishes them; the reader's acquire load makes them visible. The ring never stores NaN: the writer clamps non-finite samples to 0 at copy time (one `vDSP_vclip` plus an `isnan` guard only in debug builds; release builds rely on the app chain's own NaN guard at the last stage, 5.1).

### 4.2 `RingTable` and `BusInputTable`

```swift
final class RingTable {               // main-owned, fixed 64 slots
    let slots: UnsafeMutablePointer<AudioRing?>  // pointers never freed while a bus can see them
}

struct BusInput {                     // immutable inside a snapshot except RT-local state in `rt`
    let ring: Unmanaged<AudioRing>
    let generation: UInt32
    let targetGain: Float             // route gain (1 or 0) × per-bus app weighting; ramped by `rt`
    let rt: UnsafeMutablePointer<BusInputRT>   // preallocated by main, owned by the bus
}
struct BusInputRT {                   // touched only by the bus IOProc
    var gain: Float                   // current ramped gain, 10 ms constant
    var lagFrames: Int                // per-bus lag L (same value for all inputs, copied each cycle)
    var offset: Int64                 // capture-sample = bus-sample + offset (same domain)
    var offsetCandidate: Int64; var offsetVotes: Int32
    var seenEpoch: UInt32
    var asrcPhase: Double; var asrcRatio: Double; var asrcI: Double   // cross-domain only
    var fadeIn: Int32                 // remaining frames of a 5 ms fade-in after join/epoch change
    var idle: Bool
}
final class BusInputSnapshot {        // immutable after publish
    let epoch: UInt64
    let count: Int
    let inputs: UnsafeMutablePointer<BusInput>
}
// BusRT.inputs: Atomic<UnsafeMutablePointer<BusInputSnapshot>?> (acquire load once per cycle)
// BusRT.observedEpoch: Atomic<UInt64> (store per cycle)
```

Publishing (main): build a new snapshot (copying the `BusInputRT` pointers so ramp state is preserved across snapshots), `inputs.store(new, .releasing)`, remember the old one with `retireAfter = publishedEpoch`; the old snapshot is freed once `observedEpoch >= publishedEpoch + 1` (the bus finished one full cycle on the new snapshot) or once the bus IOProc is stopped. No timers.

Ring slots are retired the same way: `state = 2 (retiring)`; the bus drops the input after a 5 ms fade-out; memory is freed when no live snapshot references it.

### 4.3 `CaptureInstance` (main-owned physical capture)

```swift
@MainActor final class CaptureInstance {
    let id: UUID; let appPID: pid_t?; let kind: Kind          // .app / .system(sourceDevice)
    var tap: TapResources                                     // existing struct, extended
    var ring: AudioRing
    var sourceDeviceUID: String; var clockDeviceUID: BusMemberUID
    var chain: AppChainRT                                     // per-app DSP (shared by successive instances of one app)
    var heartbeat: Heartbeat                                  // atomics: lastCallbackHost, framesWritten, zeroRunFrames
}
```

An app has an `AppPath` (main object, lives as long as the app is displayed) that owns the DSP state (`AppChainRT`: EQ, leveler, AU chain, volume ramp state) and zero, one or two `CaptureInstance`s. Two exist only during a *source hop* (default device changed, section 11 event 4). DSP state moves with the app, not with the capture, so source hops and health recoveries do not reset EQ delay lines or AU state. `AppChainRT` is rendered by exactly one capture IOProc at a time; during a hop the new capture only renders it once the old one has been retired (they hand over at an epoch boundary, 11.4).

### 4.4 `MixBus`

```swift
@MainActor final class MixBus {
    let key: BusKey                          // sorted member UIDs + clock UID (+ ad-hoc id)
    var physical: PhysicalBus                // aggregate or direct device + IOProc + LaneSet + master chain
    var generation: UInt32                   // bumped on rebuild
    var state: .stopped / .warming / .running / .fadingOut
}
final class BusRT: @unchecked Sendable {
    let lanes: LaneSet                       // existing; one lane for single device
    let mix: UnsafeMutablePointer<Float>     // maxFrames*2 stereo interleaved
    let tmp: UnsafeMutablePointer<Float>     // maxFrames*2 for ASRC / splice reads
    let inputs: Atomic<UnsafeMutablePointer<BusInputSnapshot>?>
    let observedEpoch: Atomic<UInt64>
    let masterGainBits: Atomic<UInt32>; let masterMuted: Atomic<Bool>
    let masterEQ: EQProcessor
    let masterChain: AUChainRT               // 12.3
    let masterLeveler: LoudnessEqualizer?
    let lag: LagController                   // 8.3
    let heartbeat: Heartbeat                 // lastCallbackHost, underrunCount, lateCount, ...
    let busFade: Atomic<UInt32>              // output gain used for bus crossfade, bits of Float
}
```

### 4.5 `BusKey`, `BusPlanner`

`BusPlanner` is a pure function from `(follow-default apps, explicit routes, active group, connected devices, default device)` to a list of `BusKey`s plus a `route: [AppID -> [BusKey]]`. It reuses `OutputGroup.resolvedOutputUIDs`, `resolvedClockUID`, `AudioEngine.orderedForClock` and the existing user-aggregate flattening in `planAggregate`. It is the single place that mints `BusMemberUID`. Because it is pure it is fully unit-testable (section 16).

---

## 5. Data flow per audio thread

### 5.1 Capture IOProc (one per capture aggregate)

Runs on a HAL IO thread. Input: the tap's buffer (the trailing non-NULL input buffer, as today in `processLaneBuffers`). Output buffers are NULL (output usage disabled).

```
func captureIOProc(inNow, inInputData, inInputTime, outOutputData, outOutputTime):
    hb.lastCallbackHost = mach_absolute_time()                       // relaxed
    n      = frames in tap buffer
    s0     = Int64(inInputTime.mSampleTime.rounded())
    // 1. extract stereo (tap may be >2 ch: preferred stereo pair, as today)
    // 2. VU peak on raw tap (all channels, vDSP_maxmgv), as today's maxPeak
    // 3. zero-run tracking: if peak == 0 { hb.zeroRun += n } else { hb.zeroRun = 0 }
    // 4. output gate (existing advanceOutputGate) on raw peak
    // 5. per-sample ramp: g = volumeRamp(target = mute ? 0 : volume*boost) * gate
    // 6. balance (equal-power, per app)                      [new]
    // 7. app EQ (EQProcessor.process in place)
    // 8. app AU chain (AUChainRT.render, 12.4)               [new]
    // 9. per-app leveler (LoudnessEqualizer.process, if enabled)
    // 10. NaN/Inf guard: vDSP_vclip to [-64, 64]; isfinite check on the block sum, zero block if bad
    // 11. ring.write(s0, n, samples)  + commit
    // 12. ring.meterPeak = peak after step 10
```

What moved out of the old per-tap callback: device EQ, AutoEQ, loudness compensation, soft limiter, lane processing, master EQ. What stayed: gate, ramp, app EQ, leveler, VU, mute. The first-buffer gate keeps its `Int32.max` silence hold (only the first buffer after activation is softened; [code] l.~800 comment).

Per-app mute keeps the ramp-to-zero behaviour, keeps writing zeros (so the ring stays live and VU keeps working), and stops rendering the AU chain once the ramp is silent *and* the chain's tail time has elapsed.

### 5.2 Bus IOProc (one per physical bus)

Runs on the bus aggregate's (or device's) IO thread. Output buffers are the hardware lanes; input buffers are all disabled.

```
func busIOProc(inNow, inInputData, inInputTime, outOutputData, outOutputTime):
    hb.lastCallbackHost = mach_absolute_time()
    snap = inputs.load(.acquiring); observedEpoch.store(snap.epoch)
    sOut = Int64(outOutputTime.mSampleTime.rounded());  hOut = outOutputTime.mHostTime
    framesTotal = frames of first output buffer
    zero all output buffers
    for block in splitInto(maxFrames, framesTotal):                     // maxFrames 4096 (LaneSet)
        zero mix[0..<2n]
        for i in 0..<snap.count:
            in = snap.inputs[i]; ring = in.ring
            guard ring.state == live, ring.generation == in.generation else { fade out, continue }
            read = readBlock(ring, in.rt, sOut + blockOffset, hOut, n, lag.currentL)
            switch read:                                                 // 8.4
              case .ok(ptr)        : accumulate(mix, ptr, gain ramp toward in.targetGain × fadeIn)
              case .idle           : (writer silent: ramp gain to 0, no underrun count)
              case .late           : repeat-last/zero + underrun++ ; lag.report(.late)
              case .lapped         : resync input (jump to newest - L), fade 64 frames
        lag.endBlock(slackMin: …)
        // master
        masterGain ramp (volume × mute) on mix
        masterEQ.process(mix)
        masterChain.render(mix)                                          // AU, 12.4
        masterLeveler?.process(mix)
        busLimiter(mix)                                                  // SoftLimiter + soft-clip guard
        busFade multiplier (crossfade between bus generations)
        for lane in lanes: lane.process(source: mix, … outputBuffers[lane.bufferIndex])   // existing code
```

`LaneProcessor.process` is called exactly as in `processLaneBuffers` today. Changes needed in `LaneProcessor`: add the device AU chain between loudness and limiter, add balance, and expose `latencyFrames` (12.5). Its `scratch` stays.

### 5.3 Why the master limiter moves

FineTune's `SoftLimiter` runs per tap [spec: engine research §3.5]; a sum of several limited taps can still exceed 1.0. With one sum, one limiter after the master chain (and the existing per-lane limiter after device EQ/AutoEQ) is correct and cheaper. Per-app boost up to 4x (+12 dB) therefore can exceed 1.0 inside the ring; the ring is float32 and never clips.

---

## 6. Threading and ownership

| Object | Owner / mutator | RT readers | Mechanism |
|---|---|---|---|
| `AudioEngine`, `RoutePlanner`, `BusManager`, `CaptureManager`, `AUChainController` | Main actor | none | Normal Swift concurrency. |
| `AudioRing` header + payload | Capture IOProc writes; main allocates/frees | Bus IOProcs | Release/acquire on `committedEnd`; free only after retire protocol (I7). |
| `BusInputSnapshot` | Main builds/frees | Bus IOProc | `Atomic` pointer publish + `observedEpoch` reclaim. |
| `BusInputRT`, `LagController` state | Bus IOProc only | n/a | Plain memory, single thread. |
| `AppChainRT` (EQ, leveler, ramps, `AUChainRT`) | Main writes parameters via atomics; one capture IOProc renders | Capture IOProc | Parameter atomics (existing pattern); EQ uses existing biquad atomic setup swap. |
| `LaneSet`, `LaneProcessor` | Main `apply()`; bus IOProc `process()` | Bus IOProc | Existing atomics. |
| `AUChainRT` slots | Main (instantiate, reconfigure, retire) | Capture/bus IOProc | Per-slot `Atomic<UInt8>` mode + `inRender` handshake (12.4). |
| Heartbeats | RT threads store, Sentinel/health read | n/a | `Atomic<UInt64>` relaxed. |
| `Sentinel` | Dedicated pthread | n/a | Polls heartbeats every 100 ms; may call `AudioDeviceStop` on capture aggregates. |

Rules:

- Atomics come from `Synchronization` and live in `final class` stored `let` properties (they are `~Copyable`). No `nonisolated(unsafe)` scalars for anything with a cross-thread ordering requirement; the existing aligned-scalar pattern is kept only for settings that tolerate relaxed visibility (volume, gain).
- ARC traffic on objects that are never deallocated on an RT thread is allowed (I7 guarantees it). No `Array` growth, no `String`, no `Dictionary`, no closures created per callback.
- Every IOProc is created with a **NULL dispatch queue** [hdr].
- Every helper RT thread (AU offload, 12.6) joins the bus device's `kAudioDevicePropertyIOThreadOSWorkgroup` [hdr] so the scheduler treats it as part of the audio deadline.

---

## 7. Clocking

### 7.1 What clocks exist

- **K**: the capture clock device of a capture aggregate. A bus member, per I1.
- **Bus clock**: the bus's own clock device (`group.resolvedClockUID`, or the single device). Often equal to K.
- **Source device D_src**: where the tapped app currently outputs. The tap's native timeline.

### 7.2 Decisions

1. **Capture aggregate clock = a member of the bus it currently serves, preferably the bus's clock device.** The capture aggregate is `{subdevices: [K], taps: [tap]}` with `master = clock = K`. K's output streams and all of K's input streams are **disabled in the IOProc stream usage** (`kAudioDevicePropertyIOProcStreamUsage`, same mechanism as `disableHardwareInputStreams`, which FineTune already uses and which spec §15 says keeps the interface preamps and mic permission untouched). Only the tap stream is enabled. [UNVERIFIED: that a stream-usage-disabled sub-device is not "touched" more than a sub-device in FineTune's lane aggregate; E1b.]
2. **Sub-tap drift compensation** keeps FineTune's rule: ON when D_src's clock differs from K and neither is Bluetooth/virtual, OFF otherwise. When D_src == K it is irrelevant. HAL resamples the tap to K's clock, so the ring is on K's clock regardless of D_src.
3. **Experimental alternative: tap-only aggregate** (no sub-device list). Apple's capture sample uses a sub-device too, and no source says what clocks a tap-only aggregate. If E1a shows it runs with a stable cadence and starts without powering any output, it removes invariant I1's only gray area. The code keeps `CaptureClockMode { deviceClocked (default), tapOnly (flag) }`.
4. **Ring time axis = the capture aggregate's `mSampleTime`.** It is an exact integer-valued device sample count, immune to wake-up jitter. The bus never uses wall-clock wake-up time for alignment; it uses the HAL's computed timestamps (`inOutputTime`), which are low-jitter because the HAL derives them from the device clock model.
5. **Same clock domain ⇒ offset only; different domain ⇒ ASRC.** Domain comparison reuses `clockDomain(for:)` (`kAudioDevicePropertyClockDomain`, 0 means unknown ⇒ treated as unique ⇒ ASRC). Equal rates and equal domain ⇒ bit-exact copy path (no interpolation).

### 7.3 Host-time mapping (same domain)

Each ring publishes `anchor = (s_c0, host_c0)` and `rateScalar_c` per block. The bus knows `(s_b, host_b)` from `inOutputTime` and `rateScalar_b`. Define, for a host time `h`:

```
ticksPerFrame(x) = nominalHostTicksPerFrame(fs_x) * rateScalar_x
s_x(h)           = s_x0 + (h - host_x0) / ticksPerFrame(x)
offset           = round( s_c(hOut) - s_b(hOut) )          // capture-sample = bus-sample + offset
```

`offset` is recomputed every cycle but only *applied* when the candidate differs from the applied value by at least 2 frames for 8 consecutive cycles (hysteresis). On the same device clock the true offset is constant, so after start-up the applied offset never changes; on a change the input does a re-sync with a 64-frame crossfade. Negative offsets are legal (the capture's axis simply started earlier or later than the bus's).

### 7.4 Cross-domain readers (ASRC)

Used when ring domain ≠ bus domain, or rates differ (e.g. capture at 44.1 kHz on a built-in clock, bus on a 48 kHz USB DAC).

- Nominal ratio `r0 = fs_ring * (1/rs_c) / (fs_bus * (1/rs_b))` from the two anchors, measured over a 1 s window (so it includes real clock error).
- A PI controller on the filtered slack error trims the ratio: `r = r0 * (1 + kp*e + ki*∫e)`, clamp ±500 ppm around `r0`, `e` in frames, filter time constant about 2 s, `kp = 1e-6`, `ki = 1e-8` per frame as starting values (tune in the simulator, 16.4).
- Interpolator: 32-tap Kaiser (beta 8) windowed sinc, 128 phases, linear interpolation between phases. Direct random access into the ring means **no filter history buffer**; the ring is the history. Cost [est]: 2 channels × 32 MAC × 48 k = 3 MMAC/s per ring ≈ 0.1 to 0.3 % of one M2 core. With 10 cross-domain rings that is about 1 to 3 %. Only paid when domains differ.
- Because the writer never time-stretches (it writes contiguous frames at its own clock), there are **no one-sample slips** (the BT crackle mechanism documented in `buildAggregateDescription`); all rate adaptation is smooth and on the read side.

### 7.5 Which pairs are cross-domain in practice

| Case | Capture K | Bus clock | Result |
|---|---|---|---|
| Default device D = bus clock (usual) | D | D | Same domain, offset only. |
| Group {speaker, jack}, clock = speaker; both built-in codec | speaker | speaker | Same domain. Whether the jack is the same domain as the speaker is T-unknown (E10); it only matters for HAL drift comp inside the bus aggregate, not for rings. |
| App routed to BT headset E; app plays on D | E (bus member, I1) | E | Same domain; tap D is resampled by sub-tap drift comp (ON, D and E differ). |
| Ring read by a second bus on another clock (app routed to two targets) | K1 | K2 | ASRC on the second bus only. |
| A bus whose K1 disappeared, rings still alive on K1's dead capture | K1 (dead) | K2 | Captures are rebuilt on K2 (11.7); until then readers see `.idle`. |

---

## 8. Ring sizing, fill control, underrun and overrun

### 8.1 Terms

- `B`: IO frames per cycle (bus). `B_c`: capture IO frames per cycle. Usually equal because both aggregates contain K and the HAL runs sub-devices at one size; the code never assumes it (ring is sample-addressed).
- `L`: lag in frames, per bus, between the bus's output sample `sOut` and the ring sample it reads (`a = sOut + offset - L`). Larger `L` ⇒ more latency, fewer underruns.
- `slack` of a read: `committedEnd - (a + n)`; must be ≥ 0 for a successful read.

### 8.2 Lower bound on L

The capture callback for block `k` commits at the end of its callback; the bus callback for cycle `j` needs the range ending at `sOut_j + offset - L + n`. Both callbacks are triggered by the same device clock, so the capture block that covers the needed range is complete before the bus callback if and only if
`L ≥ B_c − φ + processing_c`, where `φ` is how many frames earlier in the cycle the capture callback finishes than the bus callback starts. `φ` is unknown, scheduler dependent, usually constant for a given pair of aggregates in one session. That is why the system must **measure** it instead of assuming it.

### 8.3 `LagController` (per bus, RT-local, all arithmetic in frames)

State: `L`, `Lmin = G`, `Lmax = 2*B + G + 4*maxCaptureProcFrames`, windowed `slackMin` (over the last 2 s), `underruns` this window, `lastChangeCycle`, `silentCycles`.

- `G = max(32, B/4)` frames, raised to `2 * max(captureProcessingTimeFrames)` when any capture chain is heavy (capture IOProc measures its own render duration with `mach_absolute_time`, one load/store pair).
- **Start:** `L = B + G` (the robust default).
- **Raise (immediately, any cycle with a `.late` read):** `L += roundUp16(-slack + G)`, capped at `Lmax`. The splice is a 128-frame crossfade between the read at old `L` and the read at new `L` (both positions are inside the ring because `L` only moved further back); costs two reads for 128 frames.
- **Lower (rarely, only when safe):** if `slackMin > G + hysteresis (B/2)` for 2 s **and** all inputs are silent (`silentCycles ≥ 4`, i.e. nothing audible to splice), set `L -= (slackMin - G)` rounded down to 16 frames. Because the change happens during silence, no crossfade is needed and no artifact exists. If the bus never goes silent, `L` stays at its high-water mark (conservative, never glitches).
- **Mode:** `performanceMode.lowLatency` sets `G` to the minimum (32) and allows lowering without the silence condition using the 128-frame crossfade; default is "silence only".

Underrun counters: `lateCount`, `lappedCount`, `epochCount`, `idleCount`, exposed to the UI diagnostics and tests.

### 8.4 `readBlock` outcomes

| Outcome | Condition | Action | Counted as underrun? |
|---|---|---|---|
| `.ok` | `a >= epochStart`, `a+n <= end`, no lap | Normal. | no |
| `.beforeEpoch` | `a+n <= epochStart` (before this epoch began) | Silence for the part before `epochStart`. | no |
| `.idle` | `hostNow - lastCommitHost > 2B + 20 ms` and writer's last block already consumed | Ramp input gain to 0 over 5 ms, mark `idle`. | no (writer legitimately stopped, E3) |
| `.late` | needs frames beyond `end` while writer is live | Fill missing frames with the last good sample decayed over 32 frames, then zeros; raise `L` (8.3). | yes |
| `.lapped` | writer overwrote requested range | Jump to `end - L`, 64-frame fade. | yes (bus stalled) |
| epoch change | `epoch != seenEpoch` | Re-sync `offset` from fresh anchors, 5 ms fade-in. | no |

### 8.5 Overrun

Writer never blocks and never knows about readers. The writer overwrites oldest data. A stalled reader sees `.lapped`. Overrun cannot corrupt a healthy reader because capacity ≥ 4× the maximum lag.

### 8.6 Idle and resume

If the capture IOProc stops being called while the app is idle (E3), `committedEnd` stops. The reader sees `.idle` after the host-time test, fades the input out (no click), and keeps the input slot. When callbacks resume the writer's `s0` has jumped; the writer sees `abs(s0 - expected) > 1`, zero-fills at most half a ring, bumps `epoch`, and the reader re-syncs `offset` and fades in over 5 ms. Latency after resume equals steady-state `L`; there is no start-up penalty beyond the tap's own first-buffer behaviour.

If E3 shows callbacks continue with zeros while idle, `.idle` is never hit and tails of AU effects render naturally.

### 8.7 AU tail after capture stops (contingency)

If E3 shows capture callbacks stop on idle and the app has an AU with `tailTime > 0` (reverb, delay), the tail would be cut. Mitigation, enabled only for such chains: the **bus** thread renders the app's chain on silence for `tailTime`, writing the result into a small side ring `tailRing(app)` read like an input. Mutual exclusion between the capture thread and the bus thread rendering the same `AppChainRT` uses an `Atomic<UInt8> owner` token (0 free, 1 capture, 2 bus). Capture takes it with compare-exchange at callback start; if the bus holds it the capture callback writes its raw (pre-chain) block with a flag and skips the chain for that block (rare, a bus render of silence is a few microseconds). The bus takes the token only when `lastCommitHost` is stale by more than `2B`. This costs one atomic CAS per callback and is only compiled in when needed. [UNVERIFIED trigger: E3.]

---

## 9. Re-routing as pointer swap, and what still recreates a tap

### 9.1 What a re-route is

```
route(app) : [BusKey]      // desired, main-thread value
```

Applying a route change is:

1. Make sure every target bus exists and is running (create in the background if not, 9.3).
2. For each bus that gains the app: publish a new `BusInputSnapshot` containing `BusInput(ring, generation, targetGain: 1)` with `rt.gain = 0`, `fadeIn = 10 ms`.
3. For each bus that loses the app: publish a snapshot where the input's `targetGain = 0`; a snapshot without the input follows once `rt.gain < 1e-4` (observed via an atomic on the bus, or simply after 50 ms on a main-actor timer; no RT feedback is required).
4. Done. The ring was written continuously the whole time. Both buses read the same frames for about 10 to 50 ms, so the crossfade is between two renderings of the same audio; because both buses may have different lane delays, a brief comb filter can be audible (same as today's dual-aggregate crossfade).

No tap, aggregate, IOProc, AU instance or EQ state is touched. Cost: one snapshot allocation on main. This covers: user changes the output device of an app, group turns on/off for follow-default apps, an app is added to an ad-hoc device set.

### 9.2 What still requires recreating a tap (or capture)

| Trigger | Why it cannot be a pointer swap | What is rebuilt | Gap handling |
|---|---|---|---|
| Source device changes (default output moved to D' and the app follows; or the app itself switches device) | The stream tap is bound to `deviceUID` + `stream` (`CATapDescription.initWithProcesses:andDeviceUID:withStream:` [hdr]); after the app's stream moves to D', tap on D sees nothing. | New tap on D' (+ capture aggregate), new ring. Old capture retired after the new one delivers. | **Source hop**: old ring fades out (`.idle`), new ring fades in; the app's audio is on only one device at a time, so no overlap is needed. Pre-creating the D' tap before BetterTune itself calls `setDefaultDevice` removes the native leak (tap autostart reads from the first frame). External default changes are reactive: up to hop + L of native leak or silence. |
| Capture clock device K disappears or must change (K unplugged, K's rate changed, K left every bus) | K is in the capture aggregate's composition. | Capture aggregate (tap can be reused if D_src unchanged: destroy aggregate, create new aggregate with the same tap id). | Ring `.idle`, then new epoch. |
| App's process set changes (helper processes appear) | Tap `processes` list is fixed at creation, unless `kAudioTapPropertyDescription` accepts a live update (E4). | Prefer in-place description update; else recreate tap. | Same as health recovery (below). |
| System path exclusion list changes (a new app gets its own capture) | The "system" tap excludes apps by process object. | Prefer in-place `kAudioTapPropertyDescription` update (E4); else recreate with a short overlap. | Overlap: both the system ring and the new app ring carry the app for ≤ 50 ms; the system input gain is ramped to 0 only after the app ring is live (`.ok` for 2 cycles) ⇒ at worst a brief doubling at -3 dB each (equal-power ramps), never a hole. |
| Tap format changes (D_src sample rate or channel layout changed) | Tap format is the source stream format. | Tap + aggregate. | Source-hop path. |
| Health recovery (zero-stall, callbacks absent while app is running) | The HAL object is suspect. | Tap + aggregate; DSP state kept. | Ring `.idle` then new epoch; 20 s cooldown as today. |

### 9.3 Why process-mixdown taps are not used

A device-independent tap (`stereoMixdownOfProcesses`) would make source hops a pointer swap too, but it captures *all* the process's audio, including streams to devices outside the bus, and mutes them under `mutedWhenTapped`. That would violate the guitar requirement for any DAW that also plays a click on the built-in output. This design therefore uses **device-bound stream taps only**, accepting source-hop recreation. The only exception allowed behind a feature flag: apps whose `kAudioProcessPropertyDevices` output list is a subset of bus members, rechecked on every property change, may use a process tap; demotion on change has a mute race of one listener latency, so it is off by default (E7 measures the race).

### 9.4 Direct and guitar apps

An app in `directApps`, an app with live input I/O (`kAudioProcessPropertyIsRunningInput`) when auto-direct is on, or an app that currently outputs only to non-bus devices (`kAudioProcessPropertyDevices` output scope ⊄ source candidates) gets **no capture at all**. Because every other tap is bound to a bus-member source device, the HAL cannot route such an app's UMC stream into a tap. AmpliTube → UMC202HD is therefore untouched by construction, not by policy.

---

## 10. Latency budget

### 10.1 Model

- `T = B / fs`, one IO cycle.
- "Direct" = app playing straight to the device (no BetterTune).
- Today's single-IOProc path: `h_tap` = tap hop ≈ 1 `T` [spec §5.4, GitHub #98 discussion; not measured here, experiment T3/E5].
- Mix bus path: `h_tap + L`, where `L` is the ring lag (8.3). Master/device DSP: 0 for biquads (`LaneProcessor` has no lookahead). Plugin latency is added explicitly (section 12.5).
- Added latency relative to today = `L`.

### 10.2 Table (ms; frames in brackets)

`G = max(32, B/4)`. "Robust" = `L = B + G`. "Tuned" = `L = G + phase`, with phase 0 / B/2 as best / typical.

| fs | B | T | Today (h_tap) | Robust L | Robust total | Added vs today | Tuned L (best / typical) | Tuned total (best / typical) |
|---|---|---|---|---|---|---|---|---|
| 44.1 kHz | 128 | 2.90 | 2.90 | 160 fr = 3.63 | 6.53 | +3.63 (+1.25 cycles) | 32 / 96 fr = 0.73 / 2.18 | 3.63 / 5.08 |
| 44.1 kHz | 256 | 5.80 | 5.80 | 320 fr = 7.26 | 13.06 | +7.26 | 64 / 192 fr = 1.45 / 4.35 | 7.25 / 10.15 |
| 44.1 kHz | 512 | 11.61 | 11.61 | 640 fr = 14.51 | 26.12 | +14.51 | 128 / 384 fr = 2.90 / 8.71 | 14.51 / 20.32 |
| 48 kHz | 128 | 2.67 | 2.67 | 160 fr = 3.33 | 6.00 | +3.33 | 32 / 96 fr = 0.67 / 2.00 | 3.33 / 4.67 |
| 48 kHz | 256 | 5.33 | 5.33 | 320 fr = 6.67 | 12.00 | +6.67 | 64 / 192 fr = 1.33 / 4.00 | 6.67 / 9.33 |
| 48 kHz | 512 | 10.67 | 10.67 | 640 fr = 13.33 | 24.00 | +13.33 | 128 / 384 fr = 2.67 / 8.00 | 13.33 / 18.67 |

Device-intrinsic latency (built-in speaker reports 1017 frames = 23.1 ms at 44.1 kHz [spec]) and Bluetooth (150 to 300 ms) dwarf these numbers for those targets; the bus path matters most for wired/USB/ jack targets.

### 10.3 Reduction levers

1. IO buffer: 64 or 128 frames on bus members only (never on a device outside the bus, I1; the existing rule "no IO-buffer request if the group contains an audio interface" stays [spec §15]).
2. Tuned mode (8.3): `L` converges to `G + phase`.
3. `idle` rings cost nothing; AU chains with 0 latency add 0.
4. Rejected: reading the ring "in the future" (a read of frames the writer has not written yet) is impossible without a prediction model; no.

### 10.4 What the bus never adds

- Direct apps: 0 (never tapped).
- Per-app work happens on the capture thread during the same cycle as the tap hop; it does not add a cycle.
- The sum adds no latency; the lanes add only user delay and AU PDC.

---

## 11. Lifecycle for every event

Notation: M = main actor, C = capture IOProc, B = bus IOProc. "Gap" is the worst-case audible discontinuity beyond the unavoidable.

| # | Event | Steps | Audible result / gap |
|---|---|---|---|
| 1 | **App starts audio** | M (`AudioProcessMonitor` "running"): if bus for the app's route is not running, start it first (I9); create tap + capture aggregate on D_src with clock K (`tapautostart`), ring slot allocated; `AudioDeviceStart(capture)` returns on first audio. C: first block, gate armed, writes ring. B: snapshot already contains the input with `fadeIn = 5 ms`; reads after lag. The system path (`.system(D_src)`, always armed) carries the very first 0.2 to 0.5 s. | The sound starts after `h_tap + L`; no click (5 ms fade-in plus gate). If the capture was pre-armed (always-on) there is no creation cost. |
| 2 | **App stops audio** | C stops being called (E3) or writes zeros. B: `.idle` after `2B + 20 ms`; input fades out 5 ms; capture aggregate stays armed (always-on) but the app's AU tail renders if needed (8.7). M: 30 s later `cleanupStaleTaps` as today. | Silent, no click. |
| 3 | **App re-routed** (same source) | 9.1. | Gapless, 10 ms crossfade. |
| 4 | **Source device change** (default moved; app switches device) | M: create capture' on D'/K' (K' = clock of the serving bus), new ring'. Hand-over: the AppPath's `AppChainRT` is rendered by capture' only once capture is retired: M sets `chainHandoff` (atomic) to the new capture; old capture finishes its current callback, sees the flag at the next callback and writes zeros; epoch bump. B: old ring `.idle` fade-out 5 ms, new ring fade-in 5 ms (both in the same snapshot publish). | If BetterTune itself changed the default device and pre-created the tap, no leak; otherwise up to `h_tap + L` of native or silent audio. Never a double. |
| 5 | **Group membership change** (add/remove member, clock change) | M: `BusPlanner` yields a new physical bus for the same logical bus. Build `bus'` (aggregate, LaneSet, master chain with cloned AU instances from fullState, 12.7). Start `bus'` with `busFade = 0`. Publish `bus'` snapshot identical to `bus`'s. Warm 100 ms (AU state, lane delay lines fill). Crossfade: `bus.busFade 1→0`, `bus'.busFade 0→1` over 50 ms. Stop and destroy `bus` after the fade. Removal where the device stays connected: first mute the lane (gain 0, instant, glitch-free), rebuild lazily. | Gapless unless members' latencies differ (comb for 50 ms). Cost: one aggregate, no taps. |
| 6 | **Device connect** (jack plugged, USB DAC) | M: if a group becomes available (`autoActivate`), same as 5 with route re-pointing (new default device ⇒ source hop for all follow-default apps, event 4, pre-created because BetterTune sets the default itself). If the device is only a new candidate, nothing happens to audio. | As 4/5. |
| 7 | **Device disconnect** | (a) Non-clock member of a bus: HAL removes sub-device; M handles `kAudioDevicePropertyDeviceIsAlive` listener: mute lane at once (fade 10 ms), rebuild bus' without it (event 5). (b) Clock member K: bus aggregate dies; M rebuilds bus' on the next clock; all captures clocked by K are rebuilt on K'. Rings `.idle` meanwhile. (c) Source device D_src (tap target): tap dies; source hop. Policy `onMemberLoss` from `OutputGroup` unchanged. Health: if the bus IOProc stops, the Sentinel fails open (13.2). | A gap of `bus build time` (aggregate create + ready ≈ tens of ms, [est]) is unavoidable for (b)/(c); (a) is gapless. |
| 8 | **Sample-rate change** | `kAudioDevicePropertyNominalSampleRate` listener on **every bus member and every capture K** (not only Bluetooth, fixing #463). In-place rate writes silence a running aggregate [code], so: ring writers on K stop (`.idle`); M builds bus' at the new rate, rebuilds affected captures; `LaneProcessor`, EQ, AU chains reconfigure for the new rate while the old bus is stopped (12.5). Sentinel does not trip because the planned stop is flagged `expectedStop`. | Dip of the rebuild duration (≈ aggregate create + ready); no garbage because the old IOProc is stopped before the HAL rate change completes whenever the rate change was ours or announced (`kAudioDevicePropertyNominalSampleRate` change notification may arrive after the fact; then the old bus is force-silenced via `busFade`/zero before rebuild, as `recreateForOutputRateChange` does). |
| 9 | **Bluetooth A2DP ↔ SCO** | Same as 8 for the BT device: if BT is only a lane, only the bus is rebuilt (captures keep K = built-in; this is why `orderedForClock` never picks BT as clock). If BT is K (BT-only target), captures are rebuilt too. Sub-tap drift comp OFF for BT [code]. The 300 ms BT warm-up of the old crossfade code becomes the bus warm-up (BT: 300 ms). SCO mono 16 kHz: lane channel mode forced mono; ring readers use ASRC for the rate difference. | Same gap as 8 plus BT link renegotiation. |
| 10 | **Bus underrun** | `.late` reads: lag raised (8.3), counters; if `lateCount` > 5 per 10 s at `Lmax`, set `bus.degraded`, tell UI, suggest a larger IO buffer. | One short repeat/zero-fill per event, then stable. |
| 11 | **Capture stall / zero input while running** | Sentinel/health: `zeroRun > 3 s` while `IsRunningOutput`, or no callbacks for 6 s. M: recreate the capture (keep DSP), 20 s cooldown. | Ring idles, then new epoch. |
| 12 | **App quits** | `AudioProcessMonitor`: M retires the capture after the stale-grace (30 s today) or immediately if the process object vanished; ring `state = retiring`; B fades the input out; slot freed via snapshot epoch. | Silent. |
| 13 | **Group switched off / on by user** | Route re-point (9.1) from bus(group) to bus(single); the group bus is idle-stopped after `idleStopDelay`. | Gapless crossfade. |
| 14 | **BetterTune quits** | Orderly: M stops buses with a 20 ms fade, then stops captures (audio returns natively), destroys aggregates in order (`TapResources.destroy`: stop, destroy IOProc, destroy aggregate, destroy tap). | Brief native resume. |
| 15 | **BetterTune crashes** | See 13.1. | Native audio returns when the HAL drops our process's taps. |
| 16 | **Sleep / wake** | On `NSWorkspace.willSleep` M stops buses and captures; on wake it waits for the device list to settle (500 ms debounce) then rebuilds like a cold start. | Silent across sleep. |
| 17 | **IO buffer size change** | M rebuilds captures and buses (HAL applies the new size on restart); lag controller restarts at `L = B + G`. | Dip of rebuild. |
| 18 | **Performance mode on** | M stops all captures (native audio resumes at once because nothing reads taps), then idle-stops buses. | Instant native. |
| 19 | **Direct-app toggle** | Destroy the app's capture (audio native) or create it. | One `h_tap + L` discontinuity (inherent to tapping a live stream). |
| 20 | **AU chain edit / bypass / reorder** | 12.4 slot mode machine with 10 ms dry/wet crossfade; structural changes (add/remove plugin) build the new chain off-thread, then swap the `AUChainRT` slot pointer at a callback boundary with a 10 ms crossfade between old and new chain outputs (both rendered for that window). | Gapless. |

---

## 12. Audio Unit hosting

Scope: AUv2 and AUv3 effect units in three places: **app chain** (capture thread, per app), **master chain** (bus thread, after the sum), **device chain** (per lane, inside `LaneProcessor`, before the limiter).

### 12.1 Model

```swift
struct AUSlotSpec: Codable {            // persisted
    var componentDescription: AudioComponentDescription (type, subtype, manufacturer)
    var name: String; var enabled: Bool; var mix: Float   // dry/wet 0...1 (host-side)
    var fullState: Data?                // PropertyListSerialization of AUAudioUnit.fullState
    var processMode: .isolated / .inProcess
}
struct AUChainSpec: Codable { var slots: [AUSlotSpec] }   // max 8 per chain

@MainActor final class AUChainController {          // owns instances, produces the RT-side object
    func instantiate(spec) async -> AUChainRT
    func snapshotSpec() -> AUChainSpec               // reads live fullState (main thread)
    func duplicate() async -> AUChainRT              // new instances from snapshotSpec (12.7)
}
final class AUChainRT: @unchecked Sendable {        // what the IOProc sees
    let slots: UnsafeMutablePointer<AUSlotRT>; let count: Int   // fixed capacity 8
    func render(planar: UnsafeMutablePointer<UnsafeMutablePointer<Float>>, frames: Int, sampleTime: Float64, hostTime: UInt64)
    var latencyFrames: Atomic<Int32>                 // sum of active slots' reported latency
}
final class AUSlotRT {
    let mode: Atomic<UInt8>        // 0 off, 1 active, 2 fadingIn, 3 fadingOut, 4 fault, 5 retiring
    let inRender: Atomic<UInt8>    // 1 while the IOProc is inside renderBlock
    let render: AURenderBlock      // captured once on main
    let pull: AURenderPullInputBlock
    let abl: UnsafeMutablePointer<AudioBufferList>   // 2 buffers (planar), allocated for maxFrames
    var dryScratch: UnsafeMutablePointer<Float>       // for dry/wet and fades, maxFrames*2
    var budgetFrames, overBudgetStreak, lastRenderNanos
    let tailFrames: Atomic<Int32>
}
```

### 12.2 Instantiation (AUv2 and AUv3, in-process and out-of-process)

- Discovery: `AVAudioUnitComponentManager.shared().components(matching:)` for type `kAudioUnitType_Effect` and `kAudioUnitType_MusicEffect`. Exclude generators/instruments/format converters. Plugin metadata (name, manufacturer, version) is stored; the component is resolved by (type, subtype, manufacturer) each launch.
- Instantiate on main: `AUAudioUnit.instantiate(with: desc, options: opts) { unit, error in ... }` (async form). Options: `.loadOutOfProcess` for third-party plugins by default (crash isolation; AUv2 plugins are hosted through Apple's AU hosting service when asked), `.loadInProcess` for Apple built-in AUs and for plugins the user marks "in-process" (lower latency, no XPC). The mode is persisted per plugin (`processMode`).
- Configure on main before any render: `inputBusses[0].setFormat(fmt)`, `outputBusses[0].setFormat(fmt)` with `fmt = AVAudioFormat(standardFormatWithSampleRate: bus.sampleRate, channels: 2)` (float32 non-interleaved); `maximumFramesToRender = busMaxFrames (1024, or 4096 if IO size ≥ 1024)`; `isRenderingOffline = false`; `allocateRenderResources()`.
- Channel support: read `channelCapabilities`; if the unit only accepts mono or an unusual layout, wrap as "dual mono" (two instances) or refuse and tell the user. Mono-in/stereo-out units are refused in v1.
- Failure paths: instantiate error or timeout (5 s) ⇒ slot `fault`, chain continues without it.

### 12.3 The three chain locations

| Chain | Runs in | Instances | Input | Notes |
|---|---|---|---|---|
| App | Capture IOProc, step 8 of 5.1 | one per app per chain (state lives in `AppChainRT`) | the app's stereo block | Latency applies only to that app (no inter-app PDC; documented). |
| Master | Bus IOProc, after the master EQ | one per physical bus (a bus rebuild clones it, 12.7) | the sum | Latency `M` is common to all lanes; shown in UI as part of bus latency. |
| Device | `LaneProcessor` stage after loudness, before limiter | one per (bus, lane) | that lane's stereo block | Latency `A_i` participates in lane alignment (12.5). |

CPU scaling: app chains run on the capture threads (parallel across apps); master and device chains run on the bus thread once per bus, which is exactly why stateful effects (compressor, limiter, reverb) now see the mix.

### 12.4 Rendering on the audio thread

Per slot and per block (`frames ≤ maximumFramesToRender`):

1. Preconditions: `mode ∈ {active, fadingIn, fadingOut}`.
2. `inRender.store(1, .releasing)`. (If `mode == retiring` after this store, undo and skip: this closes the race with the main thread.)
3. Deinterleave the interleaved stereo block into two preallocated planar buffers (the `abl` buffers; one pass, `vDSP_ctoz`-style or a plain loop; only when the chain has at least one active slot).
4. Set `abl.mBuffers[i].mDataByteSize = frames*4`, `mData = planes[i]`, `mNumberChannels = 1`.
5. Build `AudioTimeStamp` on the stack: `mSampleTime` = the IOProc's sample time (monotone), `mHostTime`, flags `SampleTimeValid | HostTimeValid`.
6. `status = render(&actionFlags, &ts, frames, 0, abl, pull)`. The `pull` block (`AURenderPullInputBlock`) was created once on main; for an in-place effect it copies/aliases the input planes into the buffer list it is handed (or is a no-op when the AU is given the same buffers). `render` and `pull` are `let` properties of the slot, so there is no closure allocation; ARC traffic is permitted by I7.
7. Time the call with two `mach_absolute_time()` reads; update `lastRenderNanos`.
8. `status != noErr`, non-finite output (`vDSP_sve` of the block is NaN/Inf), `|peak| > 100` (+40 dBFS), or `lastRenderNanos > 0.7 * T` for 8 consecutive blocks ⇒ `mode = fault`, `pendingFaultReason` set, output replaced by the dry input (10 ms crossfade). The main thread polls `mode == fault` every 250 ms, shows a badge and offers re-instantiation from the last good `fullState`. No logging on the RT thread.
9. `inRender.store(0, .releasing)`.

Planar to interleaved is done once per chain, not per slot.

`maximumFramesToRender` rule: the bus splits a hardware block into pieces of at most `maximumFramesToRender` (as `LaneSet.maxFrames = 4096` already does).

Dry/wet and bypass: the host handles `mix` and bypass with its own gain pair (`wet*mix + dry*(1-mix)`), crossfading 10 ms on change, rather than calling `shouldBypassEffect` (which the AU may implement non-smoothly). While `mode == off` the slot is not rendered and `unit.reset()` is called by main (never concurrently with render, guarded by `inRender == 0`).

Parameters: set from main via `parameterTree` (`AUParameter.value`/`setValue(_:originator:)`); AU implementations schedule these safely for the render thread. Tempo-aware effects get a `musicalContextBlock` returning a fixed tempo/time signature (nothing to sync to).

Format or sample-rate change: a chain is reconfigured only while its renderer is stopped (bus stopped or slot `retiring` with `inRender == 0` confirmed by main spin-wait, ≤ 2 ms): `deallocateRenderResources()`, set formats and `maximumFramesToRender`, `allocateRenderResources()`, re-read `latency` and `tailTime`. Because every rate change rebuilds the bus (event 8), this happens in the build step with no concurrent render.

**Retire protocol (I7) for AU slots:** main sets `mode = retiring`; spin on `inRender == 0` (main thread only, bounded 50 ms, then proceed anyway after force-stopping the owning IOProc); only then deallocate render resources and release the unit.

### 12.5 Latency compensation

Per slot: `latencyFrames = Int32(unit.latency * sampleRate)` (re-read on KVO of `latency`, on main). Chain latency is the sum over active, non-bypassed slots (bypassed slots contribute 0 after their fade).

- **Master chain latency `M`**: adds to bus latency uniformly. UI shows `M`.
- **Device chains.** Let `A_i` be lane `i`'s chain latency, `A_max = max_i A_i`, `d_i` the user delay. The applied lane delay is `d_i + (A_max - A_i)`. The HAL already compensates *hardware* sub-device latencies inside the aggregate [spec §15 DL-5]; AU latency is inside the IOProc and invisible to the HAL, which is why lanes must align it themselves. Delay changes reuse the existing 20 ms crossfaded delay (`LaneProcessor.targetDelay`). A lane delay request above `maxDelayFrames` clamps and flags a UI warning ("compensation exceeds 1 s ring").
- **App chains.** An app's chain latency delays only that app. No cross-app PDC in v1 (apps are independent sources; a future per-bus "align apps" option could add per-input delay).
- **Out-of-process units** add measured transport latency (0 or 1 block, 12.6); it is included in `latencyFrames`.

### 12.6 Out-of-process and slow plug-ins

Out-of-process units render through XPC with shared memory; a hung or slow extension can block the caller of `renderBlock`. Two protections:

1. **Deadline detection** (12.4 step 8) disables a repeatedly slow unit.
2. **Offload mode** for out-of-process units (default for them): `AUOffloadHost` runs the render on a dedicated RT worker thread joined to the bus device's IO workgroup (`kAudioDevicePropertyIOThreadOSWorkgroup` [hdr]) with a one-block pipeline. The IOProc writes block `n` into an SPSC input queue and reads block `n-1`'s result from an output queue; if the result is late the IOProc substitutes dry (crossfaded) and counts a miss. The chain's `latencyFrames` includes the extra block. The bus thread therefore never blocks on another process. In-process units skip the offload and render inline (zero extra latency).

Out-of-process crash: observe `kAudioComponentInstanceInvalidationNotification` (and a non-noErr status such as `kAudioComponentErr_InstanceInvalidated`); the slot goes `fault`, dry passes through, main re-instantiates with the last saved state on user confirmation (auto-retry once after 3 s).

### 12.7 State persistence, UI windows, duplication

- **State.** `AUAudioUnit.fullState` (a `[String: Any]` property list, which also covers AUv2's `kAudioUnitProperty_ClassInfo`) is serialized with `PropertyListSerialization` (binary) into `AUSlotSpec.fullState`. Saved: on plug-in UI close, on a 2 s debounce after any `parameterTree` change (observer added via `token(byAddingParameterObserver:)`), before bus/app path rebuild (to duplicate), and at app quit. Restored: after `allocateRenderResources()` only if the spec's plug-in version matches or the plug-in accepts it (otherwise defaults, UI badge).
- **UI.** `requestViewController(completionHandler:)` returns an `AUViewController` (for AUv2 the AU host service supplies the Cocoa view or a generic UI). It is hosted in a plain `NSWindow` per slot; window frame persisted per slot id. The UI is bound to the "live" instance of the current bus generation; during a bus crossfade (11.5) both generations exist, parameter edits are mirrored to both for the ~150 ms overlap, and the window rebinds to the new instance after the crossfade (re-`requestViewController`).
- **Duplication on rebuild.** `AUChainController.duplicate()`: (1) `snapshotSpec()` reads each live unit's `fullState` on main, (2) instantiate the same component for the new generation, (3) apply state, set formats for the *new* rate, allocate render resources, (4) the new chain starts rendering during the bus warm-up (100 ms) so its state (filters, reverb tail build-up) is settled before the fade-in. The old instance is retired after the bus fade completes. Latency is re-read from the new instance.
- **Presets.** Chains can be saved as named `AUChainSpec` files (JSON + embedded fullState Data) and applied to any location.

### 12.8 Constraints on which AUs are allowed

Effects only, stereo-capable (2 in / 2 out), float32, no `kAudioUnitProperty_OfflineRender`-only units, no units that require a sidechain bus (v1), no view-less units without parameters. A unit that sets `supportsMPE`/instrument types is rejected.

---

## 13. Failure handling

### 13.1 Crash safety

1. `mutedWhenTapped` [hdr: "no audio is sent from the process to the audio hardware" only for the duration of the read activity] means a dead BetterTune stops reading taps, so the HAL routes the apps' audio to the hardware again. In the ring design the *capture aggregates* are the readers, so they are the thing that must die with the process; they do, because they are private aggregates and the HAL tears down a client's objects on process exit.
2. `CrashGuard` keeps tracking every created aggregate (capture and bus) and destroys them in the signal handler (existing mechanism, slot limit raised from 64 to 128).
3. At next launch `OrphanedTapCleanup` destroys aggregates whose name begins with `BetterTune-cap-` or `BetterTune-bus-` (extends the existing `BetterTune-` prefix match, which already covers both).
4. Direct-device buses (single device, no aggregate, 4.4) leave nothing behind at all.
5. The tap objects are private to our process; an orphaned tap object does not outlive the process. [UNVERIFIED across a hard `kill -9` plus quick relaunch: E11.]

### 13.2 Fail-open when the process is alive but the bus is not

The unique hazard of a playthrough bus: captures keep reading (and muting) while the bus is stalled or dead. Defence in depth:

1. **Sentinel thread** (pthread, no main-run-loop dependency, started before any capture): every 100 ms reads each bus's `lastCallbackHost` and each capture's `lastCallbackHost`. If a *running* bus has no callback for 300 ms, or a bus reports `lappedCount` growth 3 cycles in a row with zero progress, the Sentinel calls `AudioDeviceStop` on every capture aggregate that feeds only that bus (and on the others it zeroes their inputs' target gain via the snapshot's atomic). Native audio returns within 400 ms. It also flips `bus.state = .failed`, which wakes the main actor to rebuild.
2. `kAudioDeviceProcessorOverload` listener on each bus device: counts overloads; sustained overload (> 20 in 5 s) raises `L` and disables the heaviest AU slot.
3. AU fault handling (12.4/12.6) removes the most likely cause of a stalled bus callback.
4. Main-thread deadlock: Sentinel keeps working because it never waits for main.

### 13.3 Other failures

| Failure | Detection | Response |
|---|---|---|
| Tap delivers zeros while process runs (Apple forum 825780, [spec §5.5]) | `zeroRun` vs `IsRunningOutput` | Recreate capture (11.11). |
| Capture aggregate creation fails or not ready in 2 s | OSStatus / `waitUntilReady` | Retry once; else the app plays natively (no tap) and a UI badge shows "not processed". |
| Bus aggregate creation fails | OSStatus | Fall back to a direct-device bus on the clock device alone (lanes reduced to one) and notify. |
| Ring slot table full (64) | allocation fails | Oldest idle app capture is retired (it re-arms on demand). |
| Time-to-ready too long for a device | timer | Show "device waking", keep native. |
| AU fault | 12.4 | Auto-bypass + badge. |
| Reader lapped repeatedly | counters | Sentinel (13.2.1). |

### 13.4 Health monitoring (kept)

Same 2 s tick, now with three signals per capture (`lastCallbackHost`, `framesWritten` advancing, `zeroRun`) and two per bus (heartbeat, `lateCount`). `hasRecentAudioCallback` and `isHealthCheckEligible` keep their meaning on `CaptureInstance`. The recovery cooldown remains 20 s.

---

## 14. FineTune feature preservation

| Feature | Where it lives now |
|---|---|
| Per-app VU meters | Capture IOProc peak on raw tap input (step 2) as today; `ring.meterPeakBits` additionally exposes the post-chain peak. UI reads atomics at 30 Hz. |
| Per-app volume ramps / boost / mute | Capture step 5, ramp coefficient from the capture's sample rate, 30 ms; mute ramps to zero. |
| Health monitoring and recovery | 13.4. |
| Tap prewarm | Always-on capture aggregates armed with `tapautostart`; plus pre-created taps before BetterTune changes the default device (11.4); plus the system path carries the first moments of brand-new apps. Prewarm also covers the bus (warm-up before fade-in) and AU instances. |
| Crossfaded device switching | Route crossfade (9.1) and bus crossfade (11.5); the dual-tap `CrossfadeState` machinery is deleted. |
| System sounds | System path capture per source device D with `initExcludingProcesses:andDeviceUID:withStream:` (exclude app captures, direct apps, own bundle ID via `bundleIDs`, macOS 26+). `OutputGroup.includeSystemSounds = false` simply omits that route. Runaway guard: if the system ring's energy tracks the bus output (E8), the system path is disabled and the user is told. |
| Performance mode | Stops captures (nothing taps ⇒ native). Latency mode additionally sets the bus buffer to 64/128 on bus members and `G = 32` (8.3). |
| Per-device software volume / loudness compensation | Moved to the lane: `loudnessVolume = deviceVolume * master` (the per-app part of today's `appVolume` factor is dropped; loudness compensation now follows the *mix* level, not one app). Behaviour change, documented in release notes. |
| AutoEQ per device | Lane stage (was already per lane); now applies once to the mix, so it no longer runs N times. |
| Master EQ | Bus stage (was per tap). |
| Per-app leveler (LoudnessEqualizer) | Capture stage; additional bus-level leveler is the master leveler. |
| Output groups, lanes, delay, trim, channel, polarity, mute/solo | Unchanged `LaneProcessor`. |
| User-aggregate flattening, stacked rules | `planAggregate` reused for bus plans; buses are always non-stacked (single stream devices included) because every output goes through lanes. |

---

## 15. Migration plan from the current code

### 15.1 New files (target: `FineTune/Audio/Bus/`)

`AudioRing.swift`, `RingTable.swift`, `BusInput.swift` (BusInput, BusInputRT, snapshot, retire), `LagController.swift`, `RingReader.swift` (readBlock, offset/hysteresis, ASRC), `ASRC.swift` (kernel tables, polyphase), `MixBus.swift` (+ `BusRT`), `BusCallback.swift` (the IOProc body, `nonisolated`), `BusPlanner.swift` (pure), `BusManager.swift`, `CaptureInstance.swift`, `CaptureCallback.swift`, `AppPath.swift` (+ `AppChainRT`), `CaptureManager.swift`, `Sentinel.swift`, `Heartbeat.swift`, `AU/AUChainSpec.swift`, `AU/AUChainController.swift`, `AU/AUChainRT.swift`, `AU/AUOffloadHost.swift`, `AU/AUWindowController.swift`.

### 15.2 Kept (moved or lightly edited)

`TapResources.swift` (add `captureAggregateName`, tap reuse on aggregate rebuild), `CrashGuard.swift` (slot count), `OrphanedTapCleanup.swift`, `OutputGate` logic from `ProcessTapController` (move to `CaptureCallback`; `advanceOutputGate` stays `nonisolated static` and its tests `OutputGateTests` stay green), `SoftLimiter.swift` (used by bus and lanes), `EQProcessor`, `BiquadProcessor`, `LoudnessEqualizer`, `LaneLayout.swift`, `OutputGroup.swift`, `EchoTracker`, `AudioDeviceMonitor` and friends.

### 15.3 Changed

- `LaneProcessor.swift`: add device AU chain slot, balance, `latencyFrames`; `LaneSet` gains `chainLatencies` and the alignment pass (12.5). `process(...)` signature unchanged.
- `ProcessTapController.swift` (1967 lines): split. Tap creation (`createProcessTap`, `outputStreamIndex`, `preferredStereoChannels`, `disableHardwareInputStreams`, `inputStreamUsageFlags`, `isTapSourceVirtual`, `buildAggregateDescription` minus lanes) becomes `CaptureInstance`; `processAudioCallback` steps 1 to 11 become `CaptureCallback`; `planAggregate`, `makeLaneSet`, `applyIOBufferIfSafe`, `clockDomain` move to `BusPlanner`/`MixBus`.
- `ProcessTapControlling.swift`: replace by `AppCapturing` (volume, mute, EQ, leveler, audioLevel, health) and `BusControlling` (master, lanes, IO buffer). Fakes in tests follow.
- `AudioEngine.swift`: routing code (`setDevice`, `routeFollowsDefaultApps`, `updateTapForCurrentMode`, `ensureTapWithDevices`, `ensureTapExists`, `recreateTap`, `handleBTDeviceSampleRateChanged`, `handleDeviceDisconnected/Connected`, `handleDefaultDeviceChanged`) is rewritten to emit `RouteIntent`s into `RoutePlanner`/`BusManager`; group code (`activateOutputGroup`, `laneSettingsMap`, `refreshAllLaneSettings`) stays but targets buses. Health monitor adapts (13.4). The priority state machine, input device lock, notifications and `OutputGroup` logic are untouched.
- `TapInitialState`: split into `AppInitialState` (EQ, volume, leveler, AU chain spec) and `BusInitialState` (master EQ, lane settings, master AU spec, IO buffer).
- `SettingsManager`: persist `AUChainSpec` for app, device (per UID) and master; add `directApps`, `idleStopDelay`.

### 15.4 Removed

`createSecondaryTap`, `promoteSecondaryToPrimary`, `cleanupSecondaryTap`, `performCrossfadeSwitch`, `performDestructiveDeviceSwitch`, `CrossfadeOrchestrator.swift`, `CrossfadeState.swift` (and `CrossfadeStateAdversarialTests`), `processMappedBuffers`, `processLaneBuffers`, the secondary EQ/AutoEQ/loudness processors, per-tap `SoftLimiter` call.

### 15.5 Phases (each shippable behind `settings.engine = .legacy | .mixBus`)

| Phase | Content | Exit criteria |
|---|---|---|
| P0 | `AudioRing`, `RingReader`, `LagController`, `ASRC`, simulator harness, pure `BusPlanner`; no Core Audio | All unit tests of section 16 green, TSan clean. |
| P1 | `MixBus` with direct-device bus + `LaneSet`, reading rings fed by a **test signal writer** (no taps). | E13 (bus-only latency) and E14 (multi-device lanes alignment) pass on the built-in speaker. |
| P2 | `CaptureInstance` + capture aggregate (device-clocked) for one app; route = one bus. | E1, E2, E3, E5 recorded. If E1 or E2 fail, stop and read section 18. |
| P3 | System path, source hop, route crossfade, bus crossfade, Sentinel. | Lifecycle table events 1 to 9, 13 to 18 reproduced with built-in only. |
| P4 | AU hosting (master, device, app), PDC, UI. | E15 to E18. |
| P5 | Remove the legacy engine and its tests; default switched to mix bus. | Soak (E20). |

`BetterTuneTests` file mapping: `AudioEngineOutputGroupTests`, `AggregatePlanTests`, `ProcessingPipelineTests`, `LaneProcessorTests`, `OutputGateTests` are adapted; `CrossfadeStateAdversarialTests` is deleted with its subject.

---

## 16. Test plan (no hardware)

All of these run in `xcodebuild test` on this Mac with only the built-in speaker present, because no test starts real IO.

### 16.1 Ring and reader (unit)

- `AudioRingTests`: contiguous write/commit/read round trip; wrap at `capacity`; zero-fill gap; `epoch` bump on discontinuity; `abs(s0 - expected) <= 1` absorption; NaN/Inf guard; capacity formula for `B = 64…4096`.
- `RingConcurrencyTests` (2 writer-reader thread pairs and 1 writer + 3 readers, 10^7 frames, random block sizes and random stalls): every read either returns exactly the frames written (a counter pattern, checked sample by sample) or an explicit failure class; never torn data. Run under Thread Sanitizer.
- `RingReaderTests`: offset hysteresis (jitter ±1 never moves the applied offset; a persistent ≥ 2 frame shift for 8 cycles does, with crossfade); `.late/.lapped/.idle/.beforeEpoch` classification; idle→resume re-sync; fade lengths.
- `ASRCTests`: ratio sweep 0.9 to 1.1 and ±500 ppm; THD+N below -90 dB for a 1 kHz tone; DC and Nyquist behaviour; continuity across block boundaries; bit-exact bypass when ratio is exactly 1.
- `LagControllerTests` driven by a **callback-schedule simulator** (16.4): robust start; raise on late; lower only during silence; no oscillation under bounded jitter; convergence time; `Lmax` clamp.

### 16.2 Mixer and routing

- `BusMixerTests`: N rings with known sine/impulse payloads summed once equals the analytic sum within 1e-6; master volume/mute ramp; lane delay applied once; limiter after sum; output buffers of unused channels are zero; `LaneLayout` mapping with fake buffer lists (reuse existing fixtures).
- `RouteSwapTests`: publish snapshot A to B with identical rings; energy-conserving crossfade (equal-power) within 0.1 dB; no sample discontinuity > threshold (derivative check); swap while rings are in `.idle`; swap racing a lag change.
- `SnapshotRetireTests`: epoch-based reclamation never frees a snapshot a simulated RT thread still holds (RT thread loop in a test, TSan + allocation counter); retire when the bus is stopped.
- `BusPlannerTests` (pure): follow-default and explicit routes; group on/off; user-aggregate flattening; BT never clock; ad-hoc sets; stable `BusKey`; I1 (`BusMemberUID` is the only type accepted by write APIs).

### 16.3 Capture path

- `CaptureCallbackTests`: call the callback body directly with synthetic `AudioBufferList`s (stereo and 8-channel taps, trailing-buffer detection as in `ProcessingPipelineTests`); gate, ramp, mute, balance, EQ order; ring content equals reference model; VU peak over all channels; zero-run counter; processing-time measurement.
- `AppChainHandoffTests`: two simulated captures with a source hop; DSP state continuity (biquad state, leveler) across the hop; exactly one renderer at any time (assert via token).

### 16.4 Callback-schedule simulator (the main hardware-free tool)

A deterministic, single-threaded "logical clock" that invokes a capture callback and a bus callback in a configurable order each cycle, with configurable phase offset `φ`, jitter distribution, occasional missed cycles, rate error in ppm (for cross-domain), idle periods, device-rate changes. It produces the sequence of reads and underruns. All lag, ASRC and idle tests run on it, plus a "latency report": for an impulse injected at a known capture sample, the bus output sample index gives measured `L`; assert it equals the designed `B + G` (robust) or converges to `G + φ` (tuned) at B = 128/256/512 and 44.1/48 kHz, reproducing the table in 10.2.

### 16.5 RT-safety tests

- Allocation test: wrap callback loops (`capture`, `bus`, `readBlock`, `AUChainRT.render`) in `malloc_zone_statistics` checks (blocks_in_use delta = 0 over 10^5 iterations).
- Symbol audit script (CI): `nm`/`otool` on the callback objects for forbidden calls (`swift_allocObject`, `objc_msgSend` outside the whitelisted AU block call, `os_log`, `pthread_mutex_lock`).
- TSan on all concurrency tests; a `#if DEBUG` `RTGuard` marks the current thread as RT and asserts in `Atomic`-adjacent helper functions that lock/allocation entry points are not reached.

### 16.6 AU hosting (offline, no hardware)

- Use Apple built-in units: `AUGraphicEQ`/`AUNBandEQ`, `AUDynamicsProcessor`, `AUPeakLimiter` (lookahead, nonzero `latency`), `AUDelay`, `AUReverb2` (`tailTime`), `AUMatrixReverb`. Instantiate in-process with `AUAudioUnit.instantiate`, configure formats, render through `AUChainRT` driven by the simulator.
- `AUChainRenderTests`: planar buffers, `maximumFramesToRender` splitting, bit-identical bypass (mix 0), dry/wet math, ordering of multiple slots, format change at 44.1→48.
- `AULatencyTests`: `AUPeakLimiter` latency read; two lanes with different chain latencies align (impulse arrival times equal) via the compensation formula; latency change during playback re-aligns through the delay crossfade without discontinuity.
- `AUStateTests`: `fullState` round trip, `duplicate()` produces equal parameter values and equal output for the same input.
- `AUFaultTests`: a test `AUAudioUnit` subclass registered with `AUAudioUnit.registerSubclass` that (a) sleeps longer than the budget, (b) emits NaN, (c) returns an error status, (d) posts an invalidation notification. Each must end in `fault` with dry passthrough and no output glitch beyond the 10 ms crossfade.
- `AURetireTests`: main-thread retire while a simulated RT thread renders in a tight loop never crashes (TSan, `inRender` handshake).
- Offload: `AUOffloadHost` unit tests with a mock out-of-process unit that delays its result; bus never blocks; late results are replaced by dry and counted.

### 16.7 Lifecycle state machines

`LifecycleTests` drive a `FakeCoreAudio` (protocol-wrapped create/destroy/start/stop of aggregates, taps, IOProcs, property listeners) through every event in section 11: start/stop apps, reroute, source hop, member add/remove, connect/disconnect of K, rate change, BT switch, sleep/wake, crash simulation, Sentinel fail-open. Assertions: object counts balanced (no leaked taps/aggregates), invariant I1 never violated (no write to a UID outside the bus set, recorded by the fake), ordering of destroy calls, the expected number of created objects (route change creates 0, bus rebuild creates 1 aggregate and 0 taps).

---

## 17. Hardware experiments still needed

Hardware today: built-in speakers only. Later: jack device, USB interface (UMC202HD), Bluetooth. Each experiment states what it settles and pass/fail.

| ID | Needs | Question | Method | Pass criterion / consequence |
|---|---|---|---|---|
| E1a | built-in | Does a **tap-only** aggregate (no sub-device list) run, at what cadence, and what clocks it? | Create tap + aggregate without sub-devices, log `inInputTime` deltas. | Runs with stable cadence ⇒ use `tapOnly` and I1 gray area vanishes. Otherwise device-clocked stays. |
| E1b | built-in | Device-clocked capture aggregate with K's output and input streams disabled: does it write anything to K, change K's latency, raise a mic indicator, or keep K awake after stop? | `pmset -g assertions`, orange dot, `kAudioDevicePropertyLatency` before/after, loopback silence. | No audible/latency/permission side effects. Fail ⇒ E1a path or Angle 3 variants. |
| E2 | built-in | **Two aggregates on the same K: capture and bus. Are their `mSampleTime` axes locked? What is the phase φ and its jitter?** | Log `(sampleTime, hostTime)` of both IOProcs for 10 minutes at B = 64/128/256/512; compute offset stability and callback order. | Offset constant ±1 frame; φ jitter < G. Else `L` must be larger and tuned mode is not viable (section 18). |
| E3 | built-in | When the tapped app is idle, do capture callbacks stop or continue with zeros? Does `tapautostart` re-arm after silence? | Pause/resume music, log callbacks. | Determines whether 8.7 (tail pump) is needed. |
| E4 | built-in | Can `kAudioTapPropertyDescription` be set live to change the process list (device-bound and exclusive taps) without glitch or mute change? | Set on a running tap; listen to the output. | Pass ⇒ no recreation for helper processes and system-path exclusion. |
| E5 | built-in + loopback (cable from jack or mic acoustic) | Real latency: direct vs today's one-IOProc path vs ring bus, at B = 128/256/512, 44.1/48 kHz. | Click track, record output, cross-correlate (`scripts/probe`). | Reproduces table 10.2; if `h_tap` ≠ 1 T, update the table. |
| E6 | built-in | Minimum safe `L` as a function of φ; effect of `kAudioDevicePropertyIOCycleUsage` and workgroup joining on callback order. | Sweep `L` downward until `.late`; set IOCycleUsage on bus vs capture. | Learn whether tuned mode reaches `G + φ` and whether bus can be biased to fire later. |
| E7 | built-in | Mute race when a process tap is demoted (flag in 9.3). | Start a tone to two devices, tap, destroy tap, measure the hole. | Quantifies; feature stays off by default. |
| E8 | built-in | System path with own-bundle exclusion via `bundleIDs`: feedback-free? Does the bus output ever reach the system ring? | Play tone through bus, measure system ring RMS. | Zero. Else switch to PID-based exclusion and the runaway guard. |
| E9 | built-in | Idle bus power: assertions with bus running silent vs stopped (#465), start latency of a stopped bus on D when D is already awake. | `pmset -g assertions`, timing. | Sets `idleStopDelay` default and whether the system bus can stay warm. |
| E10 | jack | Do speaker and jack play at the same time? Same clock domain? Does the bus aggregate need drift comp between them? Start alignment? | Probe (`scripts/probe`), aggregate of both, alignment click test. | If not simultaneous: spec B2. Domain decides HAL drift comp inside the bus. |
| E11 | built-in | `kill -9` BetterTune while apps are tapped: how long until native audio returns? Orphan aggregates/taps after relaunch? | Kill during playback, record. | Returns < 200 ms and nothing orphaned; else tighten CrashGuard. |
| E12 | built-in | Sentinel fail-open: freeze the bus IOProc with a debug sleep; time until audio returns. | Debug hook. | < 400 ms. |
| E13 | built-in | Direct-device bus (IOProc on hardware, no aggregate) vs aggregate bus: latency, CPU, multichannel mapping. | Compare. | Confirms the single-device shortcut. |
| E14 | jack or USB or BT | Multi-device lane alignment with bus (HAL latency compensation + AU PDC), delay resolution. | Click train per lane, mic. | Within 1 ms after auto-compensation. |
| E15 | built-in | In-process vs out-of-process AU render cost and blocking behaviour; XPC stall injection. | Apple AUs and a stalling extension. | Sets default `processMode` and whether offload is mandatory for out-of-process. |
| E16 | built-in | Master AU chain CPU and deadline margin at B = 64/128 with 1 to 4 heavy plug-ins. | Instruments. | Sets per-bus plug-in budget indicator. |
| E17 | USB | Interface in a group: stream-usage rules, no IO-buffer writes, no input power, no sample-rate writes; DAW with UMC unaffected. | Run AmpliTube/Logic loopback latency before/after (spec O3). | ±0.1 ms, zero writes. |
| E18 | BT | A2DP↔SCO switch with BT as a lane and as K: dip length, any garbage, no sample-slip crackle; ASRC for rate differences. | Call app, listen/record. | Dip only; no crackle. |
| E19 | built-in | Can an aggregate's tap list or sub-device list be edited while running (`FullSubDeviceList`/`TapList` set)? | Try on a private aggregate. | If yes, bus rebuilds could become in-place (not required). |
| E20 | all | 8-hour soak: random start/stop of apps, device plug/unplug, rate changes, BT toggles. | Script + `scripts/probe`. | No leaks, no stuck mute, counters sane. |

---

## 18. Risks, decision points and fallbacks

1. **The minimum added lag is real.** About +1.25 IO cycles by default, down to about +0.25 to +0.75 with tuning (10.2). If the user wants SoundSource-grade effects *and* near-zero added latency, this angle is the wrong shape; the cause is hand-off between two independently scheduled callbacks. Mitigation inside the angle: tuned mode, 64/128-frame buffers on bus members, and keeping direct/guitar apps out of the system entirely.
2. **E2 is the crux.** If the capture and bus aggregates on the same K do not share a stable sample axis, the offset logic (7.3) degrades to host-time alignment with jitter, and `L` must grow to cover it. Fallback: let one aggregate host *both* the tap and the output (today's shape) but publish its processed per-app audio into the ring for a summing bus aggregate (a hybrid; the ring API is unchanged, only which aggregate runs the capture changes).
3. **E1b.** If a stream-disabled sub-device in the capture aggregate still touches K (power, latency), `tapOnly` (E1a) or accepting K = the device already running for the app's own playback are the options.
4. **Thread count.** N capture threads + B bus threads wake at the same instant each cycle. On an M2 Air (4 performance + 4 efficiency cores) this is fine for tens of apps [est]; E16 and E20 verify.
5. **Tails after idle (8.7)** only if E3 shows callbacks stop.
6. **Stateful per-device effects on two buses.** A device in two buses (rare) is mixed by the HAL after both; device AU chains are duplicated per bus. Documented limitation.
7. **Behaviour changes** for users: loudness compensation follows the mix, per-app limiter removed, new lag. All three are listed in release notes.
8. **Why not process-mixdown taps for pointer-swap source hops:** it violates the guitar safety rule for apps that also play to a non-bus device (9.3).

**When this angle is the right one:** the user wants effects on the mix and per-device, wants cheap and gapless re-routing and bus rebuilds, and accepts +1.25 cycles on processed apps (≈ 7 ms at 256 frames/44.1 kHz) with direct apps unaffected. If E2 shows the sample axes are not stable, or measured added latency is unacceptable at the user's chosen buffer size, prefer a design that keeps a single IOProc per target (tap and output in the same aggregate) and sums per-app audio inside it.

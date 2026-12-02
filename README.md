<p align="center">
  <img src="assets/bettertune-logo.svg" width="128" height="128" alt="BetterTune logo">
</p>

<h1 align="center">BetterTune</h1>

<p align="center">
  <strong>Per-app volume, output groups with per-device delay, and EQ for your Mac.</strong><br>
  Free, open source, and it stays out of the way of your instruments.
</p>

<p align="center">
  <a href="https://github.com/studio-baeks/BetterTune/releases/latest/download/BetterTune.dmg"><img src="assets/download-badge.svg" alt="Download for macOS" height="48"></a>
</p>

<p align="center">
  <a href="https://github.com/studio-baeks/BetterTune/releases/latest"><img src="https://img.shields.io/github/v/release/studio-baeks/BetterTune?style=flat-square&labelColor=1c1c1e&color=0A84FF" alt="Latest release"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-GPL--3.0-3a3a3c?style=flat-square&labelColor=1c1c1e" alt="GPL-3.0"></a>
  <img src="https://img.shields.io/badge/macOS-26%2B-3a3a3c?style=flat-square&labelColor=1c1c1e&logo=apple&logoColor=white" alt="macOS 26+">
  <a href="https://bettertune.studiobaeks.com"><img src="https://img.shields.io/badge/web-bettertune.studiobaeks.com-3a3a3c?style=flat-square&labelColor=1c1c1e" alt="Website"></a>
</p>

---

## Why BetterTune exists

macOS has never let you set the volume of one app on its own. Thanks to [Ronit Singh](https://github.com/ronitsingh10) and [FineTune](https://github.com/ronitsingh10/FineTune), everyone can now do it, for free, from the menu bar: per-app volume, per-app routing, EQ, AutoEQ headphone correction. FineTune is excellent work, and BetterTune is built directly on it.

Living with FineTune day to day, though, a few problems kept getting in the way:

- **Multi-device output is per app.** You can send one app to several devices, but you cannot make the whole Mac, alerts included, play through your speakers and your headphone jack at once.
- **No per-device delay.** When two devices play together they never line up: the built-in speakers lag by about 23 ms, a Bluetooth speaker by 150 to 300 ms. The sound smears, and FineTune has no way to compensate.
- **Apps are tapped by default.** Every app goes through FineTune, which adds roughly one I/O buffer of latency (10 to 13 ms by the maintainer's own numbers). That is fine for a video and a problem when you play guitar through an audio interface and monitor in AmpliTube or a DAW.
- **The input lock fights audio interfaces.** "Lock Input Device" is on by default, and it can switch your default input back after you pick your interface.
- **AutoEQ only reaches the first device.** In a multi-device output the correction is applied once to a shared buffer, so your headphones get it and nothing else does.
- **The first moments of a sound are lost.** A start-up gate silences the first 200 ms and fades in over another 40 ms, which clips guitar attacks and short effects.
- **Smaller things.** The clock device is picked by sorting UIDs, media keys only change the default device in multi-output, a Bluetooth reconnect can drop the multi-output, the first 0.2 to 0.5 s of a new app's audio goes out unprocessed, and there is no master EQ.

The full list, with issue numbers, is in [docs/research/finetune-engine.md](docs/research/finetune-engine.md#5-known-problems-github-ronitsinghfinetune).

BetterTune is the answer to that list. Every FineTune feature is still here. On top of it sits an audio engine designed around groups of outputs and around leaving your instruments alone.

## What BetterTune adds

| | |
| --- | --- |
| **Output groups** | Combine two or more output devices into one named group, such as "Desk" (built-in speakers plus the headphone jack). A group can be the system output, so everything the Mac plays comes out of every member. The group has one master volume and mute, and the media keys control it. The clock device leads, and the other members run with macOS drift compensation, so devices with separate clocks are resampled to follow it. |
| **Per-device delay** | Each member gets its own delay from 0 to 1000 ms in 1-sample steps (about 21 microseconds at 48 kHz). Changes crossfade over 20 ms, so dragging the slider never clicks. **Auto align** sets the delays from each device's reported latency. It is a starting point, and you finish by ear. |
| **Test tones and alignment** | A click train, a member-by-member tone, and mono pink noise help you line devices up by ear. When two devices are out of step the noise sounds hollow and hissy, and when they line up the sound collapses to one point. |
| **Guitar and DAW safety** | Apps that talk to your interface directly are never touched. In performance mode, apps that are recording input are left alone and tone processing steps aside, as you choose in Settings. See [Performance safety](#performance-safety). |
| **Master EQ** | A 10-band EQ on the whole system, which FineTune users have asked for repeatedly. It costs nothing when it is off or flat. |
| **Device EQ and AutoEQ per device** | Every member of a group has its own 10-band EQ and its own AutoEQ profile. Headphones get their correction and speakers get theirs. |
| **Per-device trim, channels, polarity** | Level-match devices, swap or fold channels, or flip polarity. Mute and solo members while you align. |
| **A limiter on every lane** | A soft limiter at the end of each device lane keeps boost and EQ from clipping. |
| **Audio Unit effects (Mix bus engine)** | Insert Audio Unit plugins on the master chain (Settings, Audio) or on a device (in the device inspector). Per-app plugin chains are not shown in the panels in 0.1.2. Third-party plugins render on a separate worker, so a plugin that hangs falls back to the dry sound instead of stalling the Mac's audio; a plugin that keeps crashing is quarantined. Latency is compensated across devices. |
| **Group member EQ and base device** | Each member of a group can have its own EQ that applies only while the group plays, and you choose which member's clock the group follows. |
| **Alert sounds and a metronome** | Boost and EQ macOS alert sounds and pick their output. A metronome in the popup plays through BetterTune's own output, including groups. |
| **Sleeps when idle** | When nothing plays, BetterTune stops its own audio I/O so it does not keep the Mac awake. |
| **Korean** | The interface is available in English and Korean and follows the system language. |
| **Everything FineTune does** | Per-app volume and 4x boost, per-app EQ, routing, device priority and auto-restore, loudness compensation, input devices, Bluetooth connect, DDC monitor volume, media keys and HUD, URL schemes, themes. |

## FineTune and BetterTune

| | FineTune | BetterTune |
| --- | :---: | :---: |
| Per-app volume, boost, mute | Yes | Yes |
| Per-app EQ and routing | Yes | Yes |
| AutoEQ headphone correction | One device | Every device |
| Loudness compensation | Yes | Yes |
| All system audio (every app and alerts) to several devices | Per app only | Output groups |
| Per-device delay | No | Yes, sample-accurate |
| Alignment test signals | No | Yes |
| Master EQ | No | Yes |
| Device EQ | No | Yes, per device |
| Per-device trim, channel and polarity | No | Yes |
| Media keys in multi-device output | Default device only | Whole group |
| Clock device for multi-output | Sorted by UID | You choose, built-in first |
| Apps that bypass the tap (DAWs, amp sims) | Manual ignore list | Built-in list, performance mode (input apps) |
| Input lock default | On | Off |
| Start-up gate on new streams | 200 ms silence and 40 ms fade | 5 ms fade only when a stream starts |
| First moments of a new app's audio | Unprocessed for 0.2 to 0.5 s | Caught by a catch-all tap |
| macOS | 15 and later | 26 and later |
| License | GPL-3.0 | GPL-3.0 |

BetterTune is a fork and says so. If FineTune does what you need, use FineTune: it is a great app and supports macOS 15.

## Install

BetterTune needs **macOS 26 (Tahoe) or later**.

### Homebrew

```bash
brew install --cask studio-baeks/tap/bettertune
```

The cask clears the quarantine flag for you, so the app opens normally.

### DMG

1. Download `BetterTune.dmg` from the [latest release](https://github.com/studio-baeks/BetterTune/releases/latest).
2. Open it and drag BetterTune into Applications.
3. Open BetterTune once (see the next section if macOS refuses).

### First launch on an app that is not notarized

BetterTune is signed with a stable self-signed certificate (*Studio Baeks Code Signing*), not an Apple Developer ID, and it is not notarized. Gatekeeper therefore warns the first time you open a downloaded copy. This is expected, and you only do it once.

1. Open BetterTune from Applications. macOS says it cannot verify the app. Click **Done**.
2. Open **System Settings, Privacy & Security** and scroll to the Security section.
3. Click **Open Anyway** next to BetterTune, then confirm with your password or Touch ID.

Or, from Terminal:

```bash
xattr -dr com.apple.quarantine /Applications/BetterTune.app
```

You can check what you downloaded: the signature is stable across releases (`codesign -dvv /Applications/BetterTune.app` shows the certificate name) and every update is also verified with an EdDSA signature before it installs.

### Permissions

| Permission | Why | When |
| --- | --- | --- |
| Screen & System Audio Recording | Lets BetterTune capture the audio it processes. | First time it processes audio |
| Microphone | Input device levels. Not needed for output features. | Only if you open the Input tab |
| Accessibility | Media keys. | Only if you turn media keys on |
| Bluetooth | Connecting paired devices from the menu bar. | Only if you use it |
| Notifications | Device and group events. | Optional |

Because every release is signed with the same certificate, macOS keeps your permissions when BetterTune updates. If you ever see no audio and a permission looks granted, remove BetterTune from the list in System Settings and add it again.

### Updates

BetterTune checks for updates with [Sparkle](https://sparkle-project.org). Updates are signed and verified before they are installed. You can turn automatic checks off in Settings.

## Quick start

A desk with the Mac's built-in speakers and a pair of speakers or headphones on the headphone jack:

1. Plug the headphone jack device in and click the BetterTune icon in the menu bar.
2. Open **Settings, Output Groups** and create a group named **Desk**. Add **MacBook Speakers** and **External Headphones**. Leave the built-in speakers as the clock device.
3. Click the **Desk** row in the output list. Everything the Mac plays now comes out of both.
4. Expand the group and click **Auto align**. It sets each delay from the latency the device reports. That is only a starting point: reported latency is often off, especially over Bluetooth. Finish by ear. Open the group's alignment tools and play the click train, and raise the delay on the faster device until the clicks land together. Fine-tune with the pink noise: when the hiss turns into a single point, you are aligned.
5. Put **Desk** above the built-in speakers in the output priority list. From now on, plugging the jack in switches **Desk** on, and unplugging it falls back to the built-in speakers.

Everything else works the way it does in FineTune: per-app sliders in the popup, and a click on any row opens its settings panel. The pencil icon reorders devices, and in that mode the info button on a device opens the device inspector.

## Performance safety

Playing an instrument through an audio interface needs the shortest path possible. BetterTune is built so it cannot add to it.

- **It only captures what is going to the group's clock device.** If an app sends its sound straight to your interface, BetterTune never sees it. There is nothing to tap, so there is no extra buffer.
- **It never touches devices that are not group members.** No IOProc, no aggregate device, and no sample rate, buffer size or hog-mode change on any device unless you ask for it in the inspector.
- **Known direct apps are left alone.** Logic Pro, GarageBand, MainStage, Ableton Live, Pro Tools, Cubase, Studio One, Reaper, Bitwig Studio, FL Studio, AmpliTube, Guitar Rig, BIAS FX, Neural DSP plugins, and call apps (FaceTime, Zoom, Teams, Discord, to protect echo cancellation) are never tapped. You can edit the list.
- **Performance mode.** One button (or hotkey) in the popup header, or an automatic condition (a DAW is running, an interface is in use elsewhere). Outside it, every app, recording apps included, is tapped and routed normally. Inside it, Settings › Audio decides what stays: apps that use input play directly (a per-app switch, "Send to groups while using input", keeps one routed anyway), EQ and effects can be bypassed, and loudness and the leveler can be bypassed. All three are on by default. Devices on the protected list are always left alone.
- **No start-up gate.** New streams fade in over 5 ms and nothing else is delayed.
- **The input lock is off by default.** Pick your interface and it stays picked.
- **Audio thread rules.** No allocation, locks, logging or Objective-C calls in the render callback. Parameters travel as atomics.
- **If BetterTune stops, sound comes back.** Every tap mutes the original path only while BetterTune is reading it. Quit or crash and your audio returns to the device it was meant for.

Note that the Mac's built-in speakers add about 23 ms of their own delay. For monitoring a guitar you should listen on your interface's headphone output, which BetterTune never touches.

## URL schemes

Automate BetterTune from Terminal, Shortcuts, Raycast or scripts with `bettertune://` links: volume, mute, per-app routing, output groups, per-device delay, master volume and performance mode. See [docs/guide/url-schemes.md](docs/guide/url-schemes.md).

```bash
open "bettertune://set-output?group=Desk"
open "bettertune://performance-mode?on=true"
```

## More guides

- [AutoEQ and headphone correction](docs/guide/autoeq.md)
- [URL schemes](docs/guide/url-schemes.md)
- [Troubleshooting](docs/guide/troubleshooting.md)
- [Feature specification](docs/spec.md) (Korean)
- [Release process](docs/release.md)

## Building from source

You need Xcode 26 and macOS 26.

```bash
git clone https://github.com/studio-baeks/BetterTune.git
cd BetterTune
open FineTune.xcodeproj
```

The Xcode project and Swift module keep the name FineTune to stay close to upstream and make merging easy. The built product is BetterTune.app.

From the command line, without a developer certificate:

```bash
xcodebuild -project FineTune.xcodeproj -scheme FineTune -configuration Debug \
  -derivedDataPath build/DerivedData.noindex \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= build
```

An ad-hoc signed build asks for the audio permission again after every rebuild. To avoid that, sign your own builds with any stable certificate. See [CONTRIBUTING.md](CONTRIBUTING.md) for the rest, and [docs/release.md](docs/release.md) for how releases are made.

## Credits and license

BetterTune is a fork of [FineTune](https://github.com/ronitsingh10/FineTune) by Ronit Singh. The per-app tap engine, the popup, AutoEQ handling and most of the app you see are his work. Thank you. If FineTune is useful to you, you can support Ronit on [Ko-fi](https://ko-fi.com/ronitsingh10).

Other projects BetterTune builds on: [Sparkle](https://sparkle-project.org) for updates, [AutoEQ](https://github.com/jaakkopasanen/AutoEq) for headphone profiles, and the research and prototypes listed in [docs/research](docs/research). See [NOTICE](NOTICE) for the full attribution.

- FineTune, Copyright (c) 2026 Ronit Singh
- BetterTune, Copyright (c) 2026 Studio Baeks

Licensed under the [GNU General Public License v3.0](LICENSE).

---

<p align="center">
  <a href="https://bettertune.studiobaeks.com">bettertune.studiobaeks.com</a> · Made by <strong>Studio Baeks</strong>
</p>

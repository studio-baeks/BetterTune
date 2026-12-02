# URL Schemes

Control BetterTune from Terminal, shell scripts, [Shortcuts](https://support.apple.com/guide/shortcuts-mac), [Raycast](https://raycast.com), or any app that can open URLs. This makes it easy to automate volume changes, build keyboard shortcuts, or integrate BetterTune into your workflow.

## Actions

| Action | Format | Description |
|--------|--------|-------------|
| Set volume | `bettertune://set-volumes?app=BUNDLE_ID&volume=PERCENT` | Set volume (0–100, or up to 400 with boost; see [Boost](#boost)) |
| Step volume | `bettertune://step-volume?app=BUNDLE_ID&direction=up` | Nudge volume up or down by ~5% |
| Set mute | `bettertune://set-mute?app=BUNDLE_ID&muted=true` | Mute or unmute an app |
| Toggle mute | `bettertune://toggle-mute?app=BUNDLE_ID` | Toggle mute state |
| Set device | `bettertune://set-device?app=BUNDLE_ID&device=DEVICE_UID` | Route an app to a specific output |
| Reset | `bettertune://reset` | Reset all apps to 100% and unmuted |
| Set output | `bettertune://set-output?group=NAME_OR_ID` | Turn an output group on (system output plays on all its devices) |
| | `bettertune://set-output?device=DEVICE_UID` | Switch to a single device (turns any group off) |
| | `bettertune://set-output?default` | Turn any group off and use the highest-priority connected device |
| Set delay | `bettertune://set-delay?group=NAME_OR_ID&device=DEVICE_UID&ms=MS` | Set a group member's delay (0–1000 ms) |
| Set master volume | `bettertune://set-master-volume?volume=PERCENT` | Set the output group master volume (0–100) |
| Toggle group | `bettertune://toggle-group?group=NAME_OR_ID` | Turn an output group on or off |
| Performance mode | `bettertune://performance-mode?on=true` | Stop all processing so instruments and DAWs play untouched (`on=false` resumes, `on=toggle` or no parameter toggles) |

## Boost

`volume` above 100 turns on boost. BetterTune picks the smallest boost tier (2x, 3x or 4x) that reaches the value and scales the volume so the result is exact:

| `volume` | Result |
|----------|--------|
| 0–100 | Gain only, boost off (1x) |
| 150 | 2x boost at 75% |
| 250 | 3x boost at 83% |
| 400 | 4x boost at 100% |

Values above 400, negative values and non-numbers are ignored. Setting 100 or less always turns boost off.

## Output groups

`group` accepts a group's name (case-insensitive) or its id. If two groups share a name, the URL is ignored; use the id instead. `set-delay` uses the active group when `group` is left out, and `device` must be a member of the group. `set-master-volume` is a percentage of full gain, like `set-volumes`. Actions that need a group do nothing when the group is unavailable (a required device is disconnected).

For `set-output`, give exactly one of `group`, `device` or `default`.

## Examples

```bash
# Set Spotify to 50% volume
open "bettertune://set-volumes?app=com.spotify.client&volume=50"

# Set different volumes for different apps at once
open "bettertune://set-volumes?app=com.spotify.client&volume=80&app=com.hnc.Discord&volume=40"

# Mute multiple apps at once
open "bettertune://set-mute?app=com.spotify.client&muted=true&app=com.apple.Music&muted=true"

# Step Discord volume down
open "bettertune://step-volume?app=com.hnc.Discord&direction=down"

# Route an app to a specific device
open "bettertune://set-device?app=com.spotify.client&device=YOUR_DEVICE_UID"

# Reset everything
open "bettertune://reset"

# Boost a quiet video app to 250%
open "bettertune://set-volumes?app=com.apple.Safari&volume=250"

# Turn on the "Desk + Speakers" output group
open "bettertune://set-output?group=Desk%20%2B%20Speakers"

# Go back to a single device
open "bettertune://set-output?device=YOUR_DEVICE_UID"

# Delay one speaker in the active group by 12.5 ms
open "bettertune://set-delay?device=YOUR_DEVICE_UID&ms=12.5"

# Set the group master volume to 40%
open "bettertune://set-master-volume?volume=40"

# Flip a group on or off
open "bettertune://toggle-group?group=Desk"
```

## Use Cases

**Meeting mode** — Mute everything except your video call app:

```bash
open "bettertune://set-mute?app=com.spotify.client&muted=true&app=com.apple.Music&muted=true"
```

**Focus playlist** — Set music to a low background level and silence notifications:

```bash
open "bettertune://set-volumes?app=com.spotify.client&volume=30&app=com.apple.systemuiserver&volume=0"
```

**Gaming setup** — Boost a game and lower Discord:

```bash
open "bettertune://set-volumes?app=com.game.example&volume=400&app=com.hnc.Discord&volume=40"
```

These commands work in Terminal, shell scripts, Automator, Raycast script commands, macOS Shortcuts (using "Open URL"), and any other tool that can open URLs.

## Finding Bundle IDs

App names shown in BetterTune map to bundle IDs. Common ones:

| App | Bundle ID |
|-----|-----------|
| Spotify | `com.spotify.client` |
| Apple Music | `com.apple.Music` |
| Chrome | `com.google.Chrome` |
| Safari | `com.apple.Safari` |
| Discord | `com.hnc.Discord` |
| Slack | `com.tinyspeck.slackmacgap` |
| Zoom | `us.zoom.xos` |
| Firefox | `org.mozilla.firefox` |
| Arc | `company.thebrowser.Browser` |

To find any app's bundle ID:

```bash
osascript -e 'id of app "App Name"'
```

## Finding Device UIDs

In BetterTune, click the pencil icon to enter edit mode, tap the **info button** on a device row to open the device inspector, then click the copy button next to the UID to put it on the clipboard.

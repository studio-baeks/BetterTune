# Release process

How a BetterTune release is built, signed, shipped and updated, where the keys live, and what to do when something is lost. BetterTune has no Apple Developer account, so the app is signed with a self-signed certificate and is not notarized. Updates are protected by Sparkle's EdDSA signature.

## Overview

```
scripts/release.sh <version> [--publish] [--dry-run]
```

1. Preflight: unlocks the signing keychain, checks the identity and keys, picks the build number (highest appcast build + 1, or `--build N`).
2. `xcodebuild archive` (Release) with the version passed on the command line, signed with *Studio Baeks Code Signing*, hardened runtime on.
3. The app is copied out of the archive. `-exportArchive` is not used because it needs an Apple team ID.
4. `BetterTune.dmg` is built with `hdiutil` (volume name "BetterTune", the app and an Applications symlink) and signed.
5. `sign_update` signs the DMG with the Sparkle key and the signature is verified again.
6. An item is added to `appcast.xml` (minimum system version 26.0, release notes link to the GitHub release).
7. The cask in the Homebrew tap gets the new `version` and `sha256`.
8. With `--publish`: the GitHub release is created with the DMG attached, then the appcast commit and the tap commit are pushed.

Without `--publish` nothing leaves the Mac. The script commits `appcast.xml` in this repo and the cask in the tap locally. With `--dry-run` it builds and signs everything but leaves `appcast.xml`, the tap and GitHub alone: the would-be appcast and cask are written to `build/release.noindex/<version>/` and shown as diffs.

### Cutting a release

```bash
git switch main && git pull
scripts/release.sh 0.2.0 --dry-run          # optional rehearsal
scripts/release.sh 0.2.0 --publish --notes notes.md
```

Requirements: Xcode 26, `gh` logged in with push access to `studio-baeks/BetterTune` and `studio-baeks/homebrew-tap`, a clean working tree, and HEAD already pushed (the release tag is created on it). The Homebrew tap is expected at `~/Projects/Side Projects/homebrew-tap` (override with `BETTERTUNE_TAP_DIR`). Pre-release versions such as `0.2.0-beta.1` are published as GitHub pre-releases.

Output of a run is under `build/release.noindex/<version>/` (ignored by git): `BetterTune.app`, `BetterTune.dmg`, `archive.log`, the appcast item and the cask. Delete the folder when you are done.

### Release notes

Sparkle shows the GitHub release page as the release notes, so write them in the GitHub release. Pass `--notes <file>` or let GitHub generate them from merged work. In both cases the script adds a final line to the notes, `SHA-256 (BetterTune.dmg): <hash>`, so a download can be checked with `shasum -a 256 BetterTune.dmg`. A dry run prints that line. With generated notes the line is appended by editing the release right after it is created.

## Signing

| Item | Value |
| --- | --- |
| Identity | `Studio Baeks Code Signing` (self-signed, RSA 2048, SHA-256, `extendedKeyUsage=codeSigning`, valid 20 years from 2026-11-30) |
| Keychain | `~/Library/Keychains/studiobaeks-signing.keychain-db` |
| Keychain password | `~/Personal/BetterTune Keys/signing-keychain-password.txt` |
| Backup of the identity | `~/Personal/BetterTune Keys/studiobaeks-codesign.p12`, password in `studiobaeks-codesign-p12-password.txt`, certificate in `studiobaeks-codesign-cert.pem` |
| Certificate SHA-1 | `34A1E606DC3A68335D71AE0D874C50A3C69C1C5B` |

The keychain is on the user keychain search list (added to it, nothing replaced) and has no auto-lock timeout. `scripts/release.sh` unlocks it with the stored password, so no dialog appears. The certificate is deliberately not trusted in the system trust store: `security find-identity -v` shows it as not trusted, and `codesign --sign "Studio Baeks Code Signing"` works anyway.

Why a stable identity matters: macOS ties the System Audio Recording permission to the app's designated requirement. With a stable certificate that requirement is the same in every release (`identifier "com.studiobaeks.BetterTune" and certificate root = H"34a1e606..."`), so users keep their permission across updates. If the certificate is ever replaced, every user is asked again.

Hardened runtime stays on. The release build adds one entitlement, `com.apple.security.cs.disable-library-validation`, generated into `build/release.noindex/<version>/release.entitlements` from `FineTune/FineTune.entitlements`. Without a Team ID, library validation would refuse the embedded Sparkle frameworks. The source entitlements file is not changed.

Check a built app:

```bash
codesign --verify --deep --strict --verbose=2 BetterTune.app
codesign -dvv BetterTune.app          # Authority=Studio Baeks Code Signing, flags=0x10000(runtime)
codesign -dr - BetterTune.app         # designated requirement
```

## Sparkle

| Item | Value |
| --- | --- |
| Feed | `https://raw.githubusercontent.com/studio-baeks/BetterTune/main/appcast.xml` (`SUFeedURL` in `FineTune/Info.plist`) |
| Public key | `NkSAmiefD7vd2JcHKas1w3rC1fV492OkOr//6zy6pEk=` (`SUPublicEDKey` in `FineTune/Info.plist`) |
| Private key | `~/Personal/BetterTune Keys/sparkle_ed25519_private.key` |
| Public key copy | `~/Personal/BetterTune Keys/sparkle_ed25519_public.txt` |

The private key file holds the base64 of the 32-byte Ed25519 seed, which is the format `sign_update --ed-key-file` accepts. It was generated with CryptoKit, not with `generate_keys`, so it never touched the login keychain. The release script refuses to build if `SUPublicEDKey` in the app differs from the public key copy.

Manual signing and verification:

```bash
SPARKLE=build/DerivedData.noindex/SourcePackages/artifacts/sparkle/Sparkle/bin
"$SPARKLE/sign_update" --ed-key-file "$HOME/Personal/BetterTune Keys/sparkle_ed25519_private.key" BetterTune.dmg
"$SPARKLE/sign_update" --ed-key-file "$HOME/Personal/BetterTune Keys/sparkle_ed25519_private.key" --verify BetterTune.dmg <signature>
```

`appcast.xml` keeps newest items first, right after the `<!-- BETTERTUNE-APPCAST-ITEMS -->` marker. Do not remove the marker. `sparkle:version` is the build number and must increase with every release.

## Homebrew tap

Repository: `studio-baeks/homebrew-tap`, local clone `~/Projects/Side Projects/homebrew-tap`, cask `Casks/bettertune.rb`.

```bash
brew install --cask studio-baeks/tap/bettertune
```

The release script rewrites only the `version` and `sha256` lines. The cask clears the quarantine attribute in `postflight` because the app is not notarized, declares `auto_updates true` (Sparkle) and requires macOS Tahoe or later. `zap` removes `~/Library/Application Support/BetterTune`, preferences, caches and saved state.

## Recovery

| Lost | Consequence | What to do |
| --- | --- | --- |
| Keychain password file | Script cannot unlock the keychain | If the keychain still opens with the old password, restore the file. Otherwise delete the keychain, then import `studiobaeks-codesign.p12` (password in `studiobaeks-codesign-p12-password.txt`) into a new keychain with `security import ... -T /usr/bin/codesign` and `security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k <password> <keychain>`, save the new password to the same path, and add the keychain to the search list with `security list-keychains -d user -s <existing entries> <keychain>`. The certificate and its identity are unchanged, so permissions survive. |
| Signing keychain and the p12 backup | The certificate cannot be recovered | Create a new self-signed certificate with `extendedKeyUsage=codeSigning` (`openssl req -x509 -newkey rsa:2048 -nodes -days 7300 -addext extendedKeyUsage=critical,codeSigning`), import it as above and release as usual. Sparkle updates still verify, because the EdDSA key is independent of the code signing certificate. Users are asked for the audio permission once more, because the designated requirement changed. |
| Sparkle private key | No further updates can be signed for installed copies | Installed apps only trust the public key baked into them. Generate a new key, ship the new public key in a release that is signed with the **old** key if you still have it. If the old key is gone, users must install the new release by hand (DMG or `brew upgrade --cask bettertune`). Back the key up. |
| `gh` login | Cannot publish | `gh auth login`; the release can be finished by hand: attach `BetterTune.dmg` to a release named `v<version>`, then push the appcast commit. |
| Release script interrupted | Partial state | Re-run. Before `--publish` pushes, nothing is public. After `gh release create` succeeded and the push failed, push the commits by hand; the appcast only becomes visible when `main` is pushed. |

Keep the whole `~/Personal/BetterTune Keys` folder in a second place (an encrypted backup). The folder is mode 700 and its files are mode 600. Never commit anything from it.

## Related files

| File | Purpose |
| --- | --- |
| `scripts/release.sh` | The pipeline |
| `appcast.xml` | Sparkle feed, updated by the script |
| `scripts/ExportOptions.plist` | Unused today; kept for a future Developer ID account |
| `FineTune/Info.plist` | `SUFeedURL`, `SUPublicEDKey` |

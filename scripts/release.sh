#!/bin/bash
#
# BetterTune release pipeline.
#
#   scripts/release.sh <version> [options]
#
# Builds a signed Release archive, packs BetterTune.dmg, signs the update with
# Sparkle (EdDSA), prepends an appcast item and updates the Homebrew cask.
# Nothing leaves this Mac unless --publish is passed.
#
# Options
#   --publish        create the GitHub release, push the appcast commit and the
#                    tap commit (needs gh logged in with access to studio-baeks)
#   --dry-run        build and sign everything, but leave appcast.xml, the tap
#                    repo and GitHub untouched (changes are shown as diffs)
#   --build <n>      build number (default: highest appcast build + 1)
#   --notes <file>   release notes for the GitHub release (default: generated)
#   -h, --help
#
# Environment (all optional)
#   BETTERTUNE_KEYS_DIR     secrets folder (default ~/Personal/BetterTune Keys)
#   BETTERTUNE_TAP_DIR      homebrew tap clone (default ~/Projects/Side Projects/homebrew-tap)
#   SPARKLE_BIN             folder with sign_update (default: found in SwiftPM artifacts,
#                           else Sparkle 2.8.1 is downloaded)
#
# See docs/release.md.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$SCRIPT_DIR")"

APP_NAME="BetterTune"
REPO_SLUG="studio-baeks/BetterTune"
DMG_NAME="BetterTune.dmg"
IDENTITY="Studio Baeks Code Signing"
KEYCHAIN="$HOME/Library/Keychains/studiobaeks-signing.keychain-db"
KEYS_DIR="${BETTERTUNE_KEYS_DIR:-$HOME/Personal/BetterTune Keys}"
TAP_DIR="${BETTERTUNE_TAP_DIR:-$HOME/Projects/Side Projects/homebrew-tap}"
SPARKLE_VERSION="2.8.1"
MIN_MACOS="26.0"
DERIVED="$ROOT/build/DerivedData.noindex"
APPCAST="$ROOT/appcast.xml"
APPCAST_MARKER="<!-- BETTERTUNE-APPCAST-ITEMS -->"

VERSION=""
BUILD=""
NOTES_FILE=""
PUBLISH=0
DRY_RUN=0

step() { printf '\n==> %s\n' "$*"; }
note() { printf '    %s\n' "$*"; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }

usage() { sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
    case "$1" in
        --publish) PUBLISH=1 ;;
        --dry-run) DRY_RUN=1 ;;
        --build) shift; BUILD="${1:-}" ;;
        --notes) shift; NOTES_FILE="${1:-}" ;;
        -h|--help) usage; exit 0 ;;
        -*) die "unknown option: $1 (see --help)" ;;
        *) [ -z "$VERSION" ] || die "version given twice"; VERSION="$1" ;;
    esac
    shift
done

[ -n "$VERSION" ] || { usage; exit 2; }
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$ ]] || die "version must look like 1.2.3 or 1.2.3-beta.1"
[ "$PUBLISH" -eq 1 ] && [ "$DRY_RUN" -eq 1 ] && die "--publish and --dry-run cannot be combined"
[ -z "$BUILD" ] || [[ "$BUILD" =~ ^[0-9]+$ ]] || die "--build must be a number"
[ -z "$NOTES_FILE" ] || [ -f "$NOTES_FILE" ] || die "notes file not found: $NOTES_FILE"
TAG="v$VERSION"
PRERELEASE=0; [[ "$VERSION" == *-* ]] && PRERELEASE=1

OUT="$ROOT/build/release.noindex/$VERSION"
ARCHIVE="$OUT/$APP_NAME.xcarchive"
STAGE="$OUT/dmg-stage"
DMG="$OUT/$DMG_NAME"
ENTITLEMENTS="$OUT/release.entitlements"

# ---------------------------------------------------------------- preflight
step "Preflight"
for tool in xcodebuild codesign hdiutil security /usr/libexec/PlistBuddy shasum; do
    command -v "$tool" >/dev/null 2>&1 || [ -x "$tool" ] || die "missing tool: $tool"
done

if [ "$PUBLISH" -eq 1 ]; then
    command -v gh >/dev/null 2>&1 || die "gh is required for --publish"
    gh auth status >/dev/null 2>&1 || die "gh is not logged in"
    [ -z "$(git -C "$ROOT" status --porcelain)" ] || die "working tree is not clean; commit or stash before publishing"
    git -C "$ROOT" remote get-url origin >/dev/null 2>&1 || die "git remote 'origin' is not set"
    git -C "$ROOT" fetch -q origin || die "git fetch origin failed"
    [ -n "$(git -C "$ROOT" branch -r --contains HEAD)" ] || die "HEAD is not on origin yet; push it first (the release tag points at it)"
    if gh release view "$TAG" --repo "$REPO_SLUG" >/dev/null 2>&1; then die "GitHub release $TAG already exists"; fi
fi

[ -f "$KEYS_DIR/signing-keychain-password.txt" ] || die "missing $KEYS_DIR/signing-keychain-password.txt (see docs/release.md, Recovery)"
[ -f "$KEYS_DIR/sparkle_ed25519_private.key" ] || die "missing $KEYS_DIR/sparkle_ed25519_private.key (see docs/release.md, Recovery)"
[ -f "$KEYCHAIN" ] || die "signing keychain not found: $KEYCHAIN"

# Unlock the signing keychain (no GUI prompt: the password is on disk).
security unlock-keychain -p "$(cat "$KEYS_DIR/signing-keychain-password.txt")" "$KEYCHAIN" \
    || die "could not unlock $KEYCHAIN"

# Make sure the keychain is on the user search list (add only, keep every entry).
CURRENT=()
while IFS= read -r line; do
    line="${line#"${line%%[![:space:]]*}"}"; line="${line%\"}"; line="${line#\"}"
    [ -n "$line" ] && CURRENT+=("$line")
done < <(security list-keychains -d user)
case " ${CURRENT[*]} " in
    *" $KEYCHAIN "*) ;;
    *) note "adding signing keychain to the user search list"
       security list-keychains -d user -s "${CURRENT[@]}" "$KEYCHAIN" ;;
esac
security find-identity -p codesigning "$KEYCHAIN" | grep -q "\"$IDENTITY\"" || die "identity '$IDENTITY' not found in $KEYCHAIN"
note "identity: $IDENTITY"

if [ -z "$BUILD" ]; then
    LAST="$(sed -n 's|.*<sparkle:version>\([0-9][0-9]*\)</sparkle:version>.*|\1|p' "$APPCAST" | sort -n | tail -1)"
    BUILD=$(( ${LAST:-0} + 1 ))
fi
note "version $VERSION (build $BUILD)"
grep -q "<sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>" "$APPCAST" \
    && die "appcast.xml already has an item for $VERSION"

# Sparkle tools.
find_sparkle_bin() {
    local d
    for d in "${SPARKLE_BIN:-}" "$DERIVED/SourcePackages/artifacts/sparkle/Sparkle/bin"; do
        [ -n "$d" ] && [ -x "$d/sign_update" ] && { echo "$d"; return 0; }
    done
    return 1
}

mkdir -p "$ROOT/build"
rm -rf "$OUT"; mkdir -p "$OUT"

# ----------------------------------------------------------------- archive
step "Archiving $APP_NAME $VERSION (Release)"

# The self-signed identity has no Team ID, so hardened-runtime library
# validation would refuse the embedded Sparkle frameworks. Release builds get
# the project entitlements plus disable-library-validation.
cp "$ROOT/FineTune/FineTune.entitlements" "$ENTITLEMENTS"
/usr/libexec/PlistBuddy -c "Add :com.apple.security.cs.disable-library-validation bool true" "$ENTITLEMENTS" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Set :com.apple.security.cs.disable-library-validation true" "$ENTITLEMENTS"

xcodebuild -project "$ROOT/FineTune.xcodeproj" \
    -scheme FineTune \
    -configuration Release \
    -destination "generic/platform=macOS" \
    -derivedDataPath "$DERIVED" \
    -archivePath "$ARCHIVE" \
    MARKETING_VERSION="$VERSION" \
    CURRENT_PROJECT_VERSION="$BUILD" \
    CODE_SIGN_STYLE=Manual \
    CODE_SIGN_IDENTITY="$IDENTITY" \
    DEVELOPMENT_TEAM= \
    OTHER_CODE_SIGN_FLAGS="--keychain $KEYCHAIN" \
    CODE_SIGN_ENTITLEMENTS="$ENTITLEMENTS" \
    COMPILER_INDEX_STORE_ENABLE=NO \
    archive > "$OUT/archive.log" 2>&1 \
    || { tail -40 "$OUT/archive.log" >&2; die "archive failed (full log: $OUT/archive.log)"; }

APP_SRC="$ARCHIVE/Products/Applications/$APP_NAME.app"
[ -d "$APP_SRC" ] || die "archive did not contain $APP_NAME.app"
APP="$OUT/$APP_NAME.app"
ditto "$APP_SRC" "$APP"

step "Verifying signature"
codesign --verify --deep --strict --verbose=1 "$APP" 2>&1 | sed 's/^/    /'
SIGINFO="$(codesign -dvv "$APP" 2>&1)"
grep -q "Authority=$IDENTITY" <<<"$SIGINFO" || die "app is not signed with '$IDENTITY'"
grep -Eq "flags=0x[0-9a-f]+\(.*runtime.*\)" <<<"$SIGINFO" || die "hardened runtime is not enabled"
note "signed by $IDENTITY, hardened runtime on"

PLIST="$APP/Contents/Info.plist"
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST")" = "$VERSION" ] || die "bundle version mismatch"
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$PLIST")" = "$BUILD" ] || die "bundle build mismatch"
BUNDLE_KEY="$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$PLIST")"
if [ -f "$KEYS_DIR/sparkle_ed25519_public.txt" ]; then
    [ "$BUNDLE_KEY" = "$(tr -d '[:space:]' < "$KEYS_DIR/sparkle_ed25519_public.txt")" ] \
        || die "SUPublicEDKey in the app does not match the Sparkle key on disk"
fi
note "version $VERSION ($BUILD), SUPublicEDKey matches"

# --------------------------------------------------------------------- dmg
step "Building $DMG_NAME"
mkdir -p "$STAGE"
ditto "$APP" "$STAGE/$APP_NAME.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create -quiet -volname "$APP_NAME" -srcfolder "$STAGE" -fs HFS+ -format UDZO -imagekey zlib-level=9 -ov "$DMG"
codesign --force --sign "$IDENTITY" --keychain "$KEYCHAIN" "$DMG" 2>&1 | sed 's/^/    /'
codesign --verify --verbose=1 "$DMG" 2>&1 | sed 's/^/    /'
hdiutil verify -quiet "$DMG"
SIZE="$(stat -f%z "$DMG")"
SHA256="$(shasum -a 256 "$DMG" | awk '{print $1}')"
note "size $SIZE bytes"
note "sha256 $SHA256"

# ------------------------------------------------------------------ sparkle
step "Signing update with Sparkle"
SPARKLE_DIR="$(find_sparkle_bin || true)"
if [ -z "$SPARKLE_DIR" ]; then
    note "Sparkle tools not found in SwiftPM artifacts, downloading $SPARKLE_VERSION"
    DL="$ROOT/build/sparkle-tools-$SPARKLE_VERSION"
    if [ ! -x "$DL/bin/sign_update" ]; then
        mkdir -p "$DL"
        curl -fsSL -o "$DL/Sparkle.tar.xz" "https://github.com/sparkle-project/Sparkle/releases/download/$SPARKLE_VERSION/Sparkle-$SPARKLE_VERSION.tar.xz"
        tar -xf "$DL/Sparkle.tar.xz" -C "$DL"
    fi
    SPARKLE_DIR="$DL/bin"
fi
SIGN_OUT="$("$SPARKLE_DIR/sign_update" --ed-key-file "$KEYS_DIR/sparkle_ed25519_private.key" "$DMG")"
ED_SIG="$(sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p' <<<"$SIGN_OUT")"
LENGTH="$(sed -n 's/.*length="\([^"]*\)".*/\1/p' <<<"$SIGN_OUT")"
[ -n "$ED_SIG" ] && [ "$LENGTH" = "$SIZE" ] || die "unexpected sign_update output: $SIGN_OUT"
"$SPARKLE_DIR/sign_update" --ed-key-file "$KEYS_DIR/sparkle_ed25519_private.key" --verify "$DMG" "$ED_SIG" \
    || die "Sparkle signature does not verify"
note "edSignature verified"

# ------------------------------------------------------------------ appcast
step "Appcast item"
PUBDATE="$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')"
ITEM="$OUT/appcast-item.xml"
cat > "$ITEM" <<EOF
        <item>
            <title>$VERSION</title>
            <pubDate>$PUBDATE</pubDate>
            <sparkle:version>$BUILD</sparkle:version>
            <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
            <sparkle:minimumSystemVersion>$MIN_MACOS</sparkle:minimumSystemVersion>
            <sparkle:releaseNotesLink>https://github.com/$REPO_SLUG/releases/tag/$TAG</sparkle:releaseNotesLink>
            <enclosure url="https://github.com/$REPO_SLUG/releases/download/$TAG/$DMG_NAME" length="$SIZE" type="application/octet-stream" sparkle:edSignature="$ED_SIG"/>
        </item>
EOF

grep -qF "$APPCAST_MARKER" "$APPCAST" || die "appcast.xml has no '$APPCAST_MARKER' marker"
NEW_APPCAST="$OUT/appcast.xml"
awk -v marker="$APPCAST_MARKER" -v itemfile="$ITEM" '
    { print }
    index($0, marker) { while ((getline l < itemfile) > 0) print l; close(itemfile) }
' "$APPCAST" > "$NEW_APPCAST"
xmllint --noout "$NEW_APPCAST" 2>/dev/null || die "generated appcast.xml is not well-formed"
diff -u "$APPCAST" "$NEW_APPCAST" | sed 's/^/    /' || true

# --------------------------------------------------------------------- cask
step "Homebrew cask"
CASK="$TAP_DIR/Casks/bettertune.rb"
[ -f "$CASK" ] || die "cask not found: $CASK (set BETTERTUNE_TAP_DIR)"
NEW_CASK="$OUT/bettertune.rb"
sed -E -e "s|^([[:space:]]*)version \"[^\"]*\"|\1version \"$VERSION\"|" \
       -e "s|^([[:space:]]*)sha256 \"[^\"]*\"|\1sha256 \"$SHA256\"|" "$CASK" > "$NEW_CASK"
grep -q "version \"$VERSION\"" "$NEW_CASK" && grep -q "sha256 \"$SHA256\"" "$NEW_CASK" || die "could not update cask version/sha256"
diff -u "$CASK" "$NEW_CASK" | sed 's/^/    /' || true

# ------------------------------------------------------------------ outputs
CHECKSUM_LINE="SHA-256 ($DMG_NAME): $SHA256"

if [ "$DRY_RUN" -eq 1 ]; then
    step "Dry run complete"
    note "app:      $APP"
    note "dmg:      $DMG"
    note "appcast:  $NEW_APPCAST (repo appcast.xml untouched)"
    note "cask:     $NEW_CASK (tap untouched)"
    note "would run: gh release create $TAG $DMG_NAME --repo $REPO_SLUG"
    if [ -n "$NOTES_FILE" ]; then
        note "release notes: $NOTES_FILE, then a final line:"
    else
        note "release notes: generated by GitHub, then a final line:"
    fi
    note "$CHECKSUM_LINE"
    note "outputs live in $OUT; delete that folder when you are done"
    exit 0
fi

BASE_SHA="$(git -C "$ROOT" rev-parse HEAD)"

step "Updating appcast.xml"
cp "$NEW_APPCAST" "$APPCAST"
git -C "$ROOT" add appcast.xml
git -C "$ROOT" commit -q -m "chore: add appcast item for $TAG"
note "committed on $(git -C "$ROOT" branch --show-current)"

step "Updating Homebrew tap"
cp "$NEW_CASK" "$CASK"
git -C "$TAP_DIR" add Casks/bettertune.rb
git -C "$TAP_DIR" commit -q -m "chore: update bettertune to $VERSION"
note "committed in $TAP_DIR"

if [ "$PUBLISH" -eq 1 ]; then
    step "Publishing"
    # The release (tag at the pre-appcast commit) goes first, so the appcast
    # never points at a download that does not exist yet.
    GH_ARGS=(release create "$TAG" "$DMG" --repo "$REPO_SLUG" --title "$APP_NAME $VERSION" --target "$BASE_SHA")
    [ "$PRERELEASE" -eq 1 ] && GH_ARGS+=(--prerelease)
    if [ -n "$NOTES_FILE" ]; then
        # The checksum goes on the last line of the notes.
        FINAL_NOTES="$OUT/release-notes.md"
        { cat "$NOTES_FILE"; printf '\n\n%s\n' "$CHECKSUM_LINE"; } > "$FINAL_NOTES"
        GH_ARGS+=(--notes-file "$FINAL_NOTES")
    else
        GH_ARGS+=(--generate-notes)
    fi
    gh "${GH_ARGS[@]}"
    if [ -z "$NOTES_FILE" ]; then
        # A supplied body goes before generated notes, so the line is appended afterwards.
        GENERATED="$(gh release view "$TAG" --repo "$REPO_SLUG" --json body --jq .body)"
        gh release edit "$TAG" --repo "$REPO_SLUG" --notes "$GENERATED"$'\n\n'"$CHECKSUM_LINE"
    fi
    git -C "$ROOT" push origin HEAD
    git -C "$TAP_DIR" push origin HEAD
    note "released $TAG"
else
    step "Done (local only)"
    note "dmg: $DMG"
    note "not published: re-run with --publish, or push the commits and create the release by hand"
fi

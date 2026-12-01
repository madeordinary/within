#!/bin/bash
# Build locally. The separate --notarize step submits the signed disk image to Apple.
set -euo pipefail
within_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$within_root"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Info.plist)"
build="$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' Info.plist)"
tag="v${version}-build${build}"
releases="$within_root/build/release"
out="$releases/$tag"
signer="$(cat scripts/signing-requirement.txt)"
app_id="com.madeordinary.Within"
image_id="$app_id.diskimage"

fail() { echo "$*" >&2; exit 1; }
if [ "$#" -gt 0 ] && [ "$1" != "--notarize" ]; then
    fail "Usage: release.sh [--notarize <notarytool authentication options>]"
fi
mkdir -p "$releases"
lock="$releases/.$tag.lock"
mkdir "$lock" || fail "Another release operation holds $lock."
scratch=""
mount=""
cleanup() {
    if [ -n "$mount" ]; then hdiutil detach -quiet "$mount" || true; fi
    if [ -n "$scratch" ]; then rm -rf "$scratch"; fi
    rmdir "$lock"
}
trap cleanup EXIT
scratch="$(mktemp -d "$releases/.$tag.XXXXXX")"

verify_signature() {
    codesign --verify --strict --verbose=2 -R="identifier \"$2\" and ($signer)" "$1"
}
# The app must carry exactly the reviewed entitlements; extraction failure is fatal.
verify_entitlements() {
    local extracted
    extracted="$(mktemp "$scratch/entitlements.XXXXXX")"
    codesign -d --entitlements - --xml "$1" > "$extracted" 2>/dev/null || fail "Couldn't read the app's entitlements."
    # Compare canonical serializations: Python's == would accept the integer 1 for a reviewed true.
    python3 -I -c 'import plistlib, sys
with open(sys.argv[1], "rb") as signed, open(sys.argv[2], "rb") as reviewed:
    canonical = [plistlib.dumps(plistlib.load(f), sort_keys=True) for f in (signed, reviewed)]
sys.exit(0 if canonical[0] == canonical[1] else 1)' "$extracted" Entitlements.plist \
        || fail "The app's entitlements differ from Entitlements.plist."
    rm -f "$extracted"
}
verify_image() {
    local image="$1"
    verify_signature "$image" "$image_id"
    hdiutil verify -quiet "$image"
    hdiutil attach -nobrowse -readonly -mountpoint "$scratch/mount" "$image" >/dev/null
    mount="$scratch/mount"
    verify_signature "$mount/Within.app" "$app_id"
    verify_entitlements "$mount/Within.app"
    test "$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$mount/Within.app/Contents/Info.plist")" = "$build"
    local shipped_key reviewed_key
    shipped_key="$(/usr/libexec/PlistBuddy -c 'Print SUPublicEDKey' "$mount/Within.app/Contents/Info.plist")" || fail "Couldn't read the app's update key."
    reviewed_key="$(/usr/libexec/PlistBuddy -c 'Print SUPublicEDKey' Info.plist)" || fail "Couldn't read the reviewed update key."
    [ -n "$reviewed_key" ] && [ "$shipped_key" = "$reviewed_key" ] || fail "The app's update key differs from Info.plist."
    test -s "$mount/.DS_Store" && test -s "$mount/.background/background.tiff" || fail "Incomplete DMG layout."
}

if [ "$#" -gt 0 ]; then
    shift
    dmg="$out/Within.dmg"
    test -f "$dmg" || fail "Build the local candidate first."
    verify_image "$dmg"
    hdiutil detach -quiet "$mount"
    mount=""
    if [ -f "$out/SHA256SUMS" ]; then
        python3 scripts/make-appcast.py
        exit 0
    fi
    if [ ! -f "$out/notary-submission.json" ]; then
        xcrun notarytool submit "$dmg" "$@" --output-format json > "$scratch/submission.json"
        /usr/bin/plutil -extract id raw -o /dev/null "$scratch/submission.json"
        mv "$scratch/submission.json" "$out/notary-submission.json"
    fi
    submission="$(/usr/bin/plutil -extract id raw -o - "$out/notary-submission.json")"
    echo "Waiting for Apple submission $submission."
    xcrun notarytool wait "$submission" "$@" --output-format json > "$scratch/status.json"
    status="$(/usr/bin/plutil -extract status raw -o - "$scratch/status.json")"
    [ "$status" = "Accepted" ] || fail "Apple returned $status. Inspect the notarytool log for $submission."

    # Staple a copy so an interrupted attempt can resume from the original signed image.
    cp "$dmg" "$scratch/Within.dmg"
    xcrun stapler staple "$scratch/Within.dmg"
    xcrun stapler validate "$scratch/Within.dmg"
    verify_image "$scratch/Within.dmg"
    spctl --assess --type open --context context:primary-signature --verbose=2 "$scratch/Within.dmg"
    spctl --assess --type execute --verbose=2 "$mount/Within.app"
    hdiutil detach -quiet "$mount"
    mount=""
    (cd "$scratch" && shasum -a 256 Within.dmg > SHA256SUMS)
    mv "$scratch/Within.dmg" "$dmg"
    mv "$scratch/SHA256SUMS" "$out/SHA256SUMS"
    python3 scripts/make-appcast.py
    echo "Notarized release candidate ready in $out."
    exit 0
fi

[ ! -e "$out" ] || fail "$out already exists. Use --notarize to finish that candidate."
tracked_changes="$(git status --porcelain --untracked-files=no)" || fail "Couldn't read the Git status."
[ -z "$tracked_changes" ] || fail "Commit tracked changes before building a release."
identity="${WITHIN_SIGNING_IDENTITY:-}"
if [ -z "$identity" ]; then
    identity="$(security find-identity -v -p codesigning | awk '/"Developer ID Application:/ {print $2}')"
fi
if [ -z "$identity" ] || [ "$identity" = "-" ] || [[ "$identity" == *$'\n'* ]]; then
    fail "Select one Developer ID Application identity with WITHIN_SIGNING_IDENTITY."
fi
./scripts/test.sh
stage="$scratch/stage"
candidate="$scratch/candidate"
mkdir "$stage" "$candidate"
WITHIN_SIGNING_IDENTITY="$identity" ./scripts/build.sh --distribution "$stage/Within.app"
verify_signature "$stage/Within.app" "$app_id"
verify_entitlements "$stage/Within.app"
binary="$stage/Within.app/Contents/MacOS/Within"
"$binary" --native-checks "$candidate/native-checks.json"
if LC_ALL=C grep -aFq '/Users/' "$binary"; then fail "The app binary contains a local home path."; fi
ln -s /Applications "$stage/Applications"
cat > "$stage/Read Me First.txt" <<README
Within ${version} (build ${build})

This engineering preview requires an Apple silicon Mac running macOS 14 or later.

Quit Within, then drag it into Applications. To update an existing installation,
replace the copy in the folder you already use. Open Within from that folder.
Your notes, settings and optional history are stored separately from the app.

If you previously used build 17 or earlier, macOS may ask you to allow Within
to use the microphone or Accessibility again. Microphone enables recording.
Accessibility allows Within to place words in other apps.

You can check for updates from the Within menu. You choose when to install them.
README
dmg="$candidate/Within.dmg"
./scripts/make-dmg.sh "$stage" Within "$dmg"
codesign --force --sign "$identity" --timestamp --identifier "$image_id" "$dmg"
verify_image "$dmg"
diff -rq "$stage/Within.app" "$mount/Within.app"
hdiutil detach -quiet "$mount"
mount=""
previous="$(git describe --tags --abbrev=0 2>/dev/null || true)"
git log --format='- %s' "${previous:+$previous..}HEAD" > "$candidate/changes.txt"
echo "Describe the user-visible changes and how to update before publishing." > "$candidate/release-notes.md"
mv "$candidate" "$out"
echo "Signed local candidate ready in $out. Run release.sh --notarize with notarytool credentials to submit it to Apple."

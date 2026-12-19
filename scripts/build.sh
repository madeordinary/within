#!/bin/bash
set -euo pipefail
within_root="$(cd "$(dirname "$0")/.." && pwd)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
export CLANG_MODULE_CACHE_PATH="$within_root/.build/module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$within_root/.build/module-cache"
cd "$within_root"
bundle="$within_root/build/Within.app"
signing_options=(--options runtime)
identity="${WITHIN_SIGNING_IDENTITY-}"
if [ "$#" -eq 2 ] && [ "$1" = "--distribution" ]; then
    bundle="$2"
    if [ -e "$bundle" ] || [ -z "$identity" ] || [ "$identity" = "-" ]; then
        echo "Distribution builds require a new bundle path and an explicit signing identity." >&2
        exit 1
    fi
    umask 022
    signing_options+=(--timestamp)
elif [ "$#" -ne 0 ]; then
    echo "Usage: build.sh [--distribution <new app path>]" >&2
    exit 2
elif [ -z "$identity" ]; then
    identity="$(security find-identity -p codesigning 2>/dev/null | awk '/"Within Signing"/ { print $2; exit }')"
fi
./scripts/prepare-fluidaudio.sh
swift build --disable-sandbox --manifest-cache local -c release -debug-info-format none
binary_dir="$(swift build --disable-sandbox --manifest-cache local -c release -debug-info-format none --show-bin-path)"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
cp "$binary_dir/Within" "$bundle/Contents/MacOS/Within"
cp Info.plist "$bundle/Contents/Info.plist"
mkdir -p "$within_root/.development"
swift scripts/make-icon.swift "$within_root/.development/Within.iconset"
iconutil -c icns "$within_root/.development/Within.iconset" -o "$bundle/Contents/Resources/Within.icns"
destination="$bundle/Contents/Resources/Within_WithinApp.bundle"
if [ -d "$destination" ]; then rm -rf "$destination"; fi
cp -R "$binary_dir/Within_WithinApp.bundle" "$destination"
destination="$bundle/Contents/Resources/FluidAudio_FluidAudio.bundle"
if [ -d "$destination" ]; then rm -rf "$destination"; fi
if [ -d "$binary_dir/FluidAudio_FluidAudio.bundle" ]; then
    cp -R "$binary_dir/FluidAudio_FluidAudio.bundle" "$destination"
fi
for notice in LICENSE THIRD_PARTY_NOTICES.md; do
    if [ -f "$notice" ]; then cp "$notice" "$bundle/Contents/Resources/"; fi
done
rm -rf "$bundle/Contents/Resources/ThirdPartyLicenses"
mkdir -p "$bundle/Contents/Resources/ThirdPartyLicenses"
cp Vendor/FluidAudio/LICENSE "$bundle/Contents/Resources/ThirdPartyLicenses/FluidAudio-APACHE-2.0.txt"
cp -R Vendor/FluidAudio/ThirdPartyLicenses/. "$bundle/Contents/Resources/ThirdPartyLicenses/"
sparkle="$within_root/.build/artifacts/within/Sparkle"
framework="$bundle/Contents/Frameworks/Sparkle.framework"
mkdir -p "$framework"
rsync -a --delete "$sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework/" "$framework/"
cp "$sparkle/LICENSE" "$bundle/Contents/Resources/ThirdPartyLicenses/Sparkle.txt"
if [ "${1:-}" = "--distribution" ]; then
    # Files copied from a private checkout must be readable by other Mac accounts.
    chmod -R a+rX,go-w "$bundle"
fi
components="$framework/Versions/B"
for helper in "$components"/XPCServices/*.xpc "$components/Autoupdate" "$components/Updater.app"; do
    codesign --force --sign "${identity:--}" "${signing_options[@]}" --preserve-metadata=entitlements "$helper"
done
codesign --force --sign "${identity:--}" "${signing_options[@]}" "$framework"
entitlements="Entitlements.plist"
team="$(codesign -dv "$framework" 2>&1 | sed -n 's/^TeamIdentifier=//p')"
# Relax only for an ad-hoc signature or an explicit "not set"; unrecognized output keeps the reviewed entitlements.
if [ "${1:-}" != "--distribution" ] && { [ -z "$identity" ] || [ "$identity" = "-" ] || [ "$team" = "not set" ]; }; then
    # Ad-hoc and self-signed local builds have no Team ID, so the hardened runtime's
    # library validation refuses to load the embedded Sparkle framework. Relax it only
    # for those local builds; team-signed and distribution builds keep the reviewed
    # entitlements unchanged.
    mkdir -p "$within_root/.build"
    entitlements="$(mktemp "$within_root/.build/local-entitlements.XXXXXX")"
    trap 'rm -f "$entitlements"' EXIT
    cat Entitlements.plist > "$entitlements"
    /usr/libexec/PlistBuddy -c 'Add :com.apple.security.cs.disable-library-validation bool true' "$entitlements" >/dev/null
fi
codesign --force --sign "${identity:--}" "${signing_options[@]}" --entitlements "$entitlements" "$bundle"
echo "Signed with ${identity:-an ad-hoc signature}." >&2
codesign --verify --deep --strict "$bundle"
printf '%s\n' "$bundle"

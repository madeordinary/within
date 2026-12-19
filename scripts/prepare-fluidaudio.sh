#!/bin/bash
set -euo pipefail
within_root="$(cd "$(dirname "$0")/.." && pwd)"
revision="a4a2679591e9c9c2fa73c417f60c5cdc1930bdfb"
destination="$within_root/Vendor/FluidAudio"
patch_file="$within_root/Patches/fluidaudio-privacy-and-bounded-ingress.patch"
verify_asr_logging() {
    # Refuse direct console/OSLog calls outside the patched AppLogger sink in ASR sources.
    local bad
    bad="$(find "$1/Sources/FluidAudio/ASR" -name '*.swift' -print0 \
        | xargs -0 awk '{ sub(/\/\/.*/, ""); if ($0 ~ /(^|[^A-Za-z0-9_])(print|NSLog|os_log|Logger)[[:space:]]*\(/) { print FILENAME ":" FNR ":" $0; found=1 } } END { exit(found ? 0 : 1) }' || true)"
    if [ -n "$bad" ]; then
        printf '%s\n' 'Unexpected direct logging call in FluidAudio ASR sources:' "$bad" >&2
        exit 1
    fi
}
if [ -f "$destination/.within-revision" ]; then
    actual="$(cat "$destination/.within-revision")"
    if [ "$actual" != "$revision" ]; then
        printf 'Vendor/FluidAudio is at %s, expected %s.\nMove or remove Vendor/FluidAudio and rerun ./scripts/prepare-fluidaudio.sh.\n' "$actual" "$revision" >&2
        exit 1
    fi
    # Refuse a dependency whose expected patch has been removed or drifted.
    (cd "$destination" && patch --dry-run --silent -R -p1 < "$patch_file")
    verify_asr_logging "$destination"
    exit 0
fi
if [ -e "$destination" ]; then
    printf '%s\n' 'Incomplete Vendor/FluidAudio directory. Move it aside before preparing again.' >&2
    exit 1
fi
mkdir -p "$within_root/Vendor"
scratch="$(mktemp -d "$within_root/Vendor/prepare.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
git clone --no-checkout --filter=blob:none https://github.com/FluidInference/FluidAudio.git "$scratch/source"
git -C "$scratch/source" checkout --detach "$revision"
test "$(git -C "$scratch/source" rev-parse HEAD)" = "$revision"
mkdir "$scratch/export"
git -C "$scratch/source" archive "$revision" | tar -xf - -C "$scratch/export"
(cd "$scratch/export" && patch --batch -p1 < "$patch_file")
verify_asr_logging "$scratch/export"
printf '%s\n' "$revision" > "$scratch/export/.within-revision"
mv "$scratch/export" "$destination"

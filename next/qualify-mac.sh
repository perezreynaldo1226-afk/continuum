#!/bin/bash
# One exact-source, offline Mac qualification. No accounts, device operations,
# certificate creation, signing or app launch. Logs survive; private build
# scratch and unsigned fixture inputs are removed at exit.
set -euo pipefail
if [[ "$(uname -s)" != Darwin ]]; then
    echo "This qualification requires macOS with Xcode and its iPhoneOS SDK." >&2
    exit 2
fi
pin="${1:-}"
report="${2:-}"
[[ "$pin" =~ ^[0-9a-f]{40}$ && "$report" == /* && ! -e "$report" && ! -L "$report" && -d "$(dirname "$report")" ]] || {
    echo "usage: bash next/qualify-mac.sh <full-current-Mac-revision> /absolute/new-report-directory" >&2; exit 2;
}
here="$(cd -- "$(dirname -- "$0")" && pwd -P)"
repo="$(git -C "$here" rev-parse --show-toplevel)"
[[ "$(git -C "$repo" rev-parse HEAD)" == "$pin" && -z "$(git -C "$repo" status --porcelain --untracked-files=all -- next)" ]] || {
    echo "Refusing: use the exact clean committed Mac checkout." >&2; exit 2;
}
umask 077
mkdir "$report"
work="$(mktemp -d "${TMPDIR:-/tmp}/continuum-next-qualification.XXXXXX")"
trap 'rm -rf -- "$work"' EXIT
# Ignore inherited live/fixture opt-ins; use only the two unsigned fixtures
# built here. Do not read existing profiles, passwords or device information.
for name in ${!CONTINUUM_@}; do unset "$name"; done
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
{
    printf 'Mac revision: %s\n' "$pin"
    xcodebuild -version
    xcrun swift --version
    xcrun --sdk iphoneos --show-sdk-version
    printf 'Mode: offline only; no physical qualification\n'
} > "$report/source-and-tools.txt"

mkdir "$work/source"
git -C "$repo" archive "$pin" next | tar -x -C "$work/source"
source="$work/source/next"
bash "$source/Fixtures/Sentinel/build.sh" "$work/v1" org.continuum.next.sentinel 1.0 2>&1 | tee "$report/sentinel-1.0.log"
bash "$source/Fixtures/Sentinel/build.sh" "$work/v2" org.continuum.next.sentinel 1.1 2>&1 | tee "$report/sentinel-1.1.log"
export CONTINUUM_SENTINEL_10="$work/v1/Sentinel.ipa"
export CONTINUUM_SENTINEL_11="$work/v2/Sentinel.ipa"
# Reuse the disposable scratch directory sequentially to limit Mac disk use.
# No production provisioning profile or identity is selected.
xcrun swift test --package-path "$source" --scratch-path "$work/swift-build" 2>&1 | tee "$report/swift-test.log"
xcrun swift build --package-path "$source" --scratch-path "$work/swift-build" --product ContinuumNextMac 2>&1 | tee "$report/mac-build.log"
# Compile every Mac trial gate together to catch conditional-source failures.
# This does NOT run the executable or authorize any live operation.
xcrun swift build --package-path "$source" --scratch-path "$work/swift-build" --product ContinuumNextMac \
    -Xswiftc -DCONTINUUM_ENABLE_MAC_ACCOUNT_TRIAL \
    -Xswiftc -DCONTINUUM_ENABLE_BOOTSTRAP_SIGNING_TRIAL \
    -Xswiftc -DCONTINUUM_ENABLE_BOOTSTRAP_INSTALL_TRIAL \
    -Xswiftc -DCONTINUUM_ENABLE_BOOTSTRAP_OWNER_SLOT_TRIAL \
    -Xswiftc -DCONTINUUM_ENABLE_SENTINEL_HANDOFF_TRIAL 2>&1 | tee "$report/mac-trial-compile.log"
printf 'All offline commands exited zero; review skipped tests and logs. No live device / account / native bridge result.\n' > "$report/command-result.txt"
echo "Offline report: $report"

#!/bin/bash
# Offline qualification of the combined test bench. No device/account queries or signing.
set -euo pipefail
if [[ "$(uname -s)" != Darwin ]]; then
    echo "This qualification requires macOS with Xcode and its iPhoneOS SDK." >&2
    exit 2
fi
here="$(cd -- "$(dirname -- "$0")" && pwd -P)"
work="$(mktemp -d "${TMPDIR:-/tmp}/continuum-next-qualification.XXXXXX")"
echo "Qualification artifacts: $work"
unset CONTINUUM_ALLOW_ADHOC_FIXTURES CONTINUUM_ALLOW_TEST_CERTIFICATE
unset CONTINUUM_TEST_IPA CONTINUUM_TEST_SHA256
xcodebuild -version
git -C "$here" rev-parse HEAD
bash "$here/Fixtures/Sentinel/build.sh" "$work/v1" org.continuum.next.sentinel 1.0
bash "$here/Fixtures/Sentinel/build.sh" "$work/v2" org.continuum.next.sentinel 1.1
export CONTINUUM_SENTINEL_10="$work/v1/Sentinel.ipa"
export CONTINUUM_SENTINEL_11="$work/v2/Sentinel.ipa"
cd "$here"
swift test 2>&1 | tee "$work/swift-test.log"
swift build --product ContinuumNextMac 2>&1 | tee "$work/mac-build.log"
echo "Offline build/test commands finished. Review test counts and skipped tests in the log."
echo "Open the app with: cd \"$here\" && swift run ContinuumNextMac"
echo "In Update lab, select $CONTINUUM_SENTINEL_10 and $CONTINUUM_SENTINEL_11."
echo "No physical device has been qualified."

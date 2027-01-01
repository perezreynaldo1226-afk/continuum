#!/bin/bash
set -euo pipefail
# Build a disposable ad-hoc fixture only. Never runs, installs, provisions or
# signs using an account/private key. Output parent must already be a directory.
test "$#" -eq 1
test -d "$1"
root="$(cd -- "$1" && pwd -P)"
here="$(cd -- "$(dirname -- "$0")" && pwd -P)"
app="$root/DeviceTrial.app"
mkdir -m 700 "$app"
cp "$here/Info.plist" "$app/Info.plist"
xcrun --sdk iphoneos swiftc -swift-version 5 -parse-as-library -target arm64-apple-ios15.0 \
    -sdk "$(xcrun --sdk iphoneos --show-sdk-path)" -O "$here/FixtureApp.swift" -o "$app/DeviceTrial"
# Synthetic profile only for the offline app-bundle check. Replace through the
# separately authorized signing workflow before any physical iPhone trial.
printf '%s' 'Continuum disposable fixture, NOT a provisioning profile' > "$app/embedded.mobileprovision"
/usr/bin/codesign --force --sign - --timestamp=none --identifier org.continuum.fixture.device-trial "$app"
/usr/bin/codesign --verify --strict --all-architectures "$app"
printf '%s\n' 'Disposable ad-hoc bundle compiled and verified; NOT install-eligible.'

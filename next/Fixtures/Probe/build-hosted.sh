#!/bin/bash
# Builds Probe for running inside Continuum (hosted): the same source, as a library Continuum loads, packed as
# an unsigned package. bash build-hosted.sh /absolute/new/output-folder [simulator|device] [identifier]
# The toolchain gives a library the same automatic linker signature it gives every build; nothing else is signed,
# and nothing is installed here.
set -euo pipefail
case "${1:-}" in /*) ;; *) echo "Usage: bash build-hosted.sh /absolute/new/output-folder [simulator|device] [identifier]" >&2; exit 2;; esac
out="$1"
case "${2:-simulator}" in
    simulator) sdk=iphonesimulator; target=arm64-apple-ios16.0-simulator ;;
    device) sdk=iphoneos; target=arm64-apple-ios16.0 ;;
    *) echo "Choose simulator or device." >&2; exit 2 ;;
esac
identifier="${3:-org.example.probe}"
here="$(cd -- "$(dirname -- "$0")" && pwd -P)"
mkdir -- "$out"
app="$out/Payload/Probe.app"
mkdir -p -- "$app"
xcrun --sdk "$sdk" swiftc -parse-as-library -emit-library -module-name Probe -O -target "$target" \
    -sdk "$(xcrun --sdk "$sdk" --show-sdk-path)" "$here/ProbeApp.swift" -o "$app/Probe"
sed -e "s/@IDENTIFIER@/$identifier/" -e "s/@ORIENTATION@/${PROBE_ORIENTATION:-UIInterfaceOrientationPortrait}/" -e "s/@STYLE@/${PROBE_STYLE:-Automatic}/" "$here/Info.plist" > "$app/Info.plist"
/usr/bin/plutil -lint "$app/Info.plist" >/dev/null
(cd "$out" && /usr/bin/zip -qry -X Probe-hosted.ipa Payload)
/usr/bin/shasum -a 256 "$out/Probe-hosted.ipa"

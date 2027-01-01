#!/bin/bash
# Builds Sentinel for running inside Continuum (hosted): the same source, as a library Continuum loads, packed as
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
identifier="${3:-org.continuum.next.sentinel.hosted}"
here="$(cd -- "$(dirname -- "$0")" && pwd -P)"
mkdir -- "$out"
app="$out/Payload/Sentinel.app"
mkdir -p -- "$app"
xcrun --sdk "$sdk" swiftc -parse-as-library -emit-library -module-name Sentinel -O -target "$target" \
    -sdk "$(xcrun --sdk "$sdk" --show-sdk-path)" "$here/SentinelApp.swift" -o "$app/Sentinel"
sed "s/@IDENTIFIER@/$identifier/" "$here/Info.plist" > "$app/Info.plist"
/usr/bin/plutil -lint "$app/Info.plist" >/dev/null
(cd "$out" && /usr/bin/zip -qry -X Sentinel-hosted.ipa Payload)
/usr/bin/shasum -a 256 "$out/Sentinel-hosted.ipa"

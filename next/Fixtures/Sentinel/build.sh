#!/bin/bash
# Builds Sentinel as an unsigned iOS package (arm64), for tests: bash build.sh /absolute/new/output-folder [identifier] [1.0|1.1]
# Nothing is signed or installed here.
set -euo pipefail
case "${1:-}" in /*) ;; *) echo "Usage: bash build.sh /absolute/new/output-folder [identifier] [1.0|1.1]" >&2; exit 2;; esac
out="$1"
identifier="${2:-org.continuum.next.sentinel}"
version="${3:-1.0}"
case "$version" in 1.0|1.1) ;; *) echo "Expected fixture version 1.0 or 1.1" >&2; exit 2;; esac
here="$(cd -- "$(dirname -- "$0")" && pwd -P)"
mkdir -- "$out"
app="$out/Payload/Sentinel.app"
mkdir -p -- "$app"
sdk="$(xcrun --sdk iphoneos --show-sdk-path)"
xcrun --sdk iphoneos swiftc -parse-as-library -O -target arm64-apple-ios16.0 -sdk "$sdk" \
    "$here/SentinelApp.swift" -o "$app/Sentinel"
sed "s/@IDENTIFIER@/$identifier/" "$here/Info.plist" > "$app/Info.plist"
if [[ "$version" == "1.1" ]]; then
    /usr/bin/plutil -replace CFBundleShortVersionString -string 1.1 "$app/Info.plist"
    /usr/bin/plutil -replace CFBundleVersion -string 2 "$app/Info.plist"
fi
/usr/bin/plutil -lint "$app/Info.plist" >/dev/null
(cd "$out" && /usr/bin/zip -qry -X Sentinel.ipa Payload)
/usr/bin/shasum -a 256 "$out/Sentinel.ipa"

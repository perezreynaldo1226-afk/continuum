#!/bin/sh
set -eu
here=$(cd "$(dirname "$0")" && pwd)
out=${1:?provide new output directory}
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
mkdir -p "$out"
app="$out/SettingsLab.app"
mkdir "$app"
xcrun --sdk iphonesimulator swiftc -target arm64-apple-ios17.0-simulator -parse-as-library -swift-version 5 "$here/Sources/SettingsStudy.swift" "$here/Sources/StandaloneMain.swift" -o "$app/SettingsLab"
cp "$here/Info.plist" "$app/Info.plist"
mkdir "$app/IconPreviews"
cp "$here"/IconPreviews/*.png "$app/IconPreviews/"
printf '%s\n' "$app"

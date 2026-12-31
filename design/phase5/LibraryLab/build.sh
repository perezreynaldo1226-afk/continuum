#!/bin/sh
# Builds the Library lab for the iOS Simulator only: no device build, no signing identity, nothing to install on an iPhone.
# Usage: sh build.sh OUTPUT_DIR   (an .app for the simulator is made in OUTPUT_DIR)
set -eu
here=$(cd "$(dirname "$0")" && pwd)
out=${1:?output folder}
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
app="$out/LibraryLab.app"
rm -rf "$app" && mkdir -p "$app"
xcrun --sdk iphonesimulator swiftc -target arm64-apple-ios17.0-simulator -parse-as-library -swift-version 5 -O \
    "$here"/Sources/*.swift "$here"/../Design/ContinuumDesign.swift "$here"/../Design/ContinuumInteraction.swift "$here"/../Thread/*.swift -o "$app/LibraryLab"
cp "$here/Info.plist" "$app/Info.plist"
# The Library's sentences and their plural forms, compiled the way Xcode does: en.lproj/Library.strings and .stringsdict.
xcrun xcstringstool compile "$here/../LibraryLab/Resources/Library.xcstrings" --output-directory "$app"
echo "$app"

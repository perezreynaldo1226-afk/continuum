#!/bin/sh
# Builds the five-tab prototype for the iOS Simulator only: no device build, no signing, nothing for an iPhone.
# ChatGPT's four labs are taken unchanged from the commit in CHATGPT_PIN (git archive into the output folder),
# without their StandaloneMain.swift. Claude's Library and Advanced labs come from this branch, likewise.
# Usage: sh build.sh OUTPUT_DIR   (run inside a clone that has the pinned commit; THEIRS=DIR for a review copy)
set -eu
here=$(cd "$(dirname "$0")" && pwd)
out=${1:?output folder}
pin=$(cat "$here/CHATGPT_PIN")
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
if [ -n "${THEIRS:-}" ]; then
    # Review only: a scratch copy of ChatGPT's design/phase5 folder, for example one carrying a reported fix.
    theirs=$THEIRS
    echo "note: ChatGPT's sources from $theirs, not from $pin" >&2
else
    src="$out/chatgpt-$pin"
    rm -rf "$src" && mkdir -p "$src"
    top=$(git -C "$here" rev-parse --show-toplevel)
    git -C "$top" archive "$pin" design/phase5/ActivityLab design/phase5/DiscoveryLab design/phase5/EcosystemLab design/phase5/SettingsLab | tar -x -C "$src"
    theirs="$src/design/phase5"
fi
app="$out/Continuum.app"
rm -rf "$app" && mkdir -p "$app/IconPreviews"
xcrun --sdk iphonesimulator swiftc -target arm64-apple-ios17.0-simulator -parse-as-library -swift-version 5 -O \
    -D CONTINUUM_INTEGRATED \
    "$here"/Sources/*.swift \
    "$here"/../Design/ContinuumDesign.swift \
    "$here"/../Design/ContinuumInteraction.swift \
    "$here"/../Thread/ContinuumThread.swift \
    "$here"/../LibraryLab/Sources/LibraryLab.swift \
    "$here"/../AdvancedLab/Sources/AdvancedLab.swift \
    "$here"/../ShareLab/Sources/ShareLab.swift \
    "$theirs"/ActivityLab/Sources/ActivityStudy.swift \
    "$theirs"/DiscoveryLab/Sources/DiscoveryStudy.swift \
    "$theirs"/EcosystemLab/Sources/EcosystemStudy.swift \
    "$theirs"/SettingsLab/Sources/SettingsStudy.swift \
    -o "$app/Continuum"
cp "$theirs"/SettingsLab/IconPreviews/*.png "$app/IconPreviews/"
cp "$here/Info.plist" "$app/Info.plist"
# The Library's sentences and their plural forms, compiled the way Xcode does: en.lproj/Library.strings and .stringsdict.
xcrun xcstringstool compile "$here/../LibraryLab/Resources/Library.xcstrings" --output-directory "$app"
echo "$app"

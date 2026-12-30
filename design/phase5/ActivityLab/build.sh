#!/bin/sh
set -eu
here=$(cd "$(dirname "$0")" && pwd)
out=${1:?provide new output directory}
thread=${2:?provide the pinned shared ContinuumThread.swift file}
expected="06dc0e2f24e766c9472b3f1f0f0b4c449daed2ef"
[ "$(git hash-object "$thread")" = "$expected" ] || { printf "%s\n" "Thread source does not match reviewed blob; stop." >&2; exit 1; }
design=${3:?provide the pinned shared ContinuumDesign.swift file}
[ "$(git hash-object "$design")" = "5466819583c20e5414e086c3a5f8214791a07cd4" ] || { printf "%s\n" "Design source does not match reviewed blob; stop." >&2; exit 1; }
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
mkdir -p "$out"
app="$out/ActivityLab.app"
mkdir "$app"
xcrun --sdk iphonesimulator swiftc -target arm64-apple-ios17.0-simulator -parse-as-library -swift-version 5 "$here/Sources/ActivityStudy.swift" "$here/Sources/StandaloneMain.swift" "$thread" "$design" -o "$app/ActivityLab"
cp "$here/Info.plist" "$app/Info.plist"
printf '%s\n' "$app"

#!/bin/bash
set -euo pipefail
# Build a desktop-only ad-hoc review bundle, never sign with developer keys.
# No Apple account, device, installer, system trust change or network timestamp.
test "$(uname -s)" = Darwin
if [ "$#" -ne 1 ]; then
    echo "Usage: bash mac/build-review-app.sh /absolute/new/output-directory" >&2
    exit 2
fi
case "$1" in /*) ;; *) echo "Use a new absolute output directory" >&2; exit 2;; esac
mac="$(cd -- "$(dirname -- "$0")" && pwd -P)"
output="$1"
umask 077
# Never overwrite an existing review bundle or a user-selected folder.
mkdir -- "$output"
app="$output/Continuum Review.app"
mkdir -p -- "$app/Contents/MacOS"
cd "$mac"
swift build --jobs 2 --product ContinuumMac
bin="$(swift build --show-bin-path)"
test -f "$bin/ContinuumMac"
cp -- "$bin/ContinuumMac" "$app/Contents/MacOS/ContinuumMac"
chmod 755 "$app/Contents/MacOS/ContinuumMac"
cp -- "$mac/ReviewApp/Info.plist" "$app/Contents/Info.plist"
/usr/bin/plutil -lint "$app/Contents/Info.plist"
/usr/bin/codesign --force --sign - --timestamp=none --identifier org.continuum.mac-review "$app"
/usr/bin/codesign --verify --strict --all-architectures "$app"
/usr/bin/ditto -c -k --keepParent "$app" "$output/Continuum-Review.zip"
# Check the actual transferable archive, not just the pre-archive directory.
recheck="$(mktemp -d)"
trap 'rm -rf -- "$recheck"' EXIT
/usr/bin/ditto -x -k "$output/Continuum-Review.zip" "$recheck"
/usr/bin/codesign --verify --strict --all-architectures "$recheck/Continuum Review.app"
/usr/bin/cmp "$app/Contents/MacOS/ContinuumMac" "$recheck/Continuum Review.app/Contents/MacOS/ContinuumMac"
/usr/bin/cmp "$app/Contents/Info.plist" "$recheck/Continuum Review.app/Contents/Info.plist"
cd "$output"
/usr/bin/shasum -a 256 Continuum-Review.zip > Continuum-Review.zip.sha256
/usr/bin/shasum -a 256 -c Continuum-Review.zip.sha256
echo "Mac review bundle built; ad-hoc only, not notarized, no live installation or refresh."

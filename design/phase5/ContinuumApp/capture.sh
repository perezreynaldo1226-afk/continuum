#!/bin/sh
# Screenshots of the five-tab prototype in one booted simulator. Simulator only.
# Usage: sh capture.sh DEVICE_UDID OUTPUT_DIR NAME [light|dark] [TEXT_SIZE] -- LAUNCH ARGUMENTS...
# TEXT_SIZE is a simctl content size, for example large (the default) or accessibility-extra-large.
set -eu
dev=$1 out=$2 name=$3 look=${4:-light} size=${5:-large}
shift 5; [ "${1:-}" = "--" ] && shift
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
mkdir -p "$out"
xcrun simctl ui "$dev" appearance "$look"
xcrun simctl ui "$dev" content_size "$size"
xcrun simctl status_bar "$dev" override --time 9:41 --batteryState charged --batteryLevel 100 --wifiBars 3 --cellularBars 4 >/dev/null 2>&1 || true
xcrun simctl terminate "$dev" design.continuum.prototype >/dev/null 2>&1 || true
xcrun simctl launch "$dev" design.continuum.prototype "$@" >/dev/null
sleep "${WAIT:-3}"
xcrun simctl io "$dev" screenshot --type=png "$out/$name.png" >/dev/null 2>&1
echo "$out/$name.png"

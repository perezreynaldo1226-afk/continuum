#!/bin/bash
# Qualification only: no pairing record, account, device, signing or install.
# Dependencies must already be resolved, cached and reviewed separately.
set -euo pipefail
fail() { echo "$*" >&2; exit 2; }
[[ "$(uname -s)" == Darwin ]] || fail "Requires macOS, Xcode and the reviewed Rust toolchain."
[[ $# == 4 ]] || fail "usage: bash next/qualify-local-bridge.sh <full-commit> <reviewed-Cargo.lock> <lock-sha256> /absolute/new-report-directory"
pin="$1"; lock="$2"; digest="$3"; report="$4"
[[ "$pin" =~ ^[0-9a-f]{40}$ && "$digest" =~ ^[0-9a-f]{64}$ ]] || fail "Invalid revision or lock digest."
[[ "$lock" == /* && -f "$lock" && ! -L "$lock" ]] || fail "Expected an absolute regular reviewed lockfile."
[[ "$report" == /* && ! -e "$report" && ! -L "$report" && -d "$(dirname "$report")" ]] || fail "Expected a new absolute report directory."
here="$(cd -- "$(dirname -- "$0")" && pwd -P)"
repo="$(git -C "$here" rev-parse --show-toplevel)"
[[ "$(git -C "$repo" rev-parse HEAD)" == "$pin" && -z "$(git -C "$repo" status --porcelain --untracked-files=all -- next)" ]] || fail "Use the exact clean committed checkout."
command -v cargo >/dev/null && command -v rustc >/dev/null && command -v python3 >/dev/null || fail "Reviewed Rust toolchain and Python 3 required."
umask 077
work="$(mktemp -d "${TMPDIR:-/tmp}/continuum-local-bridge.XXXXXX")"
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/source"
git -C "$repo" archive "$pin" next | tar -x -C "$work/source"
source="$work/source/next"
bridge="$source/Native/LocalDeviceBridge"
# Copy first and verify the bytes actually consumed. Do not resolve a new lock.
cp "$lock" "$work/reviewed.lock"
actual="$(shasum -a 256 "$work/reviewed.lock" | awk '{print $1}')"
[[ "$actual" == "$digest" ]] || fail "Reviewed Cargo.lock fingerprint mismatch."
if [[ -e "$bridge/Cargo.lock" ]]; then
    cmp -s "$work/reviewed.lock" "$bridge/Cargo.lock" || fail "Committed lock differs from reviewed lock."
else
    cp "$work/reviewed.lock" "$bridge/Cargo.lock"
fi
mkdir "$report"
# Never enable a live Continuum option or download dependencies.
for name in ${!CONTINUUM_@}; do unset "$name"; done
unset RUSTFLAGS CARGO_ENCODED_RUSTFLAGS RUSTC_WRAPPER RUSTC_WORKSPACE_WRAPPER CARGO_BUILD_RUSTFLAGS CARGO_TARGET_AARCH64_APPLE_IOS_RUSTFLAGS
export CARGO_NET_OFFLINE=true
export CARGO_TARGET_DIR="$work/target"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
cd "$bridge"
sdk="$(xcrun --sdk iphoneos --show-sdk-path)"
{
    echo "Revision: $pin"
    echo "Reviewed lock SHA-256: $digest"
    cargo --version
    rustc -vV
    xcodebuild -version
    xcrun --sdk iphoneos --show-sdk-version
    xcrun swiftc --version
    echo "Offline compile/tests only; dependency/license review is external."
} > "$report/source-and-tools.txt"
cargo metadata --locked --offline --format-version 1 --features sentinel-upgrade > "$work/metadata.json"
python3 - "$work/metadata.json" > "$report/dependency-inventory.txt" <<'PY'
import json, sys
packages = json.load(open(sys.argv[1]))["packages"]
pin = "cacca937bfd7ebf0f419cef76386a2a7cf3c138b"
idevice = [p for p in packages if p["name"] == "idevice"]
if len(idevice) != 1 or idevice[0]["version"] != "0.1.69":
    sys.exit("Unexpected idevice package.")
source = idevice[0].get("source") or ""
if not source.startswith("git+https://github.com/jkcoxson/idevice?rev=" + pin + "#") or not source.endswith("#" + pin):
    sys.exit("Unexpected idevice source pin.")
for p in sorted(packages, key=lambda p: (p["name"], p["version"])):
    if p["name"] == "continuum-local-device-bridge" and p.get("source") is None:
        continue
    if not p.get("source") or not (p.get("license") or p.get("license_file")):
        sys.exit("Missing dependency source/license metadata: " + p["name"])
    print(p["name"], p["version"], p["license"] or "license file")
print("Inventory only; not a license approval.")
PY
# These tests are inert source tests, not a live fixture run.
cargo test --locked --offline --no-default-features --lib 2>&1 | tee "$report/rust-readonly-tests.log"
cargo test --locked --offline --no-default-features --features sentinel-upgrade --lib 2>&1 | tee "$report/rust-upgrade-tests.log"
# The only iOS archive built has upgrade disabled. Never link a trial app here.
cargo build --locked --offline --no-default-features --target aarch64-apple-ios --lib 2>&1 | tee "$report/rust-ios-readonly.log"
archive="$CARGO_TARGET_DIR/aarch64-apple-ios/debug/libcontinuum_local_device_bridge.a"
[[ -f "$archive" ]] || fail "Read-only iOS static archive missing."
xcrun nm -gU "$archive" > "$work/symbols.txt" 2> "$report/nm-diagnostics.log"
for symbol in clb_open clb_peer clb_lookup clb_upgrade clb_close; do
    awk -v wanted="_$symbol" '$NF == wanted && $(NF-1) == "T" { n++ } END { exit n != 1 }' "$work/symbols.txt" || fail "Missing or duplicate ABI definition: $symbol"
    echo "$symbol" >> "$report/abi-symbols.txt"
done
# Header and real Swift wrapper must typecheck against the ARM64 iPhone SDK.
# Inclusion of the smoke reference prevents a silently excluded #if branch.
printf '#include "continuum_local_bridge.h"\n' > "$work/header-test.c"
xcrun --sdk iphoneos clang -target arm64-apple-ios16.0 -isysroot "$sdk" \
    -I "$bridge/include" -std=c11 -Wall -Wextra -Werror -fsyntax-only "$work/header-test.c" 2>&1 | tee "$report/header.log"
mkdir "$work/modules"
xcrun --sdk iphoneos swiftc -target arm64-apple-ios16.0 -sdk "$sdk" -swift-version 5 \
    -parse-as-library -emit-module -module-name ContinuumCore \
    -emit-module-path "$work/modules/ContinuumCore.swiftmodule" \
    "$source/Sources/ContinuumCore/"*.swift 2>&1 | tee "$report/core-module.log"
cat > "$work/BridgeSmoke.swift" <<'SWIFT'
import Foundation
func requireActiveBridge() -> PinnedLockdownSessionFactory {
    PinnedLockdownSessionFactory(pairingBytes: { Data() })
}
SWIFT
xcrun --sdk iphoneos swiftc -target arm64-apple-ios16.0 -sdk "$sdk" -swift-version 5 \
    -typecheck -module-name ConnectEngine -I "$work/modules" -I "$bridge/include" \
    -D CONTINUUM_ENABLE_LOCAL_BRIDGE_TRIAL \
    "$source/Sources/ConnectEngine/"*.swift "$work/BridgeSmoke.swift" 2>&1 | tee "$report/swift-wrapper.log"
cmp -s "$work/reviewed.lock" "$bridge/Cargo.lock" || fail "Cargo lock changed."
echo "Host tests, read-only iOS archive, C ABI exports and gated Swift typecheck passed. No linked app, device, pairing, renewal or install proof." > "$report/command-result.txt"
echo "Offline report: $report"

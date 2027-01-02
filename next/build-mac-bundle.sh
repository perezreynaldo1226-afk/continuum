#!/bin/bash
# Unsigned Continuum development Mac .app with a pinned, unsigned iPhone payload.
# bash next/build-mac-bundle.sh /absolute/ios-checkout <full-ios-revision> /absolute/new-output [--account-signing-trial|--first-install-trial|--sentinel-handoff-trial]
# Trial modes are explicit, separate development builds; require reviewed source
# and separate owner approval before use. Standard mode remains locked.
# Requires a clean committed Mac checkout and separate clean, pinned iOS checkout.
# No device queries, account authentication, certificate creation, or installation.
set -euo pipefail

ios="${1:-}"
pin="${2:-}"
out="${3:-}"
mode="${4:-standard}"
flags=()
case "$mode" in
    standard) ;;
    --account-signing-trial)
        flags=(-Xswiftc -DCONTINUUM_ENABLE_MAC_ACCOUNT_TRIAL -Xswiftc -DCONTINUUM_ENABLE_BOOTSTRAP_SIGNING_TRIAL) ;;
    --first-install-trial)
        flags=(-Xswiftc -DCONTINUUM_ENABLE_MAC_ACCOUNT_TRIAL -Xswiftc -DCONTINUUM_ENABLE_BOOTSTRAP_SIGNING_TRIAL
            -Xswiftc -DCONTINUUM_ENABLE_BOOTSTRAP_INSTALL_TRIAL -Xswiftc -DCONTINUUM_ENABLE_BOOTSTRAP_OWNER_SLOT_TRIAL) ;;
    --sentinel-handoff-trial)
        flags=(-Xswiftc -DCONTINUUM_ENABLE_SENTINEL_HANDOFF_TRIAL) ;;
    *) echo "unknown build mode" >&2; exit 2 ;;
esac
[[ "$#" -le 4 ]] || { echo "too many arguments" >&2; exit 2; }
[[ "$ios" == /* && "$out" == /* && "$pin" =~ ^[0-9a-f]{40}$ ]] || {
    echo "usage: $0 /absolute/ios-checkout <full-ios-revision> /absolute/new-output [trial mode]" >&2; exit 2;
}
[[ ! -e "$out" && ! -L "$out" ]] || { echo "refusing existing output" >&2; exit 2; }
[[ -d "$(dirname "$out")" ]] || { echo "output parent must exist" >&2; exit 2; }
here="$(cd "$(dirname "$0")" && pwd -P)"
mac="$(git -C "$here" rev-parse --show-toplevel)"
ios="$(cd "$ios" && pwd -P)"
[[ "$(git -C "$ios" rev-parse --show-toplevel)" == "$ios" ]] || { echo "choose the iOS repository root" >&2; exit 2; }
[[ "$mac" != "$ios" ]] || { echo "use separate Mac and iOS checkouts" >&2; exit 2; }
[[ "$(git -C "$ios" rev-parse HEAD)" == "$pin" ]] || { echo "iOS checkout is not at the requested revision" >&2; exit 2; }
for repo in "$mac" "$ios"; do
    [[ -z "$(git -C "$repo" status --porcelain --untracked-files=all -- next)" ]] || {
        echo "refusing uncommitted next/ changes" >&2; exit 2;
    }
done
mac_revision="$(git -C "$mac" rev-parse HEAD)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
work="$(mktemp -d "${TMPDIR:-/tmp}/continuum-mac-bundle.XXXXXX")"
trap 'rm -rf "$work"' EXIT

# Work from the exact committed iOS tree, rather than mutable ignored files in
# the caller's worktree. The nested script needs Git metadata to name its input.
git -C "$ios" worktree add --detach "$work/ios" "$pin" >/dev/null
cleanup() {
    git -C "$ios" worktree remove --force "$work/ios" >/dev/null 2>&1 || true
    rm -rf "$work"
}
trap cleanup EXIT
bash "$work/ios/next/Apps/iOS/build-unsigned-ipa.sh" "$work/phone"

mkdir "$work/mac"
git -C "$mac" archive "$mac_revision" next | tar -x -C "$work/mac"
package="$work/mac/next"
# Validate manifest and streamed byte digest before generating the embedded pin.
# Values rendered into Swift are strictly ASCII and bounded.
python3 - "$work/phone" "$pin" "$package/Sources/ContinuumNextMac/BundledPhoneBuildPin.swift" "$work/ios/next/Apps/iOS/ContinuumNext/Continuum.entitlements" <<'PY'
import hashlib, json, pathlib, plistlib, re, sys
root, revision, swift = pathlib.Path(sys.argv[1]), sys.argv[2], pathlib.Path(sys.argv[3])
manifest = root / "build.json"
ipa = root / "Continuum-unsigned.ipa"
if manifest.is_symlink() or not manifest.is_file() or manifest.stat().st_size > 16384 or ipa.is_symlink() or not ipa.is_file():
    raise SystemExit("invalid phone output")
m = json.loads(manifest.read_bytes())
size = ipa.stat().st_size
if not (0 < size <= 256 * 1024 * 1024):
    raise SystemExit("invalid phone payload size")
h = hashlib.sha256()
with ipa.open("rb") as stream:
    for chunk in iter(lambda: stream.read(1024 * 1024), b""):
        h.update(chunk)
digest = h.hexdigest()
def version(value):
    return isinstance(value, str) and re.fullmatch(r"[A-Za-z0-9.+-]{1,64}", value) is not None
if not (re.fullmatch(r"[0-9a-f]{40}", revision) and m.get("commit") == revision and m.get("sha256") == digest and m.get("signed") is False
        and m.get("identifier") == "org.continuum.next" and version(m.get("version")) and version(m.get("build"))
        and isinstance(m.get("xcode"), str) and m["xcode"]):
    raise SystemExit("phone manifest does not match pinned unsigned payload")
# Record the exact source entitlement template in the embedded pin.
# This is not a signature or runtime isolation verdict.
entitlements_file = pathlib.Path(sys.argv[4])
prefix = "$(AppIdentifierPrefix)org.continuum.next"
expected_groups = [prefix] + [f"{prefix}.hosted.{i}" for i in range(1, 17)]
hosted_contract = False
if entitlements_file.is_file() and not entitlements_file.is_symlink() and entitlements_file.stat().st_size <= 16384:
    try:
        hosted_contract = plistlib.loads(entitlements_file.read_bytes()) == {"keychain-access-groups": expected_groups}
    except (ValueError, plistlib.InvalidFileException):
        pass
swift.write_text(
    'import MacSigningAdapter\n\n'
    'enum BundledPhoneBuildPin {\n'
    '    static let expected: BundledPhonePin? = BundledPhonePin(\n'
    f'        revision: "{revision}", sha256: "{digest}", size: {size},\n'
    f'        identifier: "org.continuum.next", version: "{m["version"]}", build: "{m["build"]}", hostedGroupContract: {str(hosted_contract).lower()})\n'
    '}\n', encoding="utf-8")
PY

# The Mac host is built from its committed source plus only the generated pin.
xcrun swift build --package-path "$package" --scratch-path "$work/swift-build" --configuration release --product ContinuumNextMac ${flags[@]+"${flags[@]}"}
bin="$(xcrun swift build --package-path "$package" --scratch-path "$work/swift-build" --configuration release --show-bin-path ${flags[@]+"${flags[@]}"})"
[[ -x "$bin/ContinuumNextMac" ]] || { echo "Mac executable missing" >&2; exit 1; }

app="$work/Continuum.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/PhonePayload"
cp "$bin/ContinuumNextMac" "$app/Contents/MacOS/ContinuumNextMac"
cp "$work/phone/Continuum-unsigned.ipa" "$work/phone/build.json" "$app/Contents/Resources/PhonePayload/"
# Resources are copied only from the verified private build output.
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Continuum</string>
<key>CFBundleDisplayName</key><string>Continuum</string>
<key>CFBundleIdentifier</key><string>org.continuum.next.mac</string>
<key>CFBundleExecutable</key><string>ContinuumNextMac</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.1</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
/usr/bin/plutil -lint "$app/Contents/Info.plist" >/dev/null
# Refuse another writer's output. No signing or release publication.
mkdir "$out"
mv "$app" "$out/Continuum.app"
printf 'Mac source: %s\niPhone source: %s\nBuild mode: %s\n' "$mac_revision" "$pin" "$mode" > "$out/source-revisions.txt"
echo "$out/Continuum.app"

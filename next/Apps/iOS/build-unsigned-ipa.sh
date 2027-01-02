#!/bin/bash
# Builds the Continuum iPhone app from this checkout as an UNSIGNED IPA, for the Mac app to carry and sign at setup.
#
#   bash next/Apps/iOS/build-unsigned-ipa.sh /absolute/new/output-folder
#
# Writes Continuum-unsigned.ipa, Continuum-unsigned.ipa.sha256 and build.json (commit, Xcode, digest) into a folder
# that must not exist yet. Refuses a checkout with uncommitted changes, so a digest always names one commit.
# Nothing is signed (CODE_SIGNING_ALLOWED=NO); the archive is written by zip (no data descriptors, symlinks kept).
set -euo pipefail

out="${1:-}"
[[ "$out" == /* ]] || { echo "usage: $0 /absolute/new/output-folder" >&2; exit 2; }
[[ ! -e "$out" ]] || { echo "refusing: $out already exists" >&2; exit 2; }

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(git -C "$here" rev-parse --show-toplevel)"
if [[ -n "$(git -C "$repo" status --porcelain -- next)" ]]; then
    echo "refusing: next/ has uncommitted changes; commit first so the digest names one commit" >&2
    exit 2
fi
commit="$(git -C "$repo" rev-parse HEAD)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
xcode="$(xcodebuild -version | tr '\n' ' ' | sed 's/ *$//')"

work="$(mktemp -d "${TMPDIR:-/tmp}/continuum-ipa.XXXXXX")"
trap 'rm -rf "$work"' EXIT
xcodebuild -project "$here/ContinuumNext.xcodeproj" -scheme ContinuumNext -configuration Release \
    -sdk iphoneos -destination 'generic/platform=iOS' -derivedDataPath "$work/derived" \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build > "$work/build.log" 2>&1 \
    || { tail -30 "$work/build.log" >&2; echo "build failed" >&2; exit 1; }

app="$work/derived/Build/Products/Release-iphoneos/ContinuumNext.app"
[[ -d "$app" ]] || { echo "build produced no app" >&2; exit 1; }
if codesign -d "$app" >/dev/null 2>&1; then echo "refusing: the build is signed" >&2; exit 1; fi

mkdir -p "$work/stage/Payload"
cp -R "$app" "$work/stage/Payload/"
(cd "$work/stage" && /usr/bin/zip -q -r -X -y "$work/Continuum-unsigned.ipa" Payload)
digest="$(shasum -a 256 "$work/Continuum-unsigned.ipa" | cut -d' ' -f1)"

mkdir "$out"
mv "$work/Continuum-unsigned.ipa" "$out/"
echo "$digest  Continuum-unsigned.ipa" > "$out/Continuum-unsigned.ipa.sha256"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Info.plist")"
build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app/Info.plist")"
identifier="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")"
cat > "$out/build.json" <<EOF
{
  "commit": "$commit",
  "xcode": "$xcode",
  "identifier": "$identifier",
  "version": "$version",
  "build": "$build",
  "sha256": "$digest",
  "signed": false
}
EOF
echo "$out/Continuum-unsigned.ipa"
echo "sha256 $digest (commit ${commit:0:7})"

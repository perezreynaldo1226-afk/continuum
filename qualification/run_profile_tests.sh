#!/bin/sh
set -eu
cd "$(dirname "$0")"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
swiftc -parse-as-library ProfileVerification.swift ProfileVerificationTests.swift -o "$tmp/profile-tests"
"$tmp/profile-tests"

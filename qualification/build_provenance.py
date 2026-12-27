"""Verify SwiftPM lockfiles and actual package checkouts before/after an unsigned build."""
import hashlib
import json
from pathlib import Path
import subprocess

LOCKS = {
    "sidestore": (
        "AltStore.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved",
        "b9cf39520642819a7a90d0c49330783d3c5875df",
    ),
    "livecontainer": (
        "LiveContainer.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved",
        "53c23c5d54ced4d8ec8e20143ae74205821819ad",
    ),
}

def git_blob(data):
    return hashlib.sha1(b"blob " + str(len(data)).encode() + b"\0" + data).hexdigest()

def pin_map(pins):
    result = {}
    for pin in pins:
        ident = pin["identity"].casefold()
        revision = pin["state"]["revision"]
        if ident in result or len(revision) != 40 or any(c not in "0123456789abcdef" for c in revision):
            raise ValueError(f"invalid or duplicate package pin: {ident}")
        result[ident] = pin
    return result

def verify_lock(path, expected_sha, expected_pins):
    path = Path(path)
    if path.is_symlink() or not path.is_file():
        raise ValueError(f"missing or symbolic package lock: {path.name}")
    data = path.read_bytes()
    if git_blob(data) != expected_sha:
        raise ValueError(f"package lock bytes changed: {path.name}")
    actual = pin_map(json.loads(data)["pins"])
    if actual != pin_map(expected_pins):
        raise ValueError(f"package lock pins differ: {path.name}")
    return actual

def package_pins(key, baseline):
    store = baseline["packagePins"]
    if key == "sidestore":
        return store
    if key == "livecontainer":
        host = [p for p in store if p["identity"] == "swift-asn1"]
        if len(host) != 1:
            raise ValueError("reviewed host swift-asn1 pin missing")
        return host
    raise ValueError(f"unknown project: {key}")

def verify_project_lock(key, root, baseline):
    rel, sha = LOCKS[key]
    return verify_lock(Path(root) / rel, sha, package_pins(key, baseline))

def verify_checkouts(checkouts, pins):
    root = Path(checkouts).resolve()
    if not root.is_dir():
        raise ValueError("package checkout directory missing")
    found = {}
    for child in root.iterdir():
        if not child.is_dir() or child.is_symlink():
            raise ValueError(f"unexpected package checkout entry: {child.name}")
        ident = child.name.casefold()
        if ident in found:
            raise ValueError(f"duplicate package checkout: {ident}")
        found[ident] = child
    if set(found) != set(pins):
        raise ValueError(f"package checkout identities differ: missing {sorted(set(pins)-set(found))}; extra {sorted(set(found)-set(pins))}")
    results = {}
    for ident, child in found.items():
        def git(*args):
            return subprocess.check_output(["git", "-C", str(child), *args], text=True).strip()
        if Path(git("rev-parse", "--show-toplevel")).resolve() != child.resolve():
            raise ValueError(f"{ident}: checkout is not its own Git root")
        actual = git("rev-parse", "HEAD")
        expected = pins[ident]["state"]["revision"]
        if actual != expected:
            raise ValueError(f"{ident}: revision mismatch: {actual} != {expected}")
        if git("status", "--porcelain", "--untracked-files=no", "--ignore-submodules=none"):
            raise ValueError(f"{ident}: tracked package checkout is dirty")
        results[ident] = actual
    return results

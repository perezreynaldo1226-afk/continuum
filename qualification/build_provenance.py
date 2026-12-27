"""Verify SwiftPM lockfiles, checkouts and binary artifacts around an unsigned build."""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess

# Paths only: the reviewed lock hashes live in baseline.json.
LOCKS = {
    "livecontainer": (0, "LiveContainer.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"),
    "sidestore": (1, "AltStore.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"),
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
    index, rel = LOCKS[key]
    sha = baseline["repositories"][index]["files"][rel]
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
        # SwiftPM compiles by directory, so an added file matters as much as a changed one.
        dirty = git("status", "--porcelain", "--untracked-files=all", "--ignored", "--ignore-submodules=none")
        if dirty:
            raise ValueError(f"{ident}: package checkout has changed or added files: {dirty.splitlines()[:5]}")
        results[ident] = actual
    return results

BINARY_TARGET = re.compile(r'\.binaryTarget\(\s*name:\s*"([^"]+)",\s*url:\s*"([^"]+)",\s*checksum:\s*"([0-9a-f]{64})"\s*,?\s*\)')

def declared_artifacts(package_roots):
    """Checksums from reviewed manifests, keyed by (target name, URL)."""
    result = {}
    for root in package_roots:
        for manifest in sorted(Path(root).glob("Package*.swift")):
            code = "\n".join(l for l in manifest.read_text().splitlines() if not l.lstrip().startswith("//"))
            for name, url, checksum in BINARY_TARGET.findall(code):
                if result.setdefault((name, url), checksum) != checksum:
                    raise ValueError(f"conflicting binary checksum: {name}")
    return result

def tree_digest(root):
    digest = hashlib.sha256()
    for path in sorted(Path(root).rglob("*"), key=lambda p: p.relative_to(root).as_posix()):
        rel = path.relative_to(root).as_posix().encode()
        if path.is_symlink():
            kind, data = b"L", os.readlink(path).encode()
        elif path.is_file():
            kind, data = b"F", path.read_bytes()
        else:
            continue
        digest.update(kind + len(rel).to_bytes(8, "big") + rel + hashlib.sha256(data).digest())
    return digest.hexdigest()

def verify_artifacts(packages, package_roots):
    """Match every resolved binary to a reviewed checksum and digest its files.

    SwiftPM checks the downloaded archive against that checksum. The digest shows
    whether the extracted files changed during the build; it does not show how
    the publisher built the binary.
    """
    packages = Path(packages).resolve()
    state = json.loads((packages / "workspace-state.json").read_text())["object"]
    declared = declared_artifacts(package_roots)
    results, known = {}, set()
    for item in state["artifacts"]:
        # Separate packages may ship same-named targets, so names alone collide.
        name = f'{item["packageRef"]["identity"].casefold()}/{item["targetName"]}'
        source = item["source"]
        if source.get("type") != "remote":
            raise ValueError(f"{name}: binary artifact is not a checksummed download")
        if declared.get((item["targetName"], source["url"])) != source["checksum"]:
            raise ValueError(f"{name}: no reviewed manifest declares {source['url']} with checksum {source['checksum']}")
        path = Path(item["path"]).resolve()
        if packages / "artifacts" not in path.parents or not path.is_dir():
            raise ValueError(f"{name}: artifact is missing or outside the package directory")
        if name in results or path in known:
            raise ValueError(f"duplicate binary artifact: {name}")
        known.add(path)
        results[name] = {"checksum": source["checksum"], "tree": tree_digest(path)}
    present = {p.resolve() for p in (packages / "artifacts").rglob("*.xcframework")}
    if present - known:
        raise ValueError(f"unrecorded binary artifacts: {sorted(p.name for p in present - known)}")
    return results

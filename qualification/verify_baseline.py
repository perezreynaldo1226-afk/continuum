"""Read-only local Git baseline verification. No fetch, build, signing or device I/O."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import sys

def git(root, *args):
    # Git status can otherwise refresh the index; explicitly avoid optional locks.
    return subprocess.run(["git", "--no-optional-locks", "-C", str(root), *args],
                          check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE).stdout

def blob_hash(data):
    return hashlib.sha1(b"blob " + str(len(data)).encode() + b"\0" + data).hexdigest()

def check_repo(root, spec):
    errors = []
    root = Path(root).resolve()
    try:
        if Path(git(root, "rev-parse", "--show-toplevel").decode().strip()).resolve() != root:
            return ["path is not the repository root"]
        if git(root, "rev-parse", "--verify", "HEAD").decode().strip() != spec["commit"]:
            errors.append("HEAD differs from reviewed commit")
        if git(root, "status", "--porcelain", "--untracked-files=all", "--ignore-submodules=none").strip():
            errors.append("working tree is not clean")
        for path, expected in spec["files"].items():
            try:
                data = git(root, "show", "HEAD:" + path)
                if blob_hash(data) != expected:
                    errors.append("committed blob mismatch: " + path)
                if not (root / path).is_file() or (root / path).is_symlink():
                    errors.append("working file missing or symbolic link: " + path)
                elif blob_hash((root / path).read_bytes()) != expected:
                    errors.append("working file bytes mismatch: " + path)
            except (OSError, subprocess.CalledProcessError):
                errors.append("could not verify file: " + path)
        actual = {}
        for entry in git(root, "ls-tree", "-r", "-z", "HEAD").split(b"\0"):
            if not entry:
                continue
            meta, path = entry.split(b"\t", 1)
            mode, kind, sha = meta.decode().split()
            if mode == "160000":
                actual[path.decode()] = sha
        if actual != spec["gitlinks"]:
            errors.append("root gitlinks differ from reviewed tree")
        for line in git(root, "submodule", "status", "--recursive").decode().splitlines():
            if not line.startswith(" "):
                errors.append("submodule uninitialized, mismatched, or conflicted: " + line.strip())
    except (OSError, subprocess.CalledProcessError, ValueError) as e:
        errors.append("cannot verify repository: " + type(e).__name__)
    return errors

def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--livecontainer", type=Path, required=True)
    p.add_argument("--sidestore", type=Path, required=True)
    args = p.parse_args()
    manifest = json.loads(Path(__file__).with_name("baseline.json").read_text())
    results = {}
    for root, spec in zip((args.livecontainer, args.sidestore), manifest["repositories"]):
        results[spec["repo"]] = check_repo(root, spec)
    passed = not any(results.values())
    print(json.dumps({"source_baseline_pass": passed, "repositories": results,
                      "binary_provenance": "unverified", "release_ready": False}, indent=2))
    return 0 if passed else 1

if __name__ == "__main__":
    sys.exit(main())

"""Read-only local Git baseline verification. No fetch, build, signing or device I/O."""
import argparse
import hashlib
import json
import os
import re
from pathlib import Path, PurePosixPath
import subprocess
import sys
import unicodedata

def git(root, *args):
    # Git status can otherwise refresh the index; explicitly avoid optional locks.
    return subprocess.run(["git", "--no-optional-locks", "-C", str(root), *args],
                          check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE).stdout

def blob_hash(data):
    return hashlib.sha1(b"blob " + str(len(data)).encode() + b"\0" + data).hexdigest()

def folded(path):
    # Mac checkouts usually ignore case and Unicode form in names.
    return unicodedata.normalize("NFC", path).casefold()

def unsafe_path(path):
    if not isinstance(path, str) or not path or not path.isprintable() or "\\" in path:
        return True
    pure = PurePosixPath(path)
    return (pure.is_absolute() or str(pure) != path or
            any(part == ".." or folded(part) == ".git" for part in pure.parts))

def absent_paths(spec):
    """Reviewed paths that patches may create. Optional; no entry means none."""
    paths = spec.get("absent_files", [])
    if not isinstance(paths, list):
        raise ValueError("absent_files must be a list")
    if any(unsafe_path(path) for path in paths):
        raise ValueError("unsafe absent path")
    names = [folded(path) for path in paths]
    known = set(names) | {folded(path) for path in spec["files"]}
    if len(set(names)) != len(names) or len(known) != len(names) + len(spec["files"]):
        raise ValueError("absent path listed twice or also listed as an existing file")
    if any(folded(str(parent)) in known for path in paths for parent in PurePosixPath(path).parents):
        raise ValueError("absent path is inside a listed file")
    spellings = {}
    for path in [*paths, *spec["files"]]:
        for parent in PurePosixPath(path).parents:
            if spellings.setdefault(folded(str(parent)), str(parent)) != str(parent):
                raise ValueError("one directory is spelled differently: " + str(parent))
    return set(paths)

def spellings_on_disk(root, path):
    """Names in an existing directory that a Mac could treat as this path."""
    directory = (root / path).parent
    if directory.is_symlink() or not directory.is_dir():
        return set()
    return {name for name in os.listdir(directory) if folded(name) == folded(path.rsplit("/", 1)[-1])}

def extra_files(root):
    """Every file Git does not track, including ignored files and submodules."""
    found = set()
    modules = [line[1:].split(" ", 1)[1] for line in
               os.fsdecode(git(root, "submodule", "status", "--recursive")).splitlines()]
    for module in ["", *(re.sub(r" \([^()]*\)$", "", name) + "/" for name in modules)]:
        found |= {module + os.fsdecode(name) for name in
                  git(Path(root) / module, "ls-files", "--others", "-z").split(b"\0") if name}
    return found

def check_absent(root, spec):
    """Prove each path is new: in the complete pinned tree and on disk."""
    errors = []
    try:
        absent = absent_paths(spec)
    except ValueError as e:
        return [str(e)]
    if not absent:
        return errors
    entries, directories = {}, {}
    for entry in git(root, "ls-tree", "-r", "-z", "HEAD").split(b"\0"):
        if entry:
            path = os.fsdecode(entry.split(b"\t", 1)[1])
            entries[folded(path)] = path
            for parent in PurePosixPath(path).parents:
                directories.setdefault(folded(str(parent)), set()).add(str(parent))
    for path in sorted(absent):
        if folded(path) in entries or folded(path) in directories:
            errors.append("path already exists in the pinned tree: " + path)
        # The disk can hold ignored files, or another spelling of this name.
        if spellings_on_disk(root, path):
            errors.append("path already exists in the checkout: " + path)
        for parent in list(PurePosixPath(path).parents)[:-1]:
            name = str(parent)
            # Files, symbolic links and submodules are all tree entries.
            if folded(name) in entries:
                errors.append(f"parent of {path} is not a directory in the pinned tree: {name}")
            elif directories.get(folded(name), {name}) != {name}:
                errors.append(f"parent of {path} differs from the pinned directory only by spelling: {name}")
            elif spellings_on_disk(root, name) - {PurePosixPath(name).name}:
                errors.append(f"parent of {path} is spelled differently in the checkout: {name}")
            elif os.path.lexists(root / name) and ((root / name).is_symlink() or not (root / name).is_dir()):
                errors.append(f"parent of {path} is not a directory in the checkout: {name}")
    return errors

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
        errors += check_absent(root, spec)
        extra = extra_files(root)
        if extra:
            errors.append(f"unexpected files, ignored ones included: {sorted(extra)[:20]}")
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

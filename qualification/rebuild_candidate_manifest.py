"""Recompute candidate patch digests from clean, pinned source; never approve a candidate."""
import argparse
import json
import pathlib
import tempfile
from prepare_review import HERE, replay, touched
from verify_baseline import check_repo

def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--livecontainer", type=pathlib.Path, required=True)
    p.add_argument("--sidestore", type=pathlib.Path, required=True)
    p.add_argument("--write", action="store_true", help="replace candidate digest manifest after both replays pass")
    args = p.parse_args()
    roots = [args.livecontainer.resolve(), args.sidestore.resolve()]
    if roots[0] == roots[1]:
        p.error("use separate clean pinned checkouts")
    keys = ["livecontainer", "sidestore"]
    specs = json.loads((HERE / "baseline.json").read_text())["repositories"]
    order = json.loads((HERE / "patch_order.json").read_text())
    if len(specs) != 2 or set(order) != set(keys):
        p.error("unexpected manifest shape")
    expected = {}
    for key, root, spec in zip(keys, roots, specs):
        patches = order[key]
        if not patches or len(patches) != len(set(patches)):
            p.error(f"{key}: empty or duplicate patch order")
        for name in patches:
            path = pathlib.PurePosixPath(name)
            if path.is_absolute() or ".." in path.parts or path.suffix != ".patch" or not (HERE / path).is_file():
                p.error(f"{key}: invalid patch name {name!r}")
        errors = check_repo(root, spec)
        if errors:
            p.error(f"{key}: pinned source verification failed: {errors}")
        uncovered = set(touched(patches)) - set(spec["files"])
        if uncovered:
            p.error(f"{key}: new source paths need separate baseline review: {sorted(uncovered)}")
        expected[key] = replay(root, spec, patches)
    destination = HERE / "patched_blob_manifest.json"
    if not args.write:
        if json.loads(destination.read_text()) != expected:
            p.error("candidate digest mismatch; inspect changes before regenerating on your branch")
        print("Candidate manifest matches clean pinned replay.")
        return
    # An atomic replacement occurs only after both complete replays.
    with tempfile.NamedTemporaryFile(mode="w", dir=HERE, prefix=".candidate-", delete=False) as handle:
        path = pathlib.Path(handle.name)
        json.dump(expected, handle, indent=2, sort_keys=True)
        handle.write("\n")
    try:
        path.replace(destination)
    finally:
        if path.exists():
            path.unlink()
    print("Candidate manifest regenerated; independent approval and native tests still required.")

if __name__ == "__main__":
    main()

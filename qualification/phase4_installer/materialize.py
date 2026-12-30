"""Puts Continuum Setup together in a new folder: continuum_setup, and the pinned files of BariStore, each checked."""

import argparse
import hashlib
import json
import pathlib
import re
import shutil
import subprocess
import urllib.request
from concurrent.futures import ThreadPoolExecutor

HERE = pathlib.Path(__file__).resolve().parent


def fetch(source, lock, name):
    """From a local repository that has the pinned commit, or from GitHub: a-Shell has no git."""
    if source:
        return subprocess.run(["git", "-C", str(source), "show", "%s:%s" % (lock["commit"], name)], check=True, capture_output=True).stdout
    with urllib.request.urlopen("https://raw.githubusercontent.com/%s/%s/%s" % (lock["repo"], lock["commit"], name), timeout=60) as r:
        return r.read(4 << 20)


def baristore(source, target, lock, tests=False):
    """Nothing is run, and nothing is kept that is not the pinned file."""
    wanted = {**lock["files"], **(lock["testFiles"] if tests else {})}
    with ThreadPoolExecutor(8) as pool:
        found = dict(zip(wanted, pool.map(lambda name: fetch(source, lock, name), wanted)))
    for name, digest in wanted.items():
        data = found[name]
        if hashlib.sha256(data).hexdigest() != digest:
            raise RuntimeError("not the pinned file: " + name)
        to = target / ("BariStore-LICENSE" if name == "LICENSE" else name)
        to.parent.mkdir(parents=True, exist_ok=True)
        to.write_bytes(data)


def materialize(target, source=None, tests=False):
    lock = json.loads((HERE / "baristore.json").read_text())
    target.mkdir(parents=True)          # Never into a folder that is there.
    baristore(source, target, lock, tests)
    shutil.copytree(HERE / "continuum_setup", target / "continuum_setup", ignore=shutil.ignore_patterns("__pycache__", "REVISION"))
    # GitHub names the folder of a download after its commit.
    commit = re.fullmatch("continuum-([0-9a-f]{40})", HERE.parents[1].name)
    if commit:
        (target / "continuum_setup/REVISION").write_text(commit.group(1) + "\n")


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("target", type=pathlib.Path)
    p.add_argument("--source", type=pathlib.Path)
    a = p.parse_args()
    materialize(a.target, a.source)

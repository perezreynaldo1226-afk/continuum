"""Puts Continuum Setup together in a new folder: continuum_setup, and the pinned files of BariStore, each checked."""

import argparse
import hashlib
import json
import pathlib
import shutil
import subprocess
import tempfile

HERE = pathlib.Path(__file__).resolve().parent


def git(*args):
    return subprocess.run(["git", *map(str, args)], check=True, capture_output=True).stdout


def baristore(source, target, lock, tests=False):
    """`source`: a repository that has the pinned commit. Nothing from it is run."""
    for name, digest in {**lock["files"], **(lock["testFiles"] if tests else {})}.items():
        data = git("-C", source, "show", "%s:%s" % (lock["commit"], name))
        if hashlib.sha256(data).hexdigest() != digest:
            raise RuntimeError("not the pinned file: " + name)
        to = target / ("BariStore-LICENSE" if name == "LICENSE" else name)
        to.parent.mkdir(parents=True, exist_ok=True)
        to.write_bytes(data)


def materialize(target, source=None, tests=False):
    lock = json.loads((HERE / "baristore.json").read_text())
    target.mkdir(parents=True)          # Never into a folder that is there.
    with tempfile.TemporaryDirectory() as t:
        if source is None:
            source = t
            git("init", "-q", t)
            git("-C", t, "fetch", "-q", "--depth=1", "https://github.com/%s.git" % lock["repo"], lock["commit"])
        baristore(source, target, lock, tests)
    shutil.copytree(HERE / "continuum_setup", target / "continuum_setup", ignore=shutil.ignore_patterns("__pycache__"))


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("target", type=pathlib.Path)
    p.add_argument("--source", type=pathlib.Path)
    a = p.parse_args()
    materialize(a.target, a.source)

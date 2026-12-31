"""Continuum Setup in one command, for a-Shell:  python3 continuum_go.py STEP

Downloads one pinned commit of the Continuum repository, checks its SHA-256 against the value written below, unpacks it
safely, builds a fresh Setup folder with materialize.py (which checks every BariStore file it fetches), and runs the step.
It changes nothing by itself: every question the step asks, it still asks. If the download is not the pinned one, it
stops before running anything.

Steps (the update of Continuum, on a disposable branch):
  update     sequence 1 to 2: signs in once through the private server, shows the plan, asks "Go on?"
  continue   after an interruption: looks first, and goes on only where it is safe
  check      read only
  cancel     ends an update that can't go on (it asks first)
Before `update`: Continuum-release-2.zip in a-Shell's top folder (it is checked and unpacked here), and the installed
version's folder `release` (keys.json, release.json, Continuum.ipa) next to it."""

import hashlib
import io
import os
import sys
import tarfile
import urllib.request
import zipfile

COMMIT = "94cf63a3eb217ff4a9a34443f48449e55791233f"
SHA256 = "050c8a3f3c20e2d47b249e32393fc589e2bcf82b9dbe7a92f5ea7dd93ade8ae9"
URL = "https://codeload.github.com/perezreynaldo1226-afk/continuum/tar.gz/" + COMMIT
RELEASE_ZIP = ("Continuum-release-2.zip", 34086978, "e24dbd1d665422a76dbc99f65d3b928eb461e53a19d1cfeec89f1426873b8992")
RELEASE_FILES = ("keys.json", "release.json", "Continuum.ipa")
NEW, PREVIOUS = "release-2", "release"
STEPS = ("update", "continue", "check", "cancel")
SIGNS_IN = STEPS                              # Any sign-in, and its checks, through the owner's private server only.


def documents():
    d = os.path.join(os.path.expanduser("~"), "Documents")
    return d if os.path.isdir(d) else os.getcwd()


def download():
    with urllib.request.urlopen(URL, timeout=120) as r:
        data = r.read(64 << 20)
    found = hashlib.sha256(data).hexdigest()
    if found != SHA256:
        sys.exit("The download is not the pinned one (%s…). Nothing was run." % found[:12])
    return data


def unpack(data, into):
    """Only plain files and folders, each inside `into`."""
    top = "continuum-" + COMMIT
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as t:
        members = t.getmembers()
        for m in members:
            parts = m.name.split("/")
            if parts[0] != top or m.name.startswith("/") or ".." in parts or not (m.isfile() or m.isdir()):
                sys.exit("The download has an entry that isn't a plain file or folder (%s). Nothing was run." % m.name)
        for m in members:
            target = os.path.join(into, m.name)
            if m.isdir():
                os.makedirs(target, exist_ok=True)
            elif m.isfile():
                os.makedirs(os.path.dirname(target), exist_ok=True)
                with t.extractfile(m) as src, open(target, "wb") as dst:
                    dst.write(src.read())
    return os.path.join(into, top)


def release(home):
    """The new release's folder, from the pinned zip: its three files only, once."""
    folder = os.path.join(home, NEW)
    if all(os.path.isfile(os.path.join(folder, f)) for f in RELEASE_FILES):
        return folder
    name, size, sha = RELEASE_ZIP
    path = os.path.join(home, name)
    if not os.path.isfile(path):
        sys.exit("%s isn't in a-Shell's top folder. Save it there in Files first. Nothing was run." % name)
    with open(path, "rb") as f:
        data = f.read(size + 1)
    if len(data) != size or hashlib.sha256(data).hexdigest() != sha:
        sys.exit("%s is not the pinned one. Nothing was run." % name)
    with zipfile.ZipFile(io.BytesIO(data)) as z:
        if sorted(z.namelist()) != sorted(RELEASE_FILES):
            sys.exit("%s has other files than expected. Nothing was run." % name)
        os.makedirs(folder, exist_ok=True)
        for f in RELEASE_FILES:
            with open(os.path.join(folder, f), "wb") as out:
                out.write(z.read(f))
    print("Release checked (SHA-256 %s…) and unpacked into %s." % (sha[:12], NEW), flush=True)
    return folder


def main(argv):
    if len(argv) != 1 or argv[0] not in STEPS:
        sys.exit(__doc__)
    home = documents()
    words = [argv[0]]
    if argv[0] == "update":
        previous = os.path.join(home, PREVIOUS)
        if not all(os.path.isfile(os.path.join(previous, f)) for f in ("release.json", "Continuum.ipa")):
            sys.exit("The installed version's folder `%s` (with release.json and Continuum.ipa) isn't in a-Shell's top folder. "
                     "Nothing was run." % PREVIOUS)
        words += ["--release", release(home), "--previous", previous]
    if argv[0] in SIGNS_IN:
        words.append("--anisette=private")
    where = os.path.join(home, ".continuum-go", COMMIT[:12])
    setup = os.path.join(where, "setup")
    if not os.path.isfile(os.path.join(setup, "continuum_setup", "REVISION")):
        print("Downloading Continuum Setup %s…" % COMMIT[:12], flush=True)
        source = unpack(download(), where)
        print("Checked (SHA-256 %s…). Putting Setup together…" % SHA256[:12], flush=True)
        if os.path.exists(setup):
            sys.exit("An unfinished folder is in the way: %s. Delete it in Files, then run this again." % setup)
        sys.path.insert(0, os.path.join(source, "qualification", "phase4_installer"))
        import materialize
        materialize.materialize(__import__("pathlib").Path(setup))
        sys.path.pop(0)
    os.chdir(setup)
    sys.path.insert(0, setup)
    import importlib
    step = importlib.import_module("continuum_setup.__main__")
    try:
        step.main(words)
    except (step.Stop, KeyboardInterrupt, EOFError) as e:
        sys.exit(str(e) or "Stopped. To go on: python3 continuum_go.py continue")
    except Exception as e:
        # Like Setup itself: no details that could hold something private.
        sys.exit("Something went wrong (%s). Nothing is repeated by itself. To go on: python3 continuum_go.py continue"
                 % type(e).__name__)


if __name__ == "__main__":
    main(sys.argv[1:])

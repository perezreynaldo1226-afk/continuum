"""Continuum Setup in one command, for a-Shell:  python3 continuum_go.py STEP [PACKAGE]

Downloads one pinned commit of the Continuum repository, checks its SHA-256 against the value written below, unpacks it
safely, builds a fresh Setup folder with materialize.py (which checks every BariStore file it fetches), and runs the step.
It changes nothing by itself: every question the step asks, it still asks. If the download is not the pinned one, it
stops before running anything.

Steps (the update trial, on the disposable branch of PR #94):
  install-a PACKAGE   install version A of the test app (one Apple sign-in through the private server)
  confirm-a           after opening version A
  install-b PACKAGE   install version B over it (no sign-in)
  confirm-b           after opening version B
  look | show         read only
  end                 end an unfinished trial where it is (you type END); it stays on record
PACKAGE is a file name in a-Shell's top folder, for example UpdateTest-A-unsigned.ipa."""

import hashlib
import io
import os
import sys
import tarfile
import urllib.request

COMMIT = "6d01dfb2784df2b456c0f62deffc1131a0f90e7e"
SHA256 = "aaf5afa73da46406aed50f4df4d0c8f414523bc3b14f2a0a00466d51e3f22cf6"
URL = "https://codeload.github.com/perezreynaldo1226-afk/continuum/tar.gz/" + COMMIT
MODULE = "continuum_setup.update_trial"
STEPS = {"install-a": 2, "confirm-a": 1, "install-b": 2, "confirm-b": 1, "look": 1, "show": 1, "end": 1}
PRIVATE = ("install-a",)                     # The steps that sign in: through the owner's private server only.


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


def main(argv):
    if not argv or STEPS.get(argv[0]) != len(argv):
        sys.exit(__doc__)
    home = documents()
    if len(argv) == 2:
        package = os.path.join(home, os.path.basename(argv[1]))
        if not os.path.isfile(package):
            sys.exit("%s isn't in a-Shell's top folder. Save it there in Files first." % os.path.basename(argv[1]))
        argv = [argv[0], package]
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
    step = importlib.import_module(MODULE)
    args = argv + (["--anisette=private"] if argv[0] in PRIVATE else [])
    try:
        step.main(args)
    except (step.Stop, KeyboardInterrupt, EOFError) as e:
        sys.exit(str(e) or "Stopped. Nothing is repeated by itself.")


if __name__ == "__main__":
    main(sys.argv[1:])

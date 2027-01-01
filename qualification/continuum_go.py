"""Continuum Setup in one command, for a-Shell:  python3 continuum_go.py STEP

Downloads one pinned commit of the Continuum repository and checks its SHA-256 against the value written below, every
run. The first run builds a Setup folder from it with materialize.py (which checks every BariStore file it fetches);
every later run checks that folder again, file by file, against the download and BariStore's pinned digests, and stops
if anything differs. The new release's three files are checked against their pinned SHA-256 every run, too. It changes
nothing by itself: every question the step asks, it still asks.

Steps (the update of Continuum, on a disposable branch):
  update     sequence 1 to 2: signs in once through the private server, shows the plan, asks "Go on?"
  continue   after a stop: Setup looks first. Before anything was sent to the iPhone it uses the same checked release;
             after, it only looks at the iPhone. Send the output of a stop before running anything else.
  cancel     ends an update that can't go on (it asks first)
Before `update`: Continuum-release-2.zip in a-Shell's top folder (it is checked and unpacked here), and the installed
version's folder `release` (keys.json, release.json, Continuum.ipa) next to it."""

import hashlib
import io
import json
import os
import stat
import sys
import tarfile
import urllib.request
import zipfile

sys.dont_write_bytecode = True                # Nothing cached next to the checked files.

COMMIT = "94cf63a3eb217ff4a9a34443f48449e55791233f"
SHA256 = "050c8a3f3c20e2d47b249e32393fc589e2bcf82b9dbe7a92f5ea7dd93ade8ae9"
URL = "https://codeload.github.com/perezreynaldo1226-afk/continuum/tar.gz/" + COMMIT
RELEASE_ZIP = ("Continuum-release-2.zip", 34086978, "e24dbd1d665422a76dbc99f65d3b928eb461e53a19d1cfeec89f1426873b8992")
RELEASE_FILES = {"keys.json": (464, "87af3d70be22eb105ebc336f4e266c443d962287730597f1716faa483d4b338b"),
                 "release.json": (1381, "a94fd7b14e28397fd6e287c6ffc0a6a46b2b86df10f8d3fa792332f669cc04b2"),
                 "Continuum.ipa": (34084815, "b7bac27dda2ee4b307d6475d1995c0cc479a03015ee2bdbadd16c0efbc4a2d03")}
NEW, PREVIOUS = "release-2", "release"
STEPS = ("update", "continue", "cancel")
INSTALLER = "qualification/phase4_installer/"
SENT = "Something went wrong (%s). Nothing is repeated by itself. Send this output before running anything else."


class Refused(SystemExit):
    pass


def documents():
    d = os.path.join(os.path.expanduser("~"), "Documents")
    return d if os.path.isdir(d) else os.getcwd()


def download():
    with urllib.request.urlopen(URL, timeout=120) as r:
        return r.read(64 << 20)


def source():
    """{path inside the commit: bytes}, plain files only, from the pinned download."""
    data = download()
    found = hashlib.sha256(data).hexdigest()
    if found != SHA256:
        raise Refused("The download is not the pinned one (%s…). Nothing was run." % found[:12])
    top, files = "continuum-" + COMMIT, {}
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as t:
        for m in t.getmembers():
            parts = m.name.split("/")
            if parts[0] != top or m.name.startswith("/") or ".." in parts or not (m.isfile() or m.isdir()):
                raise Refused("The download has an entry that isn't a plain file or folder (%s). Nothing was run." % m.name)
            if m.isfile():
                files["/".join(parts[1:])] = t.extractfile(m).read()
    return files


def plain_file(path):
    try:
        return stat.S_ISREG(os.lstat(path).st_mode)
    except OSError:
        return False


def plain_folder(path):
    try:
        return stat.S_ISDIR(os.lstat(path).st_mode)
    except OSError:
        return False


def walk(folder):
    """{relative path: absolute path} of every file under `folder`; None if any entry is a link or not a plain file or folder."""
    found = {}
    for root, dirs, names in os.walk(folder):
        for d in dirs:
            if not plain_folder(os.path.join(root, d)):
                return None
        for n in names:
            p = os.path.join(root, n)
            if not plain_file(p):
                return None
            found[os.path.relpath(p, folder).replace(os.sep, "/")] = p
    return found


def expected_setup(files):
    """{relative path: sha256} of exactly what materialize.py puts together from this commit."""
    lock = json.loads(files[INSTALLER + "baristore.json"])
    wanted = {("BariStore-LICENSE" if n == "LICENSE" else n): d for n, d in lock["files"].items()}
    for name, data in files.items():
        if name.startswith(INSTALLER + "continuum_setup/") and "/__pycache__/" not in name and not name.endswith("/REVISION"):
            wanted[name[len(INSTALLER):]] = hashlib.sha256(data).hexdigest()
    wanted["continuum_setup/REVISION"] = hashlib.sha256((COMMIT + "\n").encode()).hexdigest()
    return wanted


def same_setup(setup, files):
    found = walk(setup) if plain_folder(setup) else None
    wanted = expected_setup(files)
    if found is None or set(found) != set(wanted):
        return False
    for name, path in found.items():
        with open(path, "rb") as f:
            if hashlib.sha256(f.read()).hexdigest() != wanted[name]:
                return False
    return True


def build(where, setup, files):
    """A fresh Setup folder from the checked download; afterwards it is checked like a cached one."""
    top = os.path.join(where, "source")
    if os.path.lexists(top):
        raise Refused("An unfinished folder is in the way: %s. Delete it in Files, then run this again." % top)
    for name, data in files.items():
        if name.startswith(INSTALLER):
            path = os.path.join(top, "continuum-" + COMMIT, name)
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "wb") as f:
                f.write(data)
    sys.path.insert(0, os.path.join(top, "continuum-" + COMMIT, INSTALLER))
    try:
        import materialize
        materialize.materialize(__import__("pathlib").Path(setup))
    finally:
        sys.path.pop(0)
        sys.modules.pop("materialize", None)


def same_release(folder):
    found = walk(folder) if plain_folder(folder) else None
    if found is None or set(found) != set(RELEASE_FILES):
        return False
    for name, (size, sha) in RELEASE_FILES.items():
        with open(found[name], "rb") as f:
            data = f.read(size + 1)
        if len(data) != size or hashlib.sha256(data).hexdigest() != sha:
            return False
    return True


def release(home, unpack):
    """The new release's folder, its three pinned files checked now. Unpacked from the pinned zip only when it isn't there
    at all and `unpack`; a folder that is there and isn't exactly them stops everything."""
    folder = os.path.join(home, NEW)
    if os.path.lexists(folder):
        if not same_release(folder):
            raise Refused("The folder %s isn't exactly the pinned release. Nothing was run. Send this line." % NEW)
        return folder
    if not unpack:
        return None
    name, size, sha = RELEASE_ZIP
    path = os.path.join(home, name)
    if not plain_file(path):
        raise Refused("%s isn't in a-Shell's top folder. Save it there in Files first. Nothing was run." % name)
    with open(path, "rb") as f:
        data = f.read(size + 1)
    if len(data) != size or hashlib.sha256(data).hexdigest() != sha:
        raise Refused("%s is not the pinned one. Nothing was run." % name)
    with zipfile.ZipFile(io.BytesIO(data)) as z:
        if sorted(z.namelist()) != sorted(RELEASE_FILES):
            raise Refused("%s has other files than expected. Nothing was run." % name)
        os.makedirs(folder)
        for f in RELEASE_FILES:
            with open(os.path.join(folder, f), "wb") as out:
                out.write(z.read(f))
    if not same_release(folder):
        raise Refused("The unpacked release isn't the pinned one. Nothing was run. Send this line.")
    print("Release checked (SHA-256 %s…) and unpacked into %s." % (sha[:12], NEW), flush=True)
    return folder


def previous(home):
    folder = os.path.join(home, PREVIOUS)
    if not (plain_folder(folder) and all(plain_file(os.path.join(folder, f)) for f in ("release.json", "Continuum.ipa"))):
        raise Refused("The installed version's folder `%s` (with release.json and Continuum.ipa) isn't in a-Shell's top folder. "
                      "Nothing was run." % PREVIOUS)
    return folder


def words(step, home):
    """What Setup is asked. An update and a continuation get the checked release and the installed one; a continuation
    without the new release folder gets neither, so that Setup can only look at the iPhone (it can't send without them)."""
    said = [step]
    if step in ("update", "continue"):
        new = release(home, unpack=step == "update")
        if new is not None:
            said += ["--release", new, "--previous", previous(home)]
    return said + ["--anisette=private"]


def main(argv):
    if len(argv) != 1 or argv[0] not in STEPS:
        raise Refused(__doc__)
    home = documents()
    said = words(argv[0], home)
    files = source()
    print("Checked the download (SHA-256 %s…)." % SHA256[:12], flush=True)
    setup = os.path.join(home, ".continuum-go", COMMIT[:12], "setup")
    if not os.path.lexists(setup):
        print("Putting Setup together…", flush=True)
        build(os.path.dirname(setup), setup, files)
    if not same_setup(setup, files):
        raise Refused("The Setup folder isn't exactly the pinned one: %s. Delete it in Files, then run this again. "
                      "Nothing was run." % setup)
    os.chdir(setup)
    sys.path.insert(0, setup)
    import importlib
    step = importlib.import_module("continuum_setup.__main__")
    try:
        step.main(said)
    except (step.Stop, KeyboardInterrupt, EOFError) as e:
        raise Refused(str(e) or "Stopped. Send this output before running anything else.")
    except Exception as e:
        # Like Setup itself: no details that could hold something private.
        raise Refused(SENT % type(e).__name__)


if __name__ == "__main__":
    main(sys.argv[1:])

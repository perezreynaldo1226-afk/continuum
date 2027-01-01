"""continuum_go.py, offline: a stand-in commit (its own materialize.py and a Setup that only writes down what it was asked)
and a stand-in release. What is checked every run, what stops it, and what Setup is asked."""

import hashlib
import importlib
import io
import json
import os
import pathlib
import sys
import tarfile
import tempfile
import unittest
import zipfile

sys.dont_write_bytecode = True
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import continuum_go as go

COMMIT = "c" * 40
INSTALLER = "qualification/phase4_installer/"
BARISTORE = b"# stand-in BariStore\n"
LOCK = {"files": {"baristore/__init__.py": hashlib.sha256(BARISTORE).hexdigest()}, "testFiles": {}}
MATERIALIZE = b'''import json, pathlib, shutil
HERE = pathlib.Path(__file__).resolve().parent
def materialize(target):
    target.mkdir(parents=True)
    (target / "baristore").mkdir()
    (target / "baristore/__init__.py").write_bytes(%r)
    shutil.copytree(HERE / "continuum_setup", target / "continuum_setup")
    (target / "continuum_setup/REVISION").write_text("%s\\n")
''' % (BARISTORE, COMMIT.encode())
SETUP = {"continuum_setup/__init__.py": b"class Stop(Exception):\n    pass\n",
         "continuum_setup/__main__.py": b"import json, os\nfrom . import Stop\n"
                                        b"def main(words):\n    open(os.environ['GO_SAID'], 'w').write(json.dumps(words))\n"
                                        b"    if os.environ.get('GO_STOP'):\n        raise Stop('stopped here')\n"}
RELEASE = {"keys.json": b"keys", "release.json": b"release", "Continuum.ipa": b"package" * 100}


def tarball():
    out = io.BytesIO()
    with tarfile.open(fileobj=out, mode="w:gz") as t:
        files = {INSTALLER + "materialize.py": MATERIALIZE, INSTALLER + "baristore.json": json.dumps(LOCK).encode(),
                 "README.md": b"readme", **{INSTALLER + k: v for k, v in SETUP.items()}}
        for name, data in files.items():
            info = tarfile.TarInfo("continuum-%s/%s" % (COMMIT, name))
            info.size = len(data)
            t.addfile(info, io.BytesIO(data))
    return out.getvalue()


def release_zip():
    out = io.BytesIO()
    with zipfile.ZipFile(out, "w") as z:
        for name, data in RELEASE.items():
            z.writestr(name, data)
    return out.getvalue()


class Go(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = os.path.join(self.tmp.name, "Documents")
        os.makedirs(self.home)
        data, archive = tarball(), release_zip()
        kept = {k: getattr(go, k) for k in ("COMMIT", "SHA256", "download", "RELEASE_ZIP", "RELEASE_FILES", "documents")}
        self.addCleanup(lambda: [setattr(go, k, v) for k, v in kept.items()])
        go.COMMIT, go.SHA256, go.download = COMMIT, hashlib.sha256(data).hexdigest(), lambda: self.served
        self.served = data
        go.RELEASE_ZIP = ("Continuum-release-2.zip", len(archive), hashlib.sha256(archive).hexdigest())
        go.RELEASE_FILES = {n: (len(d), hashlib.sha256(d).hexdigest()) for n, d in RELEASE.items()}
        go.documents = lambda: self.home
        self.archive = archive
        self.said_file = os.path.join(self.tmp.name, "said.json")
        os.environ["GO_SAID"] = self.said_file
        os.environ.pop("GO_STOP", None)
        cwd, path = os.getcwd(), list(sys.path)
        self.addCleanup(lambda: (os.chdir(cwd), sys.path.__setitem__(slice(None), path),
                                 [sys.modules.pop(m) for m in list(sys.modules) if m.split(".")[0] == "continuum_setup"]))
        self.addCleanup(self.tmp.cleanup)

    # Helpers.
    def place(self, previous=True, archive=True):
        if archive:
            with open(os.path.join(self.home, "Continuum-release-2.zip"), "wb") as f:
                f.write(self.archive)
        if previous:
            os.makedirs(os.path.join(self.home, "release"))
            for n in ("keys.json", "release.json", "Continuum.ipa"):
                with open(os.path.join(self.home, "release", n), "wb") as f:
                    f.write(b"old " + n.encode())

    def run_step(self, step):
        if os.path.exists(self.said_file):
            os.remove(self.said_file)
        for m in [m for m in sys.modules if m.split(".")[0] == "continuum_setup"]:
            sys.modules.pop(m)
        go.main([step])
        return json.load(open(self.said_file))

    def refused(self, words, step):
        if os.path.exists(self.said_file):
            os.remove(self.said_file)
        with self.assertRaises(go.Refused) as e:
            self.run_step(step)
        self.assertIn(words, str(e.exception))
        self.assertFalse(os.path.exists(self.said_file), "Setup was run")

    def setup_folder(self):
        return os.path.join(self.home, ".continuum-go", COMMIT[:12], "setup")

    def new(self, name=""):
        return os.path.join(self.home, "release-2", name)

    # The update, and a fresh start.
    def test_update_gets_the_checked_release_and_the_installed_one(self):
        self.place()
        said = self.run_step("update")
        self.assertEqual(said, ["update", "--release", self.new().rstrip("/"), "--previous", os.path.join(self.home, "release"),
                                "--anisette=private"])
        self.assertEqual({n: open(self.new(n), "rb").read() for n in RELEASE}, RELEASE)
        self.assertFalse([p for p in pathlib.Path(self.setup_folder()).rglob("__pycache__")])

    def test_a_second_run_uses_both_cached_folders_once_checked(self):
        self.place()
        self.run_step("update")
        os.remove(os.path.join(self.home, "Continuum-release-2.zip"))       # Not needed again: the folder is checked.
        self.assertEqual(self.run_step("update")[2], self.new().rstrip("/"))

    def test_a_download_that_is_not_the_pinned_one(self):
        self.place()
        self.served = self.served + b"x"
        self.refused("not the pinned one", "update")

    def test_a_zip_that_is_not_the_pinned_one(self):
        self.place()
        with open(os.path.join(self.home, "Continuum-release-2.zip"), "ab") as f:
            f.write(b"x")
        self.refused("is not the pinned one", "update")
        self.assertFalse(os.path.lexists(self.new()))

    def test_no_installed_version_folder(self):
        self.place(previous=False)
        self.refused("installed version's folder", "update")

    # A cached release that was changed.
    def test_a_changed_cached_release_stops_every_step_that_uses_it(self):
        for change in ("byte", "extra", "missing", "link", "folder link"):
            with self.subTest(change):
                self.tearDown_folder()
                self.place()
                self.run_step("update")
                if change == "byte":
                    with open(self.new("Continuum.ipa"), "r+b") as f:
                        f.write(b"P")
                elif change == "extra":
                    open(self.new("other"), "wb").close()
                elif change == "missing":
                    os.remove(self.new("keys.json"))
                elif change == "link":
                    os.rename(self.new("keys.json"), os.path.join(self.home, "keys.json"))
                    os.symlink(os.path.join(self.home, "keys.json"), self.new("keys.json"))
                else:
                    os.rename(self.new(), os.path.join(self.home, "elsewhere"))
                    os.symlink(os.path.join(self.home, "elsewhere"), self.new().rstrip("/"))
                for step in ("update", "continue"):
                    self.refused("isn't exactly the pinned release", step)

    def tearDown_folder(self):
        for name in os.listdir(self.home):
            p = os.path.join(self.home, name)
            if os.path.islink(p) or os.path.isfile(p):
                os.remove(p)
            else:
                import shutil
                shutil.rmtree(p)

    # A cached Setup folder that was changed.
    def test_a_changed_setup_folder_stops_before_setup_runs(self):
        for change in ("byte", "extra", "missing", "revision", "baristore", "cache", "link"):
            with self.subTest(change):
                self.tearDown_folder()
                self.place()
                self.run_step("update")
                s = self.setup_folder()
                if change == "byte":
                    with open(os.path.join(s, "continuum_setup/__main__.py"), "ab") as f:
                        f.write(b"\n# changed\n")
                elif change == "extra":
                    open(os.path.join(s, "continuum_setup/extra.py"), "wb").close()
                elif change == "missing":
                    os.remove(os.path.join(s, "continuum_setup/__init__.py"))
                elif change == "revision":
                    open(os.path.join(s, "continuum_setup/REVISION"), "w").write("d" * 40 + "\n")
                elif change == "baristore":
                    open(os.path.join(s, "baristore/__init__.py"), "ab").write(b"x")
                elif change == "cache":
                    os.makedirs(os.path.join(s, "continuum_setup/__pycache__"))
                    open(os.path.join(s, "continuum_setup/__pycache__/__main__.cpython-313.pyc"), "wb").close()
                else:
                    os.rename(os.path.join(s, "baristore/__init__.py"), os.path.join(self.home, "b.py"))
                    os.symlink(os.path.join(self.home, "b.py"), os.path.join(s, "baristore/__init__.py"))
                self.refused("isn't exactly the pinned one", "update")

    # Continuing.
    def test_continue_before_anything_was_sent_gets_the_same_checked_release(self):
        self.place()
        self.run_step("update")
        said = self.run_step("continue")
        self.assertEqual(said, ["continue", "--release", self.new().rstrip("/"), "--previous", os.path.join(self.home, "release"),
                                "--anisette=private"])

    def test_continue_without_the_release_folder_only_looks(self):
        self.place(archive=True)
        self.assertEqual(self.run_step("continue"), ["continue", "--anisette=private"])   # The zip isn't unpacked for it.
        self.assertFalse(os.path.lexists(self.new()))

    def test_cancel_gets_no_release(self):
        self.place()
        self.run_step("update")
        self.assertEqual(self.run_step("cancel"), ["cancel", "--anisette=private"])

    def test_a_stop_says_to_send_it_not_to_go_on(self):
        self.place()
        os.environ["GO_STOP"] = "1"
        with self.assertRaises(go.Refused) as e:
            self.run_step("update")
        self.assertEqual(str(e.exception), "stopped here")
        self.assertNotIn("continue", go.SENT)
        self.assertIn("Send this output", go.SENT)

    def test_only_the_three_steps(self):
        for words in ([], ["check"], ["install-a"], ["update", "x"]):
            with self.assertRaises(go.Refused):
                go.main(words)


if __name__ == "__main__":
    unittest.main()

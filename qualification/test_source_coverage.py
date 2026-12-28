"""Tests for the reviewed new-file rules, using disposable local repositories."""
import contextlib
import io
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from prepare_review import check_applied, replay, reviewed, touched
from verify_baseline import absent_paths, blob_hash, check_absent, check_repo

NEW = "Views/New.swift"

class SourceCoverageTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.temp = pathlib.Path(temp.name).resolve()
        self.repo, self.spec = self.source("host")

    def git(self, root, *args):
        return subprocess.check_output(["git", "-C", str(root), "-c", "user.name=Test",
            "-c", "user.email=test@example.invalid", "-c", "core.excludesFile=/dev/null", *args], text=True).strip()

    def source(self, name):
        root = self.temp / name
        (root / "Views").mkdir(parents=True)
        (root / "Views/Old.swift").write_text("one\ntwo\n")
        (root / ".gitignore").write_text("*.tmp\n")
        (root / "Link").symlink_to("Views")
        self.git(root, "init", "-q")
        self.git(root, "add", ".")
        self.git(root, "commit", "-qm", "fixture")
        return root, {"repo": name, "commit": self.git(root, "rev-parse", "HEAD"), "gitlinks": {},
                      "files": {"Views/Old.swift": blob_hash(b"one\ntwo\n")}, "absent_files": [NEW]}

    def patch(self, name, text):
        path = self.temp / name
        path.write_text(text)
        return str(path)

    def create(self, path=NEW, text="new", mode="100644"):
        return (f"diff --git a/{path} b/{path}\nnew file mode {mode}\n--- /dev/null\n+++ b/{path}\n"
                f"@@ -0,0 +1 @@\n+{text}\n" + ("\\ No newline at end of file\n" if mode == "120000" else ""))

    def edit(self, path=NEW, old="new", new="newer"):
        return f"diff --git a/{path} b/{path}\n--- a/{path}\n+++ b/{path}\n@@ -1 +1 @@\n-{old}\n+{new}\n"

    def replay(self, *texts, spec=None, **options):
        patches = [self.patch(f"{i}.patch", text) for i, text in enumerate(texts)]
        with contextlib.redirect_stdout(io.StringIO()):
            return replay(self.repo, spec or self.spec, patches, **options)

    def rejects(self, message, spec=None):
        errors = check_repo(self.repo, spec or self.spec)
        self.assertTrue(any(message in e for e in errors), errors)

    def test_new_file(self):
        self.assertEqual(check_repo(self.repo, self.spec), [])
        result = self.replay(self.create(), self.edit(), self.edit("Views/Old.swift", "one", "uno").replace(
            "@@ -1 +1 @@\n-one\n+uno\n", "@@ -1,2 +1,2 @@\n-one\n+uno\n two\n"))
        self.assertEqual(set(result), {NEW, "Views/Old.swift"})
        self.assertFalse((self.repo / NEW).exists(), "replay must not touch the source")

    def test_working_folder(self):
        self.addCleanup(os.chdir, os.getcwd())
        os.chdir(self.repo / "Views")
        self.assertEqual(touched([self.patch("0.patch", self.create("Other/New.swift"))]), ["Other/New.swift"])

    def test_optional(self):
        del self.spec["absent_files"]
        self.assertEqual(absent_paths(self.spec), set())
        self.assertEqual(check_repo(self.repo, self.spec), [])
        with self.assertRaisesRegex(RuntimeError, "separate baseline review"):
            self.replay(self.create())

    def test_undeclared(self):
        with self.assertRaisesRegex(RuntimeError, "separate baseline review"):
            self.replay(self.create("Views/Other.swift"))

    def test_existing_path(self):
        # Present in the pinned tree although nobody listed it as a file.
        self.rejects("exists in the pinned tree", {**self.spec, "files": {}, "absent_files": ["Views/Old.swift"]})
        self.rejects("exists in the pinned tree", {**self.spec, "absent_files": ["Views"]})
        self.rejects("exists in the pinned tree", {**self.spec, "files": {}, "absent_files": ["views/OLD.swift"]})
        with self.assertRaisesRegex(RuntimeError, "absence not proven"):
            self.replay(self.create(".gitignore"), spec={**self.spec, "absent_files": [".gitignore"]})
        with self.assertRaises(subprocess.CalledProcessError), contextlib.redirect_stderr(io.StringIO()):
            self.replay(self.create("Views/Old.swift"))

    def test_existing_on_disk(self):
        for path in [NEW, "Views/hidden.tmp"]:
            spec = {**self.spec, "absent_files": [path]}
            (self.repo / path).symlink_to("nowhere")
            self.rejects("exists in the checkout", spec)
            (self.repo / path).unlink()

    def test_other_spellings_on_disk(self):
        # Hidden from git status by a local exclude, as an ignored file would be.
        with (self.repo / ".git/info/exclude").open("a") as handle:
            handle.write("NEW.swift\nExtra\ncafe*\n")
        for made, declared in [("Views/NEW.swift", NEW), ("Views/cafe\u0301.swift", "Views/caf\u00e9.swift"),
                               ("Extra/keep", "extra/New.swift"), ("cafe\u0301/keep", "caf\u00e9/New.swift")]:
            path = self.repo / made
            path.parent.mkdir(exist_ok=True)
            path.write_text("x")
            with self.subTest(made=made):
                self.assertTrue(check_absent(self.repo, {**self.spec, "absent_files": [declared]}))
            path.unlink()
            if path.parent.name != "Views":
                path.parent.rmdir()
        self.assertEqual(check_absent(self.repo, self.spec), [])

    def test_conflicting_new_parents(self):
        for paths in [["Extra/a", "extra/b"], ["Extra/a", "Extra/Sub/b", "Extra/sub/c"], ["caf\u00e9/a", "cafe\u0301/b"]]:
            with self.subTest(paths=paths), self.assertRaisesRegex(ValueError, "spelled differently"):
                absent_paths({**self.spec, "absent_files": paths})
        absent_paths({**self.spec, "absent_files": ["Extra/a", "Extra/b", "Views/Sub/c"]})

    def test_ignored_files(self):
        expected = self.replay(self.create())
        for where in ["Views/Stray.tmp", "Views/NEW.swift", "Build/Stray.swift"]:
            with self.subTest(where=where):
                with (self.repo / ".git/info/exclude").open("a") as handle:
                    handle.write(where + "\n")
                path = self.repo / where
                path.parent.mkdir(exist_ok=True)
                path.write_text("unreviewed")
                self.rejects("unexpected files")
                path.unlink()
                self.git(self.repo, "apply", str(self.temp / "0.patch"))
                check_applied(self.repo, self.spec, expected)
                (self.repo / "Views/Stray.tmp").write_text("unreviewed")
                with self.assertRaisesRegex(RuntimeError, "new files differ"):
                    check_applied(self.repo, self.spec, expected)
                (self.repo / "Views/Stray.tmp").unlink()
                (self.repo / NEW).unlink()

    def test_submodule_files(self):
        child, _ = self.source("child")
        self.git(self.repo, "-c", "protocol.file.allow=always", "submodule", "add", "-q", str(child), "Module")
        self.git(self.repo, "commit", "-qm", "module")
        spec = {**self.spec, "commit": self.git(self.repo, "rev-parse", "HEAD"),
                "gitlinks": {"Module": self.git(child, "rev-parse", "HEAD")}}
        self.assertEqual(check_repo(self.repo, spec), [])
        expected = {}
        check_applied(self.repo, spec, expected)
        (self.repo / "Module/Views/Stray.tmp").write_text("unreviewed")
        self.rejects("unexpected files", spec)
        with self.assertRaisesRegex(RuntimeError, "new files differ"):
            check_applied(self.repo, spec, expected)

    def test_parents(self):
        for path, message in [("Link/New.swift", "not a directory in the pinned tree"),
                              (".gitignore/New.swift", "not a directory in the pinned tree"),
                              ("views/New.swift", "only by spelling")]:
            # No listed files, so only the pinned tree can object.
            self.rejects(message, {**self.spec, "files": {}, "absent_files": [path]})
        (self.repo / "Extra.tmp").symlink_to("Views")
        self.rejects("not a directory in the checkout", {**self.spec, "absent_files": ["Extra.tmp/New.swift"]})

    def test_unsafe_declarations(self):
        for paths in [["../x"], ["/x"], ["a/../b"], ["a//b"], ["./a"], ["a/"], [""], [".git/config"], ["a/.GIT/x"],
                      ["a\\b"], ["a\nb"], [1], "text", None, [NEW, NEW], [NEW, NEW.lower()],
                      ["Views/Old.swift"], ["Views/Old.swift/x"], ["a", "a/b"]]:
            with self.subTest(paths=paths), self.assertRaises(ValueError):
                absent_paths({**self.spec, "absent_files": paths})
            self.assertTrue(check_repo(self.repo, {**self.spec, "absent_files": paths}))

    def test_unsafe_patch(self):
        for path in ["../x", ".git/config"]:
            with self.subTest(path=path), self.assertRaisesRegex(ValueError, "unsafe patch path"):
                touched([self.patch("bad.patch", self.create(path))])

    def test_result_must_be_a_plain_file(self):
        gone = f"diff --git a/{NEW} b/{NEW}\ndeleted file mode 100644\n--- a/{NEW}\n+++ /dev/null\n@@ -1 +0,0 @@\n-new\n"
        for texts, message in [((self.create(), gone), "missing"),
                               ((self.create(text="Old.swift", mode="120000"),), "not a regular file"),
                               ((self.create(mode="100755"),), "executable")]:
            with self.subTest(message=message), self.assertRaisesRegex(RuntimeError, message):
                self.replay(*texts)

    def test_new_file_whitespace(self):
        with self.assertRaises(subprocess.CalledProcessError):
            self.replay(self.create(text="trailing "))

    def test_fixture_cannot_prove_absence(self):
        with self.assertRaisesRegex(RuntimeError, "complete pinned checkout"):
            self.replay(self.create(), fixture=True)

    def test_applied_checkout(self):
        expected = self.replay(self.create())
        with self.assertRaisesRegex(RuntimeError, "new files differ"):
            check_applied(self.repo, self.spec, expected)
        self.git(self.repo, "apply", str(self.temp / "0.patch"))
        check_applied(self.repo, self.spec, expected)
        (self.repo / "Stray.swift").write_text("x")
        with self.assertRaisesRegex(RuntimeError, "new files differ"):
            check_applied(self.repo, self.spec, expected)
        (self.repo / "Stray.swift").unlink()
        (self.repo / NEW).write_text("changed\n")
        with self.assertRaisesRegex(RuntimeError, "unexpected bytes"):
            check_applied(self.repo, self.spec, expected)
        self.git(self.repo, "checkout", "-q", ".")
        (self.repo / "Views/Old.swift").write_text("changed\n")
        with self.assertRaisesRegex(RuntimeError, "modified tracked files differ"):
            check_applied(self.repo, self.spec, expected)

    def test_commands(self):
        """The real commands, end to end, on two disposable repositories."""
        other, other_spec = self.source("store")
        tools, here = self.temp / "tools", pathlib.Path(__file__).resolve().parent
        tools.mkdir()
        for name in ["verify_baseline.py", "prepare_review.py", "rebuild_candidate_manifest.py"]:
            shutil.copy(here / name, tools)
        write = lambda name, value: (tools / name).write_text(value if isinstance(value, str) else json.dumps(value))
        write("a.patch", self.create())
        write("b.patch", self.create(text="other"))
        write("patch_order.json", {"livecontainer": ["a.patch"], "sidestore": ["b.patch"]})
        baseline = lambda first: write("baseline.json", {"repositories": [first, other_spec]})
        def run(script, *options):
            return subprocess.run([sys.executable, str(tools / script), "--livecontainer", str(self.repo), "--sidestore", str(other), *options],
                                  capture_output=True, text=True, env={**os.environ, "PYTHONDONTWRITEBYTECODE": "1"})
        baseline({k: v for k, v in self.spec.items() if k != "absent_files"})
        self.assertIn("separate baseline review", run("rebuild_candidate_manifest.py", "--write").stderr)
        self.assertFalse((tools / "patched_blob_manifest.json").exists())
        baseline(self.spec)
        self.assertEqual(run("rebuild_candidate_manifest.py", "--write").returncode, 0)
        manifest = json.loads((tools / "patched_blob_manifest.json").read_text())
        self.assertEqual(run("rebuild_candidate_manifest.py").returncode, 0)
        write("patched_blob_manifest.json", {**manifest, "livecontainer": {NEW: "0" * 64}})
        self.assertIn("differ from reviewed manifest", run("prepare_review.py", "--apply").stderr)
        self.assertFalse((self.repo / NEW).exists(), "nothing is applied before every check passes")
        write("patched_blob_manifest.json", manifest)
        done = run("prepare_review.py", "--apply")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual((self.repo / NEW).read_text(), "new\n")
        self.assertIn("baseline failed", run("prepare_review.py").stderr)

    def test_repository_baseline(self):
        here = pathlib.Path(__file__).resolve().parent
        order = json.loads((here / "patch_order.json").read_text())
        manifest = json.loads((here / "patched_blob_manifest.json").read_text())
        for key, spec in zip(("livecontainer", "sidestore"), json.loads((here / "baseline.json").read_text())["repositories"]):
            files = touched(order[key])
            reviewed(files, spec)
            self.assertEqual(files, sorted(manifest[key]))

if __name__ == "__main__":
    unittest.main()

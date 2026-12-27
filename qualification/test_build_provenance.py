import json
import os
import shutil
from pathlib import Path
import subprocess
import tempfile
import unittest
from build_provenance import (LOCKS, git_blob, verify_lock, verify_checkouts, pin_map, package_pins,
                              verify_artifacts, verify_project_lock)

class TestProvenance(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.checkouts = self.root / "checkouts"
        self.checkouts.mkdir()
        self.pkg = self.checkouts / "ExamplePkg"
        self.pkg.mkdir()
        self.git("init", "-q")
        (self.pkg / "code").write_text("reviewed")
        self.git("add", "code")
        self.git("-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-qm", "fixture")
        self.pin = {"identity": "examplepkg", "kind": "remoteSourceControl", "location": "https://example.invalid/examplepkg", "state": {"revision": self.git("rev-parse", "HEAD")}}
        self.pins = pin_map([self.pin])
        self.lock = self.root / "Package.resolved"
        self.lock.write_text(json.dumps({"pins": [self.pin]}))
        self.sha = git_blob(self.lock.read_bytes())

    def git(self, *args):
        return subprocess.check_output(["git","-C",str(self.pkg),*args],text=True).strip()

    def test_exact(self):
        self.assertEqual(verify_lock(self.lock,self.sha,[self.pin]),self.pins)
        self.assertEqual(verify_checkouts(self.checkouts,self.pins),{"examplepkg":self.pin["state"]["revision"]})

    def test_changed_lock(self):
        self.lock.write_text(self.lock.read_text()+"\n")
        with self.assertRaises(ValueError):
            verify_lock(self.lock,self.sha,[self.pin])

    def test_inconsistent_manifest(self):
        with self.assertRaises(ValueError):
            verify_lock(self.lock,self.sha,[])

    def test_duplicate_pin(self):
        with self.assertRaises(ValueError):
            pin_map([self.pin,self.pin])

    def test_missing_package(self):
        self.pkg.rename(self.root/"moved")
        with self.assertRaises(ValueError):
            verify_checkouts(self.checkouts,self.pins)

    def test_extra_package(self):
        (self.checkouts/"other").mkdir()
        with self.assertRaises(ValueError):
            verify_checkouts(self.checkouts,self.pins)

    def test_revision_mismatch(self):
        self.git("-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "--allow-empty", "-qm", "other")
        with self.assertRaises(ValueError):
            verify_checkouts(self.checkouts,self.pins)

    def test_dirty_package(self):
        (self.pkg/"code").write_text("changed")
        with self.assertRaises(ValueError):
            verify_checkouts(self.checkouts,self.pins)

    def test_untracked_file(self):
        (self.pkg/"added.swift").write_text("unreviewed")
        with self.assertRaises(ValueError):
            verify_checkouts(self.checkouts,self.pins)

    def test_ignored_file(self):
        (self.pkg/".git/info").mkdir(exist_ok=True)
        (self.pkg/".git/info/exclude").write_text("hidden.swift\n")
        (self.pkg/"hidden.swift").write_text("unreviewed")
        with self.assertRaises(ValueError):
            verify_checkouts(self.checkouts,self.pins)

    def test_lock_hashes_come_from_baseline(self):
        baseline = json.loads(Path(__file__).with_name("baseline.json").read_text())
        for index, rel in LOCKS.values():
            self.assertRegex(baseline["repositories"][index]["files"][rel], "^[0-9a-f]{40}$")
        host = dict(self.pin, identity="swift-asn1")
        lock = self.root / LOCKS["livecontainer"][1]
        lock.parent.mkdir(parents=True)
        lock.write_text(json.dumps({"pins": [host]}))
        spec = {"packagePins": [host], "repositories": [{"files": {LOCKS["livecontainer"][1]: git_blob(lock.read_bytes())}}]}
        verify_project_lock("livecontainer", self.root, spec)
        spec["repositories"][0]["files"][LOCKS["livecontainer"][1]] = "0" * 40
        with self.assertRaises(ValueError):
            verify_project_lock("livecontainer", self.root, spec)

    def artifact(self, manifest_sum="a"*64, state_sum="a"*64, kind="remote"):
        packages = self.root / "SourcePackages"
        framework = packages / "artifacts/pkg/Tool/Tool.xcframework"
        framework.mkdir(parents=True)
        (framework / "Tool").write_bytes(b"binary")
        url = "https://example.invalid/Tool.zip"
        (self.pkg / "Package.swift").write_text(
            '//.binaryTarget(name: "Tool", url: "' + url + '", checksum: "' + "b"*64 + '"),\n'
            '.binaryTarget(\n  name: "Tool",\n  url: "' + url + '",\n  checksum: "' + manifest_sum + '"\n),\n')
        self.state = packages / "workspace-state.json"
        self.state.write_text(json.dumps({"object": {"artifacts": [{
            "packageRef": {"identity": "pkg"}, "targetName": "Tool", "path": str(framework),
            "source": {"type": kind, "url": url, "checksum": state_sum}}]}}))
        return packages, framework

    def test_artifact(self):
        packages, framework = self.artifact()
        before = verify_artifacts(packages, [self.pkg])
        self.assertEqual(before["pkg/Tool"]["checksum"], "a"*64)
        (framework / "Tool").write_bytes(b"replaced")
        self.assertNotEqual(verify_artifacts(packages, [self.pkg]), before)

    def test_artifact_checksum_mismatch(self):
        packages, _ = self.artifact(state_sum="b"*64)
        with self.assertRaises(ValueError):
            verify_artifacts(packages, [self.pkg])

    def test_local_artifact(self):
        packages, _ = self.artifact(kind="local")
        with self.assertRaises(ValueError):
            verify_artifacts(packages, [self.pkg])

    def test_unrecorded_artifact(self):
        packages, _ = self.artifact()
        (packages / "artifacts/pkg/Other/Other.xcframework").mkdir(parents=True)
        with self.assertRaises(ValueError):
            verify_artifacts(packages, [self.pkg])

    def test_same_name_in_two_packages(self):
        packages, framework = self.artifact()
        state = json.loads(self.state.read_text())
        first = state["object"]["artifacts"][0]
        other = packages / "artifacts/other/Tool/Tool.xcframework"
        shutil.copytree(framework, other)
        second = dict(first, packageRef={"identity": "other"}, path=str(other))
        state["object"]["artifacts"] = [first, second]
        self.state.write_text(json.dumps(state))
        self.assertEqual(set(verify_artifacts(packages, [self.pkg])), {"pkg/Tool", "other/Tool"})
        for repeat in (first, dict(second, path=str(framework)), dict(first, path=str(other))):
            state["object"]["artifacts"] = [first, repeat]
            self.state.write_text(json.dumps(state))
            with self.assertRaisesRegex(ValueError, "duplicate binary artifact"):
                verify_artifacts(packages, [self.pkg])

    def test_artifact_outside_packages(self):
        packages, framework = self.artifact()
        moved = self.root / "moved"
        framework.rename(moved)
        os.symlink(moved, framework)
        with self.assertRaises(ValueError):
            verify_artifacts(packages, [self.pkg])

    def test_host_pin(self):
        host = dict(self.pin, identity="swift-asn1")
        baseline = {"packagePins":[self.pin,host]}
        self.assertEqual(package_pins("livecontainer",baseline),[host])
        self.assertEqual(package_pins("sidestore",baseline),[self.pin,host])

if __name__ == "__main__":
    unittest.main(verbosity=2)

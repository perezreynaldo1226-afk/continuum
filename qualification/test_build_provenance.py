import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from build_provenance import git_blob, verify_lock, verify_checkouts, pin_map, package_pins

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

    def test_host_pin(self):
        host = dict(self.pin, identity="swift-asn1")
        baseline = {"packagePins":[self.pin,host]}
        self.assertEqual(package_pins("livecontainer",baseline),[host])
        self.assertEqual(package_pins("sidestore",baseline),[self.pin,host])

if __name__ == "__main__":
    unittest.main(verbosity=2)

"""continuum_release.py against Continuum Setup's own checks (trust.py): what it signs is accepted, and a change to any of it is
refused. A pretend package; no real key leaves the temporary folder."""

import base64
import json
import os
import pathlib
import plistlib
import tempfile
import unittest
import zipfile
from unittest import mock

import continuum_release as r
from continuum_setup import trust
from baristore import crypto


def package(path, extra=()):
    with zipfile.ZipFile(path, "w") as z:
        z.writestr("Payload/Host.app/Info.plist", plistlib.dumps({"CFBundleIdentifier": "com.example.host", "CFBundleShortVersionString": "1.2",
                                                                    "CFBundleVersion": "7", "MinimumOSVersion": "17.0"}))
        z.writestr("Payload/Host.app/PlugIns/LiveProcess.appex/Info.plist", plistlib.dumps({"CFBundleIdentifier": "com.example.host.live"}))
        z.writestr("Payload/Host.app/Frameworks/X.framework/Info.plist", plistlib.dumps({"CFBundleIdentifier": "com.example.x"}))
        for name, ident in extra:
            z.writestr("Payload/Host.app/%s/Info.plist" % name, plistlib.dumps({"CFBundleIdentifier": ident}))


class Release(unittest.TestCase):
    def setUp(self):
        self.t = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.enterContext(mock.patch.object(r, "HOME", self.t / "keys"))
        self.line = r.keys(self.t)
        self.roots = {r.ROOT_ID: base64.b64decode(self.line.split('b64decode("')[1].split('")')[0])}
        self.ipa = self.t / "Continuum.ipa"
        package(self.ipa)

    def verified(self):
        keys = trust.verify_keys((self.t / "keys.json").read_bytes(), None, r.now(), crypto.ed25519_valid, self.roots)
        return keys, trust.verify_release((self.t / "release.json").read_bytes(), keys, r.now(), "27.3.1", crypto.ed25519_valid)

    def test_setup_accepts_both(self):
        r.release(self.ipa, 1, {"PlugIns/LiveProcess.appex": "liveProcess"}, self.t)
        keys, rel = self.verified()
        self.assertEqual(rel.manifest["artifact"]["size"], self.ipa.stat().st_size)
        self.assertEqual(trust.digest(self.ipa), (rel.manifest["artifact"]["size"], rel.manifest["artifact"]["sha256"]))
        self.assertEqual({b["path"]: b["role"] for b in rel.bundles}, {"": "host", "PlugIns/LiveProcess.appex": "liveProcess"})
        self.assertEqual(set(rel.manifest["sources"]), {"LiveContainer/LiveContainer", "LiveContainer/SideStore"})
        self.assertEqual(oct(os.stat(self.t / "keys" / "root.key").st_mode & 0o777), "0o600")
        self.assertNotIn(open(self.t / "keys" / "root.key", "rb").read().hex(), self.line)

    def test_keys_kept(self):
        before = (self.t / "keys" / "root.key").read_bytes()
        self.assertEqual(r.keys(self.t), self.line)
        self.assertEqual((self.t / "keys" / "root.key").read_bytes(), before)

    def test_changes_refused(self):
        r.release(self.ipa, 1, {"PlugIns/LiveProcess.appex": "liveProcess"}, self.t)
        good = (self.t / "release.json").read_bytes()
        outer = json.loads(good)
        inner = json.loads(base64.b64decode(outer["payload"]))
        inner["artifact"]["sha256"] = "0" * 64
        (self.t / "release.json").write_text(json.dumps(dict(outer, payload=base64.b64encode(json.dumps(inner).encode()).decode())))
        with self.assertRaisesRegex(trust.Refused, "wrong signature"):
            self.verified()
        (self.t / "release.json").write_bytes(good)
        with self.assertRaisesRegex(trust.Refused, "unknown key"):
            trust.verify_keys((self.t / "keys.json").read_bytes(), None, r.now(), crypto.ed25519_valid, {"other": b"k" * 32})

    def test_every_part_needs_a_role(self):
        package(self.ipa, [("PlugIns/Widget.appex", "com.example.host.widget")])
        with self.assertRaisesRegex(r.Stop, "no role"):
            r.release(self.ipa, 1, {"PlugIns/LiveProcess.appex": "liveProcess"}, self.t)
        with self.assertRaisesRegex(r.Stop, "once"):
            r.release(self.ipa, 1, {"PlugIns/LiveProcess.appex": "liveProcess", "PlugIns/Widget.appex": "liveProcess"}, self.t)


if __name__ == "__main__":
    unittest.main()

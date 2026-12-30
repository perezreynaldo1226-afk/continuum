"""release_tool.py with keys made here and thrown away: what it signs, Setup's own checks accept, and only that."""

import base64
import datetime
import os
import tempfile
import unittest

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import ed25519

import world as w
import release_tool as tool
from continuum_setup import Stop, files, trust


def day(offset):
    return (datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(days=offset)).isoformat()


def entry(key_id, key, channels=("beta",), start=-1, end=30):
    return {"id": key_id, "publicKey": base64.b64encode(tool.public(key)).decode(), "channels": list(channels),
            "validFrom": day(start), "validUntil": day(end)}


def listing(*keys, epoch=1, floor=0, expires=30):
    return {"epoch": epoch, "releaseFloor": floor, "expiresAt": day(expires), "keys": list(keys)}


class Tool(unittest.TestCase):
    def setUp(self):
        self.root, self.publisher, self.next = (ed25519.Ed25519PrivateKey.generate() for _ in range(3))
        self.dir = tempfile.mkdtemp()
        self.package = os.path.join(self.dir, "Continuum.ipa")
        w.make_package(self.package)
        self.now = files.now()

    def manifest(self, **changes):
        return w.manifest(self.package, **changes)

    def keys(self, *entries, **more):
        return tool.key_list(self.root, "owner-root", listing(*entries, **more), self.now)

    def release(self, keys, key=None, key_id="beta-1", **changes):
        m = self.manifest(**changes)
        return tool.release(key or self.publisher, key_id, keys, tool.public(self.root), "owner-root", m, self.package, self.now, m["minimumOS"])

    def accepted(self, keys, data, earlier=None, roots=None):
        listed = trust.verify_keys(keys, earlier, self.now, tool.valid, roots=roots or {"owner-root": tool.public(self.root)})
        return listed, trust.verify_release(data, listed, self.now, "27.3", tool.valid)

    def test_what_it_signs_setup_accepts(self):
        keys = self.keys(entry("beta-1", self.publisher))
        listed, found = self.accepted(keys, self.release(keys))
        self.assertEqual((listed.epoch, found.manifest["sequence"]), (1, 5))
        trust.check_package(self.package, found)

    def test_a_publisher_key_taken_off_signs_nothing_any_more(self):
        """Rotation: the next key list has the new key only. A release by the old one is refused, the new one's accepted, and
        the older list, once the newer was seen, is refused too."""
        first = self.keys(entry("beta-1", self.publisher))
        old = self.release(first)
        second = self.keys(entry("beta-2", self.next), epoch=2)
        with self.assertRaisesRegex(Stop, "unknown key"):
            self.accepted(second, old)
        listed, _ = self.accepted(second, self.release(second, self.next, "beta-2"))
        with self.assertRaisesRegex(Stop, "older key list"):
            trust.verify_keys(first, listed.accepted, self.now, tool.valid, roots={"owner-root": tool.public(self.root)})
        other = self.keys(entry("beta-2", self.next), entry("beta-3", self.publisher), epoch=2)
        with self.assertRaisesRegex(Stop, "older key list"):        # The same epoch, another list.
            trust.verify_keys(other, listed.accepted, self.now, tool.valid, roots={"owner-root": tool.public(self.root)})

    def test_no_way_back_to_an_older_release(self):
        keys = self.keys(entry("beta-1", self.publisher), floor=6)
        with self.assertRaisesRegex(Stop, "old release"):
            self.release(keys)                                      # Sequence 5, under the floor: the tool won't make it.
        self.release(keys, sequence=6)

    def test_a_key_outside_its_days_or_channel_signs_nothing(self):
        for e in (entry("beta-1", self.publisher, start=1), entry("beta-1", self.publisher, start=-9, end=-1),
                  entry("beta-1", self.publisher, channels=("stable",))):
            with self.subTest(e=e):
                with self.assertRaisesRegex(Stop, "key not valid now"):
                    self.release(self.keys(e))

    def test_only_for_its_package(self):
        keys = self.keys(entry("beta-1", self.publisher))
        with self.assertRaisesRegex(Stop, "another package"):
            self.release(keys, artifact={"size": 1, "sha256": "0" * 64})

    def test_the_root_signs_lists_only_and_another_root_is_refused(self):
        with self.assertRaisesRegex(Stop, "damaged key list"):
            self.keys(entry("beta-1", self.root))                   # The root as a release key.
        keys = self.keys(entry("beta-1", self.publisher))
        with self.assertRaisesRegex(Stop, "wrong signature"):
            self.accepted(keys, self.release(keys), roots={"owner-root": tool.public(self.next)})
        with self.assertRaisesRegex(Stop, "wrong signature"):       # A release key's signature is no root's.
            trust.verify_keys(tool.sign(listing(), "owner-root", self.publisher, trust.KEYS_CONTEXT), None, self.now, tool.valid,
                              roots={"owner-root": tool.public(self.root)})

    def test_never_written_over_and_no_private_key_in_what_it_writes(self):
        keys = self.keys(entry("beta-1", self.publisher))
        data = self.release(keys)
        out = os.path.join(self.dir, "release.json")
        tool.write(out, data)
        with self.assertRaisesRegex(Stop, "there already"):
            tool.write(out, b"other")
        with open(out, "rb") as f:
            self.assertEqual(f.read(), data)
        for key in (self.root, self.publisher):
            raw = key.private_bytes(serialization.Encoding.Raw, serialization.PrivateFormat.Raw, serialization.NoEncryption())
            for text in (keys, data):
                self.assertNotIn(raw, text)
                self.assertNotIn(base64.b64encode(raw), text)

    def test_keys_are_read_only_with_their_passphrase(self):
        path = os.path.join(self.dir, "root.pem")
        with open(path, "wb") as f:
            f.write(self.root.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                            serialization.BestAvailableEncryption(b"right")))
        self.assertEqual(tool.public(tool.load_private(path, b"right")), tool.public(self.root))
        with self.assertRaises(ValueError):
            tool.load_private(path, b"wrong")
        with self.assertRaises(TypeError):
            tool.load_private(path, None)


if __name__ == "__main__":
    unittest.main()

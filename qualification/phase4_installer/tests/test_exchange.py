"""The same record and the same release files, in both languages. Needs EXCHANGE, the compiled Exchange.swift."""

import os
import subprocess
import tempfile
import unittest

import world as w

from baristore.apple import portal
from continuum_setup import files, ledger, setup


def exchange(*args):
    return subprocess.run([os.environ["EXCHANGE"], *args], check=True, capture_output=True, text=True, timeout=60).stdout.strip()


class Exchange(unittest.TestCase):
    def test_what_swift_wrote(self):
        folder = tempfile.mkdtemp()
        exchange("write", folder)
        read = lambda name: files.read(os.path.join(folder, name))
        s = setup.Setup(folder, w.valid, roots={"root": read("root")})
        self.addCleanup(s.close)
        _, release = s.verify(read("keys.json"), read("release.json"), "27.2")
        self.assertEqual((release.accepted["digest"], release.accepted), (read("digest").decode(), s.ledger.accepted))
        self.assertEqual([r["identifier"] for r in s.ledger.open()], ["com.a"])
        self.assertEqual(s.ledger.reserved(w.TEAM), {"com.a", "com.planned"})
        now = files.now() + 5
        with self.assertRaises(ledger.PortalUnusable):
            s.ledger.check_requests(ledger.Portal(w.TEAM, now - 5, ["com.a"], 9), now)
        self.assertEqual(s.ledger.check_requests(ledger.Portal(w.TEAM, now, ["COM.A"], 9), now), ["com.a"])

    def test_what_python_wrote(self):
        world = w.World()
        world.begin()
        world.service.faults["addAppId"] = portal.PortalError("no answer")
        with self.assertRaises(portal.PortalError):
            world.run()
        digest = world.setup.ledger.accepted["digest"]
        world.setup.close()
        self.assertEqual(exchange("read", world.home, "4"), digest)
        s = world.start()
        self.assertEqual((s.ledger.open(), len(s.ledger.record["found"])), ([], 1))
        s.close()


if __name__ == "__main__":
    unittest.main()

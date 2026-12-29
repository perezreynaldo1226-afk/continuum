"""The same record and the same release files, in both languages. Needs EXCHANGE, the compiled Exchange.swift."""

import json
import os
import subprocess
import tempfile
import unittest

import test_witness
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

    def test_the_first_launch(self):
        """Python asks, Swift answers, Python judges."""
        world = test_witness.Launched()
        self.addCleanup(world.world.setup.close)
        folder, seen = tempfile.mkdtemp(), world.app()
        for change, wanted in ((lambda p: p.update(code="0" * 40), "contradicted"), (None, "corroborated")):
            world.fresh()
            files.write(os.path.join(folder, "challenge.json"), world.launch.challenge(world.attempt))
            now = json.loads(json.dumps(seen))
            now["marker"] = world.marker["firstLaunch"]
            if change:
                change(now["parts"]["liveProcess"])
            files.write(os.path.join(folder, "seen.json"), json.dumps(now).encode())
            exchange("answer", folder)
            verdict, found = world.launch.accept(world.attempt, files.read(os.path.join(folder, "answer.json")), world.reading())
            self.assertEqual(verdict, wanted, found)


if __name__ == "__main__":
    unittest.main()

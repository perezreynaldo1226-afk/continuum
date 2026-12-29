"""prerequisites.py against the pretend account and iPhone: one request per run, each agreed to alone, never sent twice."""
import os
import subprocess
import sys
import unittest

import world as w
from test_trial import Place
from world import UDID

import continuum_setup
from baristore import http
from baristore.apple import portal
from baristore.device import session
from continuum_setup import Stop, apple, journal, prerequisites as pre, trial


def timeout():
    e = portal.PortalError("developer services: no answer")
    e.__cause__ = http.HttpError("it did not answer in time", True)
    return e


class Here(Place):
    """Nothing yet: no certificate whose key is here, and Apple doesn't know the iPhone. The prerequisites switched on, the trial off."""

    def __init__(self, **more):
        super().__init__(**dict({"certificate": False, "registered": False}, **more))
        continuum_setup.TRIAL, continuum_setup.PREREQUISITES = False, True
        self.flow = None

    def close(self):
        continuum_setup.PREREQUISITES = False
        if self.flow:
            self.flow.close()
        super().close()

    def open_flow(self):
        if self.flow:
            self.flow.close()
        self.flow = pre.Prerequisites(self.home)
        return self.flow

    def signed_in(self):
        account = apple.Account(self.service)
        account.guard = pre.Guard(account.service)
        trial.choose(account, lambda teams: teams[0])
        return account

    def agree(self, what):
        """The run up to the yes: (the flow, the account, what was shown)."""
        f, account = self.open_flow(), self.signed_in()
        seen = f.look(account, self.team, self.iphone)
        asked = f.plan(seen, what)
        f.begin(seen, what, [code for code, _ in asked])
        return f, account, dict(asked)

    def ask(self, what):
        try:
            f, account, _ = self.agree(what)
            return f.run(account, self.team, self.iphone)
        except Stop as e:
            return "stop: " + str(e)

    @property
    def iphone(self):
        return pre.ReadingPhone(trial.Pairing(trial.diagnostic()), (session.LOOPBACK, session.PAIRING_PORT))

    def changes(self):
        return [c for c in self.service.calls if c not in trial.READS]

    def waits(self):
        return journal.prerequisite_waits(self.home)


class Case(unittest.TestCase):
    def here(self, **more):
        p = Here(**more)
        self.addCleanup(p.close)
        return p


class Gate(unittest.TestCase):
    def test_off_in_a_fresh_process(self):
        """Off by itself: LIVE, TRIAL and TRIAL_INVENTORY open nothing of it."""
        code = ("import continuum_setup\nfrom continuum_setup import Stop, prerequisites as pre\nassert continuum_setup.PREREQUISITES is False\n"
                "continuum_setup.LIVE = continuum_setup.TRIAL = continuum_setup.TRIAL_INVENTORY = True\n"
                "for f, a in ((pre.Prerequisites, ('/x',)), (pre.sign_in, ('a', 'b', None, None)), (pre.main, (['look'],)), (pre.main, (['device'],)),\n"
                "             (pre.main, (['certificate'],))):\n"
                "    try:\n        f(*a)\n    except Stop as e:\n        assert 'test build' in str(e), e\n        continue\n    raise SystemExit('open')\n"
                "assert pre.CHANGES == {'device': 'addDevice', 'certificate': 'submitDevelopmentCSR'}\nprint('closed')\n")
        r = subprocess.run([sys.executable, "-B", "-c", code], capture_output=True, text=True)
        self.assertEqual((r.stdout, r.returncode), ("closed\n", 0), r.stderr[-600:])


class Device(Case):
    def test_once_and_nothing_else(self):
        p = self.here()
        f, account, said = p.agree("device")
        self.assertEqual(sorted(said), ["device", "only"])
        self.assertIn("register this iPhone (iPhone16,2, iOS 27.2 (%s), its number ending in %s)" % (p.device.build, UDID[-8:]), said["device"])
        self.assertNotIn(UDID[:-8], said["device"])
        self.assertEqual(p.changes(), [])
        self.assertEqual(f.run(account, p.team, p.iphone), {"done": "device"})
        self.assertEqual((p.changes(), p.service.devices), (["addDevice"], [UDID]))
        self.assertEqual((f.record.data["device"]["state"], f.record.data["certificate"], p.waits()), ("done", None, False))
        self.assertEqual((p.device.installs, p.device.files, p.device.sent), (0, {}, []))
        self.assertIn("done already", p.ask("device"))
        self.assertEqual(p.changes(), ["addDevice"])

    def test_known_already(self):
        p = self.here(registered=True)
        self.assertIn("knows this iPhone already", p.ask("device"))
        self.assertEqual(p.changes(), [])

    def test_only_with_every_yes(self):
        p = self.here()
        f, account = p.open_flow(), p.signed_in()
        seen = f.look(account, p.team, p.iphone)
        for agreed in ([], ["device"], ["only"], ["device", "only", "certificate"]):
            with self.assertRaisesRegex(Stop, "Nothing was changed"):
                f.begin(seen, "device", agreed)
        with self.assertRaisesRegex(Stop, "Only the run that was agreed"):
            f.run(account, p.team, p.iphone)
        self.assertEqual((p.changes(), f.record.data["device"]), ([], None))

    def test_only_the_run_that_agreed_and_once(self):
        p = self.here()
        f, account, _ = p.agree("device")
        f.run(account, p.team, p.iphone)
        with self.assertRaisesRegex(Stop, "Only the run that was agreed"):
            f.run(account, p.team, p.iphone)
        self.assertEqual(p.changes(), ["addDevice"])

    def test_a_change_after_the_yes_asks_nothing(self):
        for change in ("restart", "registered", "certificate", "setup"):
            with self.subTest(change=change):
                p = self.here()
                f, account, _ = p.agree("device")
                if change == "restart":
                    p.device.restart()
                elif change == "registered":
                    p.service.devices.append(UDID)
                elif change == "certificate":
                    p.service.certs.append((w.issue(w.helpers_key().public_key()), "ELSEWHERE"))
                else:
                    files_ = __import__("continuum_setup").files
                    files_.write(os.path.join(p.home, "attempt.json"), b'{"schema": 1, "attempt": null, "asked": {"device:x": 1}, "uploads": []}')
                with self.assertRaisesRegex(Stop, "Something changed"):
                    f.run(account, p.team, p.iphone)
                self.assertEqual((p.changes(), f.record.data["device"]), ([], None))

    def test_an_unclear_answer_is_never_sent_again(self):
        """Lost after Apple did it, or unclear whether it arrived: only looked for afterwards, and nothing else may ask meanwhile."""
        for fault in ("lost", timeout()):
            with self.subTest(fault=str(fault)):
                p = self.here()
                p.service.faults["addDevice"] = fault
                self.assertIn("not sent again", p.ask("device"))
                self.assertEqual((p.flow.record.data["device"]["state"], p.waits()), ("unclear", True))
                self.assertIn("never sent again", p.ask("device"))
                with self.assertRaisesRegex(Stop, "can't start: .*unconfirmed_prerequisite"):
                    p.agree("certificate")
                self.assertIn("setup_waits", trial.problems(p.open_flow().look(p.signed_in(), p.team, p.iphone)))
                self.assertEqual(p.service.count("addDevice"), 1)
                found = p.open_flow().observe(p.signed_in(), p.team)
                if fault == "lost":
                    self.assertEqual((found["device"], p.waits()), ("done", False))
                else:
                    self.assertEqual((found["device"], p.waits()), ("unclear", True))
                    self.assertIn("never sent again", p.ask("device"))
                self.assertEqual(p.service.count("addDevice"), 1)

    def test_not_sent_may_be_agreed_to_again(self):
        p = self.here()
        p.service.faults["addDevice"] = w.NotWritten("developer services: refused")
        self.assertIn("nothing was asked", p.ask("device"))
        self.assertEqual((p.flow.record.data["device"]["state"], p.waits()), ("notSent", False))
        self.assertEqual(p.ask("device"), {"done": "device"})

    def test_guard_lets_nothing_else_out(self):
        p = self.here()
        f, account, _ = p.agree("device")
        for endpoint in ("addAppId", "downloadTeamProvisioningProfile", "revokeDevelopmentCert", "addApplicationGroup"):
            with self.assertRaises(trial.Blocked):
                account.guard.allow(endpoint, p.team.id, {})
        with self.assertRaises(trial.Blocked):
            account.service.call("addDevice", p.team.id, {"deviceNumber": UDID, "name": "iPhone"})      # No permit yet.
        self.assertEqual(p.changes(), [])

    def test_the_iphone_is_only_read(self):
        p = self.here()
        continuum_setup.TRIAL = True            # Not even the trial's switch opens a write here.
        self.addCleanup(setattr, continuum_setup, "TRIAL", False)
        iphone = p.iphone
        for f in (iphone.upload, iphone.install, iphone.remove, iphone.read, iphone.add_profile, iphone.give_pairing):
            with self.assertRaises(trial.Blocked):
                f("x", "y", "z", lambda *a: None)
        self.assertEqual((p.device.installs, p.device.files, p.device.sent), (0, {}, []))


class Certificate(Case):
    def test_once_and_its_key_stays_here(self):
        p = self.here(registered=True)
        f, account, said = p.agree("certificate")
        self.assertIn("has 0 certificates that still work", said["certificate"])
        self.assertIn("No certificate is revoked", said["only"])
        self.assertEqual(f.run(account, p.team, p.iphone), {"done": "certificate"})
        self.assertEqual(p.changes(), ["submitDevelopmentCSR"])
        self.assertIsNotNone(account.own_certificate(p.team))
        key = os.path.join(p.home, "tools", "signing-key.der")
        self.assertEqual(oct(os.stat(key).st_mode & 0o777), "0o600")
        self.assertEqual((f.record.data["certificate"]["state"], p.waits()), ("done", False))
        self.assertIn("done already", p.ask("certificate"))
        self.assertEqual(p.changes(), ["submitDevelopmentCSR"])

    def test_no_room_is_the_end_of_it(self):
        p = self.here(registered=True)
        for _ in range(2):
            p.service.certs.append((w.issue(w.helpers_key().public_key()), "ELSEWHERE"))
        self.assertIn("no room for another certificate", p.ask("certificate"))
        self.assertEqual((p.flow.record.data["certificate"]["state"], p.waits()), ("full", False))
        self.assertIn("needs a new review", p.ask("certificate"))
        self.assertEqual((p.service.count("submitDevelopmentCSR"), len(p.service.certs)), (1, 2))
        self.assertNotIn("revokeDevelopmentCert", p.service.calls)

    def test_an_unclear_answer_is_never_sent_again(self):
        p = self.here(registered=True)
        p.service.faults["submitDevelopmentCSR"] = "lost"
        self.assertIn("not sent again", p.ask("certificate"))
        self.assertEqual((p.flow.record.data["certificate"]["state"], p.waits()), ("unclear", True))
        self.assertIn("never sent again", p.ask("certificate"))
        self.assertEqual(p.open_flow().observe(p.signed_in(), p.team), {"device": "not_asked", "certificate": "done"})
        self.assertEqual((p.service.count("submitDevelopmentCSR"), p.waits()), (1, False))

    def test_never_over_something_that_isnt_a_key(self):
        p = self.here(registered=True)
        path = os.path.join(p.home, "tools", "signing-key.der")
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "wb") as f:
            f.write(b"not a key")
        self.assertIn("never replaced", p.ask("certificate"))
        self.assertEqual((open(path, "rb").read(), p.changes()), (b"not a key", []))
        self.assertIsNone(p.flow.record.data["certificate"])

    def test_not_while_setup_or_a_plan_waits(self):
        p = self.here(registered=True)
        continuum_setup.files.write(os.path.join(p.home, "attempt.json"), b'{"schema": 1, "attempt": null, "asked": {"x": 1}, "uploads": []}')
        with self.assertRaisesRegex(Stop, "can't start: setup_waits"):
            p.agree("certificate")
        self.assertEqual(p.changes(), [])


if __name__ == "__main__":
    unittest.main()

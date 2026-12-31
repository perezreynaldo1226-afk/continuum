"""prerequisites.py against the pretend account and iPhone: one request per run, each agreed to alone, never sent twice."""
import hashlib
import json
import os
import subprocess
import sys
import unittest

import world as w
from test_trial import Place
from world import UDID

import continuum_setup
from baristore import crypto, http
from baristore.apple import portal
from baristore.device import session
from continuum_setup import Stop, apple, journal, phone, prerequisites as pre, trial


def timeout():
    e = portal.PortalError("developer services: no answer")
    e.__cause__ = http.HttpError("it did not answer in time", True)
    return e


class Here(Place):
    """Nothing yet: no certificate whose key is here, and Apple doesn't know the iPhone. The prerequisites switched on, the trial off."""

    def __init__(self, **more):
        super().__init__(**dict({"certificate": False, "registered": False}, **more))
        continuum_setup.TRIAL = False
        continuum_setup.PREREQUISITE_DEVICE = continuum_setup.PREREQUISITE_CERTIFICATE = continuum_setup.PREREQUISITE_REVOKE = True
        self.flow = None

    def close(self):
        continuum_setup.PREREQUISITE_DEVICE = continuum_setup.PREREQUISITE_CERTIFICATE = continuum_setup.PREREQUISITE_REVOKE = False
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
        code = ("import continuum_setup\nfrom continuum_setup import Stop, prerequisites as pre\nassert continuum_setup.PREREQUISITE_DEVICE is False and continuum_setup.PREREQUISITE_CERTIFICATE is continuum_setup.PREREQUISITE_REVOKE is True\n"
                "continuum_setup.PREREQUISITE_CERTIFICATE = continuum_setup.PREREQUISITE_REVOKE = False   # This disposable head: on; closed again here.\n"
                "continuum_setup.LIVE = continuum_setup.TRIAL = continuum_setup.TRIAL_INVENTORY = True\n"
                "for f, a in ((pre.Prerequisites, ('/x',)), (pre.sign_in, ('a', 'b', None, None)), (pre.main, (['look'],)), (pre.main, (['device'],)),\n"
                "             (pre.main, (['certificate'],)), (pre.main, (['revoke'],)), (pre.check, ('revoke',))):\n"
                "    try:\n        f(*a)\n    except Stop as e:\n        assert 'test build' in str(e), e\n        continue\n    raise SystemExit('open')\n"
                "assert pre.CHANGES == {'device': 'addDevice', 'certificate': 'submitDevelopmentCSR'}\nprint('closed')\n")
        r = subprocess.run([sys.executable, "-B", "-c", code], capture_output=True, text=True)
        self.assertEqual((r.stdout, r.returncode), ("closed\n", 0), r.stderr[-600:])


class ThisHead(unittest.TestCase):
    def test_device_stays_closed_in_a_fresh_process(self):
        """This disposable head opens revoke and certificate only: registering an iPhone still can't start."""
        code = ("import continuum_setup\nfrom continuum_setup import Stop, prerequisites as pre\n"
                "assert (continuum_setup.PREREQUISITE_DEVICE, continuum_setup.PREREQUISITE_CERTIFICATE, continuum_setup.PREREQUISITE_REVOKE) == (False, True, True)\n"
                "assert continuum_setup.LIVE is continuum_setup.TRIAL is continuum_setup.TRIAL_INVENTORY is False\n"
                "for f, a in ((pre.main, (['device'],)), (pre.check, ('device',))):\n"
                "    try:\n        f(*a)\n    except Stop as e:\n        assert 'register an iPhone' in str(e), e\n        continue\n    raise SystemExit('open')\n"
                "print('closed')\n")
        r = subprocess.run([sys.executable, "-B", "-c", code], capture_output=True, text=True)
        self.assertEqual((r.stdout, r.returncode), ("closed\n", 0), r.stderr[-600:])


class Gates(Case):
    """Each request has its own switch, and the other one opens nothing of it: at the command, the plan, the run and the permit."""

    def test_device_alone_never_asks_for_a_certificate(self):
        p = self.here(registered=True)
        continuum_setup.PREREQUISITE_CERTIFICATE = False
        with self.assertRaisesRegex(Stop, "can't ask for a certificate"):
            pre.main(["certificate"])
        f, account = p.open_flow(), p.signed_in()
        seen = f.look(account, p.team, p.iphone)
        with self.assertRaisesRegex(Stop, "can't ask for a certificate"):
            f.plan(seen, "certificate")
        f.mine = pre.bound(seen, "certificate")             # As if a plan had been let through anyway.
        with self.assertRaisesRegex(Stop, "can't ask for a certificate"):
            f.run(account, p.team, p.iphone)
        with self.assertRaisesRegex(Stop, "can't ask for a certificate"):
            account.guard.allow("submitDevelopmentCSR", p.team.id, {})
        self.assertEqual((p.changes(), f.record.data["certificate"]), ([], None))
        self.assertFalse(os.path.lexists(os.path.join(p.home, "tools", "signing-key.der")))

    def test_certificate_alone_never_registers(self):
        p = self.here()
        continuum_setup.PREREQUISITE_DEVICE = False
        f, account = p.open_flow(), p.signed_in()
        seen = f.look(account, p.team, p.iphone)
        with self.assertRaisesRegex(Stop, "can't register an iPhone"):
            f.plan(seen, "device")
        account.guard.agreed = "device"                         # Agreed, so only the switch is left to refuse it.
        with self.assertRaisesRegex(Stop, "can't register an iPhone"):
            account.guard.allow("addDevice", p.team.id, {})
        self.assertEqual(p.changes(), [])


class Records(Case):
    """prerequisites.json is read the same way everywhere: whole, or it blocks."""

    def test_valid_json_that_isnt_a_record_blocks(self):
        good = {"agreed": {"what": "device", "team": w.TEAM, "udid": UDID}, "state": "done", "at": 1}
        for record in ({"schema": 2, "device": None, "certificate": None}, {"schema": 1, "device": None},
                       {"schema": 1, "device": dict(good, state="settled"), "certificate": None},
                       {"schema": 1, "device": dict(good, agreed=dict(good["agreed"], udid="")), "certificate": None},
                       {"schema": 1, "device": dict(good, agreed=dict(good["agreed"], what="certificate")), "certificate": None},
                       {"schema": 1, "device": None, "certificate": dict(good, agreed=dict(good["agreed"], what="certificate"))},
                       {"schema": 1, "device": dict(good, at=True), "certificate": None}, [], "x"):
            with self.subTest(record=record):
                p = self.here()
                continuum_setup.files.write(os.path.join(p.home, pre.RECORD), json.dumps(record).encode())
                self.assertTrue(journal.prerequisite_waits(p.home, certificates=False))
                with self.assertRaisesRegex(Stop, "damaged"):
                    p.open_flow()
        p = self.here()
        continuum_setup.files.write(os.path.join(p.home, pre.RECORD), json.dumps({"schema": 1, "device": good, "certificate": None}).encode())
        self.assertFalse(journal.prerequisite_waits(p.home))

    def test_a_damaged_revocation_blocks(self):
        fp = "a" * 64
        good = {"agreed": {"what": "revoke", "team": w.TEAM, "udid": UDID, "fingerprint": fp, "apps": "c" * 64, "never": True}, "fingerprint": fp,
                "state": "done", "at": 1}
        for r in ("x", None, [], dict(good, agreed=None), dict(good, state="settled"), dict(good, agreed=dict(good["agreed"], what="device")), dict(good, fingerprint="b" * 64),
                  dict(good, agreed=dict(good["agreed"], fingerprint="b" * 64)), dict(good, agreed=dict(good["agreed"], team="")), dict(good, at=True),
                  dict(good, agreed=dict(good["agreed"], never="yes")), dict(good, agreed=dict(good["agreed"], apps="short"))):
            with self.subTest(r=r):
                p = self.here()
                continuum_setup.files.write(os.path.join(p.home, pre.RECORD), json.dumps(
                    {"schema": 1, "device": None, "certificate": None, "revocations": {fp: r}}).encode())
                self.assertTrue(journal.prerequisite_waits(p.home, certificates=False))
                with self.assertRaisesRegex(Stop, "damaged"):
                    p.open_flow()
        for revocations in (None, [], "x"):
            with self.subTest(revocations=revocations):
                p = self.here()
                continuum_setup.files.write(os.path.join(p.home, pre.RECORD), json.dumps(
                    {"schema": 1, "device": None, "certificate": None, "revocations": revocations}).encode())
                self.assertTrue(journal.prerequisite_waits(p.home, certificates=False))
                with self.assertRaisesRegex(Stop, "damaged"):
                    p.open_flow()
        p = self.here()
        continuum_setup.files.write(os.path.join(p.home, pre.RECORD), json.dumps(
            {"schema": 1, "device": None, "certificate": None, "revocations": {fp: good}}).encode())
        self.assertFalse(journal.prerequisite_waits(p.home))
        for state in ("asked", "unclear"):
            continuum_setup.files.write(os.path.join(p.home, pre.RECORD), json.dumps(
                {"schema": 1, "device": None, "certificate": None, "revocations": {fp: dict(good, state=state)}}).encode())
            self.assertTrue(journal.prerequisite_waits(p.home, certificates=False))

    def test_an_unreadable_listed_certificate_stops_before_anything(self):
        p = self.here()
        real = p.service.listAllDevelopmentCerts
        p.service.listAllDevelopmentCerts = lambda body: (lambda r: dict(r, certificates=r["certificates"] + [{"certContent": b"junk", "machineId": "M"}]))(real(body))
        with self.assertRaisesRegex(Stop, "can't be read"):
            p.agree("device")
        self.assertEqual(p.changes(), [])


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
        for change in ("restart", "registered", "certificate", "setup", "model"):
            with self.subTest(change=change):
                p = self.here()
                f, account, _ = p.agree("device")
                if change == "restart":
                    p.device.restart()
                elif change == "registered":
                    p.service.devices.append(UDID)
                elif change == "certificate":
                    p.service.certs.append((w.issue(w.helpers_key().public_key()), "ELSEWHERE"))
                elif change == "model":
                    real = p.device.properties
                    p.device.properties = lambda: dict(real(), ProductType="iPhone17,1")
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


class Interrupted(Case):
    """Stopped between the two saves: the record says asked and the journal says nothing, or the other way round."""

    def asked_in_the_record_only(self, p, registered_at_apple):
        f, account, _ = p.agree("device")
        f.record.save("device", {"agreed": f.mine, "state": "asked", "at": 1})
        f.mine = None
        if registered_at_apple:
            p.service.devices.append(UDID)

    def test_before_the_journal(self):
        p = self.here()
        self.asked_in_the_record_only(p, False)
        self.assertTrue(p.waits() and journal.prerequisite_waits(p.home, certificates=False))
        self.assertIn("setup_waits", trial.problems(p.open_flow().look(p.signed_in(), p.team, p.iphone)))
        self.assertIn("never sent again", p.ask("device"))
        self.assertEqual(p.open_flow().observe(p.signed_in(), p.team)["device"], "asked")      # Not there: stays open.
        self.assertTrue(p.waits())
        self.assertEqual(p.changes(), [])

    def test_after_the_journal_settled(self):
        p = self.here()
        self.asked_in_the_record_only(p, True)
        self.assertTrue(p.waits())
        self.assertEqual(p.open_flow().observe(p.signed_in(), p.team)["device"], "done")
        self.assertFalse(p.waits())

    def test_a_record_that_cant_be_read_blocks(self):
        p = self.here()
        continuum_setup.files.write(os.path.join(p.home, pre.RECORD), b"{damaged")
        self.assertTrue(p.waits() and journal.prerequisite_waits(p.home, certificates=False))

    def test_import_waits_too(self):
        p = self.here(registered=True)
        p.service.faults["submitDevelopmentCSR"] = timeout()
        p.ask("certificate")
        from continuum_setup import setup
        p.flow.close()
        p.flow = None
        s = setup.Setup(p.home, w.valid)
        self.addCleanup(s.close)
        with self.assertRaisesRegex(Stop, "isn't finished"):
            s.import_certificate(p.signed_in(), p.team, b"x", "y")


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
        self.assertEqual((p.flow.record.data["certificate"]["state"], p.waits(), journal.prerequisite_waits(p.home, certificates=False)),
                         ("full", True, False))          # Setup's own certificate request waits for a reviewed decision too.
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

    def test_the_same_number_of_other_certificates_is_a_change(self):
        p = self.here(registered=True)
        p.service.certs.append((w.issue(w.helpers_key().public_key()), "ELSEWHERE"))
        f, account, _ = p.agree("certificate")
        p.service.certs[0] = (w.issue(w.helpers_key().public_key(), called="Another"), "ELSEWHERE")
        with self.assertRaisesRegex(Stop, "Something changed"):
            f.run(account, p.team, p.iphone)
        self.assertEqual((p.changes(), f.record.data["certificate"]), ([], None))

    def test_the_request_names_its_key_before_it_is_sent(self):
        p = self.here(registered=True)
        p.service.faults["submitDevelopmentCSR"] = timeout()
        p.ask("certificate")
        r = p.flow.record.data["certificate"]
        self.assertEqual((r["state"], r["key"], r["machine"]), ("unclear", pre.fingerprint(portal.load_key()), apple.state_machine()))
        self.assertEqual(list(p.flow.journal.record["asked"]), ["certificate:" + r["key"]])

    def test_only_that_key_and_one_certificate_settle_it(self):
        """Another key on disk, or two certificates that could be it: not done, and nothing is cleared."""
        for case in ("other key", "two", "other machine"):
            with self.subTest(case=case):
                p = self.here(registered=True)
                p.service.faults["submitDevelopmentCSR"] = "lost"          # Apple made it; the answer didn't arrive.
                p.ask("certificate")
                p.flow.journal._save(lambda record: record["asked"].update({"certificate:unrelated": 1}))
                key_path = os.path.join(p.home, "tools", "signing-key.der")
                if case == "other key":
                    os.remove(key_path)
                    other = crypto.rsa_generate(2048)       # With a certificate of its own, of the same machine: still not what was asked for.
                    continuum_setup.files.write(key_path, crypto.rsa_to_der(other))
                    from cryptography.hazmat.primitives.serialization import load_der_private_key
                    p.service.certs.append((w.issue(load_der_private_key(crypto.rsa_to_der(other), None).public_key()), p.service.certs[-1][1]))
                elif case == "two":
                    cert, machine = p.service.certs[-1]
                    p.service.certs.append((cert, machine))
                else:
                    p.service.certs[-1] = (p.service.certs[-1][0], "ANOTHER-MACHINE")
                self.assertEqual(p.open_flow().observe(p.signed_in(), p.team)["certificate"], "unclear")
                self.assertEqual(sorted(p.flow.journal.record["asked"]), sorted(["certificate:" + p.flow.record.data["certificate"]["key"],
                                                                                "certificate:unrelated"]))
                self.assertTrue(p.waits())
                self.assertEqual(p.service.count("submitDevelopmentCSR"), 1)

    def test_settling_clears_only_its_own_entry(self):
        p = self.here(registered=True)
        p.service.faults["submitDevelopmentCSR"] = "lost"
        p.ask("certificate")
        p.flow.journal._save(lambda record: record["asked"].update({"certificate:unrelated": 1}))
        self.assertEqual(p.open_flow().observe(p.signed_in(), p.team)["certificate"], "done")
        self.assertEqual(list(p.flow.journal.record["asked"]), ["certificate:unrelated"])

    def test_a_key_that_appears_meanwhile_is_kept(self):
        p = self.here(registered=True)
        f, account, _ = p.agree("certificate")
        path = os.path.join(p.home, "tools", "signing-key.der")
        real = crypto.rsa_generate

        def meanwhile(bits):
            os.makedirs(os.path.dirname(path), exist_ok=True)
            continuum_setup.files.write(path, b"another")
            return real(bits)
        crypto.rsa_generate = meanwhile
        self.addCleanup(setattr, crypto, "rsa_generate", real)
        with self.assertRaisesRegex(Stop, "appeared here meanwhile"):
            f.run(account, p.team, p.iphone)
        self.assertEqual((open(path, "rb").read(), p.changes(), f.record.data["certificate"]), (b"another", [], None))

    def test_not_while_setup_or_a_plan_waits(self):
        p = self.here(registered=True)
        continuum_setup.files.write(os.path.join(p.home, "attempt.json"), b'{"schema": 1, "attempt": null, "asked": {"x": 1}, "uploads": []}')
        with self.assertRaisesRegex(Stop, "can't start: setup_waits"):
            p.agree("certificate")
        self.assertEqual(p.changes(), [])


def foreign(p, maker, machine="ELSEWHERE", serial=None):
    """A certificate another tool made: its key is not here."""
    cert = w.issue(crypto_public(crypto.rsa_generate(2048)), serial=serial)
    p.service.certs.append((cert, machine))
    real = p.service.listAllDevelopmentCerts
    p.service.listAllDevelopmentCerts = lambda body: (lambda r: dict(r, certificates=[
        dict(c, machineName=maker) if c["certContent"] == cert else c for c in r["certificates"]]))(real(body))
    return cert


def crypto_public(key):
    from cryptography.hazmat.primitives.serialization import load_der_private_key
    return load_der_private_key(crypto.rsa_to_der(key), None).public_key()


class Revoke(Case):
    """Taking off one certificate the owner chooses, through Continuum: warnings, a typed phrase, once, and never one of Continuum's."""

    def two(self, **more):
        p = self.here(registered=True, **more)
        p.service.revocable = True
        a, b = foreign(p, "AltStore"), foreign(p, "Feather")
        return p, a, b

    def choose(self, p, n=0, typed=pre.PHRASE, never=pre.NEVER):
        f, account = p.open_flow(), p.signed_in()
        seen = f.look(account, p.team, p.iphone)
        shown = f.choices(account, p.team, seen, p.iphone)
        f.begin_revoke(seen, shown[n], never, typed)
        return f, account, shown

    def fps(self, p):
        return [hashlib.sha256(c).hexdigest() for c, _ in p.service.certs]

    def test_one_chosen_certificate_is_revoked_and_then_the_other(self):
        p, a, b = self.two()
        f, account, shown = self.choose(p)
        self.assertEqual(sorted(e["made_by"] for e in shown), ["AltStore", "other"])
        lines = f.plan_revoke(shown[0])
        self.assertIn("stops opening at once", lines[1])
        self.assertIn("can't be undone", lines[2])
        chosen = shown[0]["fingerprint"]
        self.assertEqual(f.run(account, p.team, p.iphone), {"done": "revoke"})
        self.assertEqual((p.changes(), len(p.service.certs), chosen in self.fps(p)), (["revokeDevelopmentCert"], 1, False))
        self.assertEqual((f.record.revocations()[chosen]["state"], p.waits()), ("done", False))
        text = json.dumps(f.record.data) + "".join(lines)
        for c, _ in [(a, 0), (b, 0)]:
            self.assertNotIn("%X" % __import__("cryptography").x509.load_der_x509_certificate(c).serial_number, text)
        # The second: a new reading, a new choice and a new phrase.
        f, account, shown = self.choose(p)
        self.assertEqual(len(shown), 1)
        f.run(account, p.team, p.iphone)
        self.assertEqual((p.service.count("revokeDevelopmentCert"), p.service.certs), (2, []))

    def test_only_the_phrase_and_a_choice(self):
        p, _, _ = self.two()
        for typed in ("yes", "revoke", "", "Revoke Certificates"):
            with self.assertRaisesRegex(Stop, "Nothing was changed"):
                self.choose(p, typed=typed)
        self.choose(p, typed="  Revoke Certificate ")         # The same words, however they are written.
        for never in ("yes", "no", "", "nev"):                  # Only the owner's word that Continuum was never installed here.
            with self.assertRaisesRegex(Stop, "Nothing was changed"):
                self.choose(p, never=never)
        f, account, shown = self.choose(p, never=" Never ")
        self.assertIs(f.mine["never"], True)
        self.assertEqual(p.changes(), [])

    def test_another_app_in_place_of_one_after_the_yes(self):
        """The same number of apps, and of one's own, but not the same apps: nothing is asked."""
        for own in (True, False):
            with self.subTest(own=own):
                p, _, _ = self.two()
                kind = {"Entitlements": {"get-task-allow": True}} if own else {}
                p.device.apps["first.app"] = dict(kind, CFBundleIdentifier="first.app")
                f, account, shown = self.choose(p)
                del p.device.apps["first.app"]
                p.device.apps["second.app"] = dict(kind, CFBundleIdentifier="second.app")
                with self.assertRaisesRegex(Stop, "Something changed since you agreed: the iPhone's apps"):
                    f.run(account, p.team, p.iphone)
                self.assertEqual((p.changes(), f.record.revocations()), ([], {}))
        # The same names and the same count, but the other one is now one's own.
        p, _, _ = self.two()
        own = {"Entitlements": {"get-task-allow": True}}
        p.device.apps["first.app"] = dict(own, CFBundleIdentifier="first.app")
        p.device.apps["second.app"] = {"CFBundleIdentifier": "second.app"}
        f, account, shown = self.choose(p)
        p.device.apps["first.app"] = {"CFBundleIdentifier": "first.app"}
        p.device.apps["second.app"] = dict(own, CFBundleIdentifier="second.app")
        with self.assertRaisesRegex(Stop, "Something changed since you agreed: the iPhone's apps"):
            f.run(account, p.team, p.iphone)
        self.assertEqual(p.changes(), [])

    def test_continuums_own_are_never_offered(self):
        p = self.here(registered=True, certificate=True)       # Its key is here.
        p.service.revocable = True
        foreign(p, "BariStore")                                 # Continuum asks under BariStore's name.
        machine = apple.state_machine()
        foreign(p, "AltStore", machine=machine)                 # Asked for by Continuum's machine.
        with self.assertRaisesRegex(Stop, "None of the listed certificates may be taken off"):
            self.choose(p)
        other = foreign(p, "AltStore")
        f, account, shown = self.choose(p)
        self.assertEqual([e["fingerprint"] for e in shown], [hashlib.sha256(other).hexdigest()])

    def test_the_one_a_request_here_asked_for_is_protected_without_its_key(self):
        """Each sign of a request here protects it alone: its record, Continuum's machine. Its open journal entry blocks it all."""
        for left in ("record", "journal", "machine"):
            with self.subTest(left=left):
                p = self.here(registered=True)
                p.service.revocable = True
                p.service.faults["submitDevelopmentCSR"] = "lost"
                p.ask("certificate")
                os.remove(os.path.join(p.home, "tools", "signing-key.der"))
                if left != "machine":
                    p.service.certs = [(c, "ELSEWHERE") for c, _ in p.service.certs]
                if left == "journal":
                    p.flow.record.save("certificate", None)
                else:
                    p.flow.record.save("certificate", dict(p.flow.record.data["certificate"], state="done"))
                    for folder in (p.home, os.path.join(p.home, journal.PREREQUISITES_FOLDER)):
                        journal.Journal(folder)._save(lambda record: record["asked"].clear())
                with self.assertRaisesRegex(Stop, "can't start: setup_waits" if left == "journal" else "None of the listed certificates may be taken off"):
                    self.choose(p)
                self.assertEqual(p.service.count("revokeDevelopmentCert"), 0)

    def test_a_copy_of_continuum_on_the_iphone_stops_it(self):
        """A mark is never taken as proof of which certificate a copy has: any copy stops it, whatever its mark says."""
        for mark in ({"certificate": "a" * 64}, {"certificate": "short"}, {}, "x"):
            with self.subTest(mark=mark):
                p, a, b = self.two()
                p.device.apps["com.example.continuum"] = {"CFBundleIdentifier": "com.example.continuum", phone.MARKER: mark}
                with self.assertRaisesRegex(Stop, "A copy of Continuum is on this iPhone"):
                    self.choose(p)
                self.assertEqual(p.changes(), [])

    def test_only_before_continuum_was_ever_installed_from_here(self):
        for left in ("requests", "found", "plans", "accepted", "keys"):
            with self.subTest(left=left):
                p, _, _ = self.two()
                f, account = p.open_flow(), p.signed_in()
                seen = f.look(account, p.team, p.iphone)
                f.ledger.record = dict(f.ledger.record, **{left: [{"x": 1}] if left in ("requests", "found", "plans") else {"x": 1}})
                with self.assertRaisesRegex(Stop, "may have been installed from here"):
                    f.choices(account, p.team, seen, p.iphone)
                self.assertEqual(p.changes(), [])

    def test_an_app_list_that_isnt_whole_stops(self):
        apps = lambda p: [dict(a) for a in p.device.apps.values()]
        for case in ("error", "nameless", "not a list", "unknown status", "complete alone", "twice", "one more own app"):
            with self.subTest(case=case):
                p, _, _ = self.two()
                f, account = p.open_flow(), p.signed_in()
                seen = f.look(account, p.team, p.iphone)
                listed = apps(p)
                answers = {"error": [{"Error": "busy"}],
                           "nameless": [{"Status": "BrowsingApplications", "CurrentList": listed + [{"Path": "/x"}]}, {"Status": "Complete"}],
                           "not a list": [{"Status": "Complete", "CurrentList": "x"}],
                           "unknown status": [{"Status": "Paused", "CurrentList": listed}],
                           "complete alone": [{"Status": "Complete"}],
                           "twice": [{"Status": "BrowsingApplications", "CurrentList": listed + [{"CFBundleIdentifier": "A.b"}, {"CFBundleIdentifier": "a.B"}]},
                                     {"Status": "Complete"}],
                           "one more own app": [{"Status": "BrowsingApplications", "CurrentList": listed + [
                               {"CFBundleIdentifier": "new.one", "Entitlements": {"get-task-allow": True}}]}, {"Status": "Complete"}]}[case]
                p.device.answers["Browse"] = answers
                with self.assertRaisesRegex(Stop, "incomplete|changed while they were read"):
                    f.choices(account, p.team, seen, p.iphone)
                self.assertEqual(p.changes(), [])

    def test_continuums_name_is_protected_whatever_name_this_setup_asks_under(self):
        p = self.here(registered=True)
        p.service.revocable = True
        self.assertNotIn("continuum", continuum_setup.apple.portal.MACHINE_NAME.lower())
        foreign(p, "Continuum")
        with self.assertRaisesRegex(Stop, "None of the listed certificates may be taken off"):
            self.choose(p)

    def test_continuums_production_name_is_protected_without_anything_else(self):
        """Under apple.restrict() Continuum asks as "Continuum", which isn't a name the list shows: protected all the same."""
        real = continuum_setup.apple.portal.MACHINE_NAME
        self.addCleanup(setattr, continuum_setup.apple.portal, "MACHINE_NAME", real)
        continuum_setup.apple.portal.MACHINE_NAME = "Continuum"
        p = self.here(registered=True)
        p.service.revocable = True
        for name in ("Continuum", "continuum ", "BariStore", "BARISTORE"):
            foreign(p, name)
        with self.assertRaisesRegex(Stop, "None of the listed certificates may be taken off"):
            self.choose(p)
        other = foreign(p, "AltStore")
        f, account, shown = self.choose(p)
        self.assertEqual(([e["fingerprint"] for e in shown], shown[0]["made_by"]), ([hashlib.sha256(other).hexdigest()], "AltStore"))
        self.assertFalse(os.path.lexists(os.path.join(p.home, "tools", "signing-key.der")))

    def test_the_serial_sent_is_the_chosen_certificates_own(self):
        """Apple revokes by serial: one that isn't inside the listed certificate, or one listed twice, stops it all."""
        from cryptography import x509
        for case in ("swapped", "twice", "missing", "not a number", "zero"):
            with self.subTest(case=case):
                p = self.here(registered=True, certificate=True)       # Continuum's own is listed too: it must never be hit.
                p.service.revocable = True
                a = foreign(p, "AltStore")
                own = "%X" % x509.load_der_x509_certificate(p.service.certs[0][0]).serial_number
                wrong = {"swapped": own, "twice": own, "missing": "", "not a number": "XYZ", "zero": "0"}[case]
                real = p.service.listAllDevelopmentCerts
                def lie(body, real=real, wrong=wrong, case=case):
                    r = real(body)
                    rows = [dict(c, serialNumber=wrong) if c["certContent"] == a else c for c in r["certificates"]]
                    return dict(r, certificates=rows)
                p.service.listAllDevelopmentCerts = lie
                with self.assertRaisesRegex(Stop, "number isn't the one inside it|twice"):
                    self.choose(p)
                self.assertEqual((p.changes(), len(p.service.certs)), ([], 2))
        for case in ("zero", "two with one number"):
            with self.subTest(case=case):
                p = self.here(registered=True)
                p.service.revocable = True
                if case == "zero":
                    one = foreign(p, "AltStore", serial=1)      # Then made 0 inside, as Apple would list it: no issuer makes it.
                    head = b"\xa0\x03\x02\x01\x02\x02\x01\x01"
                    self.assertEqual(one.count(head), 1)
                    zero = one.replace(head, head[:-1] + b"\x00")
                    p.service.certs = [(zero if c == one else c, m) for c, m in p.service.certs]
                    real = p.service.listAllDevelopmentCerts
                    p.service.listAllDevelopmentCerts = lambda body, real=real: (lambda r: dict(r, certificates=[
                        dict(c, serialNumber="0") if c["certContent"] == zero else c for c in r["certificates"]]))(real(body))
                else:
                    foreign(p, "AltStore", serial=0x1234)
                    foreign(p, "Feather", serial=0x1234)
                with self.assertRaisesRegex(Stop, "number isn't the one inside it|twice"):
                    self.choose(p)
                self.assertEqual(p.changes(), [])

    def test_a_list_that_comes_back_incomplete_tells_nothing(self):
        """Before the choice, and when only looking after an unclear answer: never taken as "gone"."""
        for answer in ({}, {"certificates": None}, {"certificates": "x"}, {"certificates": [None]}, None):
            with self.subTest(answer=answer):
                p, _, _ = self.two()
                f, account, shown = self.choose(p)
                p.service.faults["revokeDevelopmentCert"] = timeout()
                with self.assertRaisesRegex(Stop, "not sent again"):
                    f.run(account, p.team, p.iphone)
                p.service.listAllDevelopmentCerts = lambda body, answer=answer: answer
                with self.assertRaisesRegex(Stop, "incomplete"):
                    p.open_flow().observe(p.signed_in(), p.team)
                self.assertTrue(p.waits())
                with self.assertRaisesRegex(Stop, "incomplete"):
                    p.agree("certificate")
                self.assertEqual(p.service.count("revokeDevelopmentCert"), 1)

    def test_a_list_that_changes_while_it_is_read(self):
        p, _, _ = self.two()
        f, account = p.open_flow(), p.signed_in()
        seen = f.look(account, p.team, p.iphone)
        foreign(p, "AltStore")
        with self.assertRaisesRegex(Stop, "changed while it was read"):
            f.choices(account, p.team, seen, p.iphone)

    def test_the_same_certificate_is_never_asked_about_twice(self):
        """Even if Apple listed it again after it was taken off."""
        p, a, b = self.two()
        f, account, shown = self.choose(p)
        f.run(account, p.team, p.iphone)
        back = [x for x in (a, b) if hashlib.sha256(x).hexdigest() == shown[0]["fingerprint"]][0]
        p.service.certs.append((back, "ELSEWHERE"))
        f, account, shown = self.choose(p, n=[e["fingerprint"] for e in self.choose(p)[2]].index(hashlib.sha256(back).hexdigest()))
        with self.assertRaisesRegex(Stop, "never asked again"):
            f.run(account, p.team, p.iphone)
        self.assertEqual(p.service.count("revokeDevelopmentCert"), 1)

    def test_an_unreadable_key_file_stops_it_all(self):
        p, _, _ = self.two()
        os.makedirs(os.path.join(p.home, "tools"), exist_ok=True)
        continuum_setup.files.write(os.path.join(p.home, "tools", "signing-key.der"), b"not a key")
        with self.assertRaisesRegex(Stop, "can't be told apart"):
            self.choose(p)

    def test_only_free_and_registered(self):
        p, _, _ = self.two()
        p.service.free = False
        with self.assertRaisesRegex(Stop, "only for a free Apple ID"):
            self.choose(p)
        p, _, _ = self.two()
        p.service.devices.clear()
        with self.assertRaisesRegex(Stop, "isn't registered"):
            self.choose(p)

    def test_a_change_after_the_phrase_asks_nothing(self):
        for change in ("added", "chosen gone", "restart", "same count"):
            with self.subTest(change=change):
                p, a, b = self.two()
                f, account, shown = self.choose(p)
                if change == "added":
                    foreign(p, "AltStore")
                elif change == "chosen gone":
                    p.service.certs = [(c, m) for c, m in p.service.certs if hashlib.sha256(c).hexdigest() != shown[0]["fingerprint"]]
                elif change == "restart":
                    p.device.restart()
                else:
                    p.service.certs[1] = (w.issue(crypto_public(crypto.rsa_generate(2048))), "ELSEWHERE")
                with self.assertRaisesRegex(Stop, "Something changed"):
                    f.run(account, p.team, p.iphone)
                self.assertEqual((p.changes(), f.record.revocations()), ([], {}))

    def test_a_list_that_cant_be_trusted_stops(self):
        for case in ("twice", "unreadable"):
            with self.subTest(case=case):
                p, a, b = self.two()
                real = p.service.listAllDevelopmentCerts
                more = (lambda r: r["certificates"][:1]) if case == "twice" else (lambda r: [{"certContent": b"junk", "machineId": "M"}])
                p.service.listAllDevelopmentCerts = lambda body, real=real, more=more: (lambda r: dict(r, certificates=r["certificates"] + more(r)))(real(body))
                with self.assertRaisesRegex(Stop, "twice|can't be read"):
                    self.choose(p)
                self.assertEqual(p.changes(), [])

    def test_an_unclear_answer_is_never_sent_again(self):
        """Done but unanswered: found gone later. Unclear whether it arrived: still listed, so it stays open."""
        for fault in ("lost", timeout()):
            with self.subTest(fault=str(fault)):
                p, _, _ = self.two()
                f, account, shown = self.choose(p)
                fp = shown[0]["fingerprint"]
                p.service.faults["revokeDevelopmentCert"] = fault
                with self.assertRaisesRegex(Stop, "not sent again"):
                    f.run(account, p.team, p.iphone)
                self.assertEqual((f.record.revocations()[fp]["state"], p.waits()), ("unclear", True))
                with self.assertRaisesRegex(Stop, "can't start: .*unconfirmed_prerequisite"):
                    self.choose(p)
                with self.assertRaisesRegex(Stop, "can't start"):
                    p.agree("certificate")
                found = p.open_flow().observe(p.signed_in(), p.team)
                self.assertEqual((found["revoked"], p.waits()), (["done"], False) if fault == "lost" else (["unclear"], True))
                self.assertEqual(p.service.count("revokeDevelopmentCert"), 1)

    def test_not_sent_may_be_agreed_to_again(self):
        p, _, _ = self.two()
        f, account, shown = self.choose(p)
        p.service.faults["revokeDevelopmentCert"] = w.NotWritten("developer services: refused")
        with self.assertRaisesRegex(Stop, "nothing was asked"):
            f.run(account, p.team, p.iphone)
        self.assertEqual((f.record.revocations()[shown[0]["fingerprint"]]["state"], p.waits()), ("notSent", False))
        f, account, _ = self.choose(p)
        self.assertEqual(f.run(account, p.team, p.iphone), {"done": "revoke"})

    def test_stopped_between_the_record_and_the_journal(self):
        p, _, _ = self.two()
        f, account, shown = self.choose(p)
        fp = shown[0]["fingerprint"]
        f.record.save_revocation(fp, {"agreed": f.mine, "fingerprint": fp, "state": "asked", "at": 1})
        f.mine = None
        self.assertTrue(p.waits())
        self.assertEqual(p.open_flow().observe(p.signed_in(), p.team)["revoked"], ["asked"])      # Still listed: stays open.
        with self.assertRaisesRegex(Stop, "can't start"):
            self.choose(p)
        self.assertEqual(p.changes(), [])

    def test_its_own_switch_and_no_other(self):
        p, _, _ = self.two()
        continuum_setup.PREREQUISITE_REVOKE = False
        f, account = p.open_flow(), p.signed_in()
        seen = f.look(account, p.team, p.iphone)
        account.guard.agreed = "revoke"                         # Agreed, so only the switch is left to refuse it.
        for call, args in ((f.choices, (account, p.team, seen, p.iphone)), (f.begin_revoke, (seen, {}, pre.NEVER, pre.PHRASE)),
                           (account.guard.allow, ("revokeDevelopmentCert", p.team.id, {}))):
            with self.assertRaisesRegex(Stop, "can't revoke a certificate"):
                call(*args)
        continuum_setup.PREREQUISITE_REVOKE, continuum_setup.PREREQUISITE_DEVICE, continuum_setup.PREREQUISITE_CERTIFICATE = True, False, False
        f, account, shown = self.choose(p)
        account.guard.agreed = "revoke"
        for endpoint in ("addDevice", "submitDevelopmentCSR", "addAppId"):
            with self.assertRaises((Stop, trial.Blocked)):
                account.guard.allow(endpoint, p.team.id, {})
        self.assertEqual(p.changes(), [])


if __name__ == "__main__":
    unittest.main()

"""The update trial against the pretend Apple account and iPhone of world.py. Nothing is signed for a real phone, sent or installed.

The pretend iPhone keeps an app's files when another version is put over it, as iOS is expected to: what is tested here is
Setup's side (what it asks, signs, sends, reads and concludes), not whether iOS keeps the data. Only the real trial shows that."""

import json
import os
import plistlib
import subprocess
import sys
import unittest

import helpers
import test_trial
import update_build                         # qualification/trial_app/build_update.py, copied here by run_installer_tests.py
from world import TEAM, UDID

from baristore.device import session

import continuum_setup
from continuum_setup import Stop, journal, setup, trial, trust, update_trial as u

NAME = u.identifier(TEAM)
REAL = {k: os.environ.get("UPDATE_IPA_" + k.upper()) for k in ("a", "b")}
CHECK = "/%s/Documents/%s" % (NAME, u.CHECK_FILE)
VALUE = "3f2a9c" + "0" * 26


def make_package(path, step, info=None, more=()):
    version, number = update_build.VERSIONS[step][:2]
    root = "Payload/UpdateTest.app/"
    entries = [(root + "Info.plist", plistlib.dumps(dict(update_build.info(version, number), **(info or {})))), (root + "PkgInfo", b"APPL????"),
               (root + "UpdateTest", helpers.macho(0x4000))]
    helpers.make_ipa(path, [(n, d, 0o755 if n.endswith("UpdateTest") else 0o644) for n, d in entries] + list(more))
    return path


class Place(test_trial.Place):
    """The first trial's world, with this trial switched on instead."""

    def __init__(self, **more):
        super().__init__(**more)
        continuum_setup.TRIAL, continuum_setup.UPDATE_TRIAL = False, True
        self.packages = {k: REAL[k] or make_package(os.path.join(self.documents, "UpdateTest-%s.ipa" % k), k) for k in ("a", "b")}
        u.PACKAGES = {k: dict(zip(("size", "sha256"), trust.digest(p))) for k, p in self.packages.items()}
        self.u = None

    def close(self):
        continuum_setup.UPDATE_TRIAL = False
        u.PACKAGES = None
        if self.u:
            self.u.close()
        super().close()

    def open(self):
        if self.u:
            self.u.close()
        self.u = u.UpdateTrial(self.home)
        return self.u

    @property
    def iphone(self):
        return u.UpdatePhone(trial.Pairing(trial.diagnostic()), (session.LOOPBACK, session.PAIRING_PORT))

    def signed_in(self):
        account = trial.guarded(trial.apple.Account(self.service))
        account.guard.__class__ = u.Guard
        trial.choose(account, lambda teams: teams[0])
        return account

    def send_a(self):
        t, self.signed = self.open(), self.signed_in()
        seen = t.look(self.signed, self.team, self.iphone)
        t.begin(seen, [c for c, _ in t.plan_a(seen)])
        t.run_a(self.signed, self.team, self.iphone, self.packages["a"])

    def open_app(self, value=VALUE, by="A", seen=("A",)):
        """What the test app does when the owner opens it: its check file in its Documents (its keychain isn't pretended)."""
        self.device.files[CHECK] = json.dumps({"value": value, "written_by": by, "seen_by": list(seen)}).encode()

    def send_b(self):
        t = self.open()
        t.begin_b(self.iphone, [c for c, _ in t.plan_b(self.iphone)])
        t.run_b(self.iphone, self.packages["b"])


class Case(unittest.TestCase):
    def place(self, **more):
        p = Place(**more)
        self.addCleanup(p.close)
        return p

    def stops(self, words, f, *a):
        with self.assertRaises(Stop) as e:
            f(*a)
        self.assertIn(words, str(e.exception))


class Gate(unittest.TestCase):
    def test_off_in_a_fresh_process(self):
        # Disposable branch: the update trial is switched on, with the two reviewed packages. Nothing here reaches an iPhone.
        code = ("import continuum_setup\nfrom continuum_setup import update_trial as u\n"
                "assert continuum_setup.UPDATE_TRIAL is True and sorted(u.PACKAGES) == ['a', 'b']\nu.check()\nprint('open')\n")
        r = subprocess.run([sys.executable, "-B", "-c", code], capture_output=True, text=True)
        self.assertEqual((r.stdout, r.returncode), ("open\n", 0), r.stderr[-600:])

    def test_the_first_trial_doesnt_open_it(self):
        p = Place()
        self.addCleanup(p.close)
        continuum_setup.TRIAL, continuum_setup.UPDATE_TRIAL = True, False
        for f, a in ((u.UpdateTrial, (p.home,)), (u.sign_in, ("a", "b", None, None))):
            with self.assertRaisesRegex(Stop, "test build"):
                f(*a)

    def test_same_names_as_the_build(self):
        self.assertEqual((u.BASE, u.EXECUTABLE), (update_build.IDENTIFIER, update_build.NAME))
        self.assertEqual({k: v[:2] for k, v in update_build.VERSIONS.items()}, u.VERSIONS)
        self.assertNotEqual(u.BASE, trial.BASE)


class UpdateTrial(Case):
    def test_from_a_to_b_with_one_app_id_and_one_profile(self):
        p = self.place()
        p.send_a()
        t = p.u.record.trial
        self.assertEqual((t["state"], t["steps"]["a"]["answer"], p.device.apps[NAME]["CFBundleVersion"]), ("a_sent", "installed", "1"))
        self.assertEqual(p.changes(), ["addAppId", "downloadTeamProvisioningProfile"])
        p.open_app()
        p.open().confirm_a(p.iphone, "3F2A9C", "3f2a9c")
        self.assertEqual(p.u.record.trial["state"], "a_confirmed")
        calls = list(p.service.calls)
        p.send_b()                                      # No sign-in: nothing is asked from Apple.
        self.assertEqual((p.service.calls, p.device.installs, p.device.apps[NAME]["CFBundleVersion"]), (calls, 2, "2"))
        p.open_app(seen=("A", "B"))
        report = p.open().confirm_b(p.iphone, True, "3F2A9C", "3F2A9C")
        self.assertEqual(report["result"], "data_kept", report)
        self.assertEqual((report["version"], report["documents_file"], report["keychain_code"]), ("new", "same", "same"))
        self.assertEqual(p.u.record.trial["state"], "done")
        for private in (TEAM, UDID, NAME, VALUE):
            self.assertNotIn(private, json.dumps(report))
        self.assertNotIn(VALUE, json.dumps(p.u.record.data))     # Only its digest is kept.
        self.assertFalse([f for f in p.device.files if "update-trial-" in f])

    def test_data_lost_is_said(self):
        p = self.place()
        p.send_a()
        p.open_app()
        p.open().confirm_a(p.iphone, "3F2A9C", "3F2A9C")
        p.send_b()
        del p.device.files[CHECK]                       # As if iOS had given B an empty container.
        report = p.open().confirm_b(p.iphone, True, "NONE", "3F2A9C")
        self.assertEqual((report["result"], report["documents_file"], report["documents_code"]), ("not_shown", "missing", "missing"))

    def test_another_value_is_no_kept_value(self):
        """B's container has a check file, but not A's value: as if B started fresh and wrote one of its own."""
        p = self.place()
        p.send_a()
        p.open_app()
        p.open().confirm_a(p.iphone, "3F2A9C", "3F2A9C")
        p.send_b()
        p.open_app(value="77aa01" + "1" * 26, seen=("A", "B"))
        report = p.open().confirm_b(p.iphone, True, "77AA01", "77AA01")
        self.assertEqual((report["result"], report["documents_file"], report["documents_code"], report["keychain_code"]),
                         ("not_shown", "different", "different", "different"))

    def test_a_keychain_that_wasnt_kept_is_said(self):
        p = self.place()
        p.send_a()
        p.open_app()
        p.open().confirm_a(p.iphone, "3F2A9C", "3F2A9C")
        p.send_b()
        p.open_app(seen=("A", "B"))
        report = p.open().confirm_b(p.iphone, True, "3F2A9C", "NONE")
        self.assertEqual((report["result"], report["keychain_code"]), ("not_shown", "missing"))

    def test_a_wrong_code_for_a_ends_it(self):
        p = self.place()
        p.send_a()
        p.open_app()
        self.stops("don't all agree", p.open().confirm_a, p.iphone, "3F2A9C", "000000")
        self.assertEqual(p.u.record.trial["state"], "ended")
        self.stops("only after version A was confirmed", p.open().plan_b, p.iphone)
        self.assertEqual(p.device.installs, 1)

    def test_not_opened_yet(self):
        p = self.place()
        p.send_a()
        self.stops("don't all agree", p.open().confirm_a, p.iphone, "3F2A9C", "3F2A9C")

    def test_b_only_over_this_trials_a(self):
        p = self.place()
        p.send_a()
        p.open_app()
        p.open().confirm_a(p.iphone, "3F2A9C", "3F2A9C")
        p.device.apps[NAME] = dict(p.device.apps[NAME], **{u.MARKER: "someone else"})
        self.stops("isn't this trial's version A", p.send_b)
        self.assertEqual((p.device.installs, p.u.record.trial["state"]), (1, "ended"))

    def test_b_never_asks_apple(self):
        """B gets no account at all: run_b has no way to Apple."""
        self.assertNotIn("account", u.UpdateTrial.run_b.__code__.co_varnames)
        self.assertNotIn("account", u.UpdateTrial.plan_b.__code__.co_varnames)

    def test_a_restart_during_b_stops_it_before_it_is_sent(self):
        p = self.place()
        p.send_a()
        p.open_app()
        p.open().confirm_a(p.iphone, "3F2A9C", "3F2A9C")
        t = p.open()
        t.begin_b(p.iphone, [c for c, _ in t.plan_b(p.iphone)])
        p.device.restart()
        self.stops("restarted during this step", t.run_b, p.iphone, p.packages["b"])
        self.assertEqual((p.device.installs, p.u.record.trial["state"]), (1, "ended"))

    def test_only_the_reviewed_packages(self):
        p = self.place()
        p.send_a()
        p.open_app()
        p.open().confirm_a(p.iphone, "3F2A9C", "3F2A9C")
        t = p.open()
        t.begin_b(p.iphone, [c for c, _ in t.plan_b(p.iphone)])
        self.stops("reviewed package of version B", t.run_b, p.iphone, p.packages["a"])
        self.assertEqual(p.device.installs, 1)

    def test_never_started_again(self):
        p = self.place()
        p.send_a()
        self.stops("never started again", p.send_a)
        self.assertEqual(p.changes(), ["addAppId", "downloadTeamProvisioningProfile"])

    def test_setup_starts_nothing_while_it_is_open(self):
        p = self.place()
        p.send_a()
        self.assertTrue(u.unfinished(p.home))
        p.u.close()                                     # Setup takes the same lock.
        s = setup.Setup(p.home, lambda *a: True)
        try:
            self.stops("update trial isn't finished", s.plan, setup.INSTALL, None, None, None, None, None, None)
        finally:
            s.close()
        p.open().end_unfinished()
        self.assertFalse(u.unfinished(p.home))
        self.assertEqual(p.u.record.trial["ended"], "by the owner, at a_sent")

    def test_a_damaged_record_holds_setup_back(self):
        p = self.place()
        with open(os.path.join(p.home, u.RECORD), "w") as f:
            f.write("{")
        self.assertTrue(u.unfinished(p.home))

    def test_the_check_file_is_read_through_the_container(self):
        asked, real = [], u.services.app_container
        u.services.app_container = lambda s, name, documents: asked.append((name, documents)) or real(s, name, documents)
        try:
            p = self.place()
            p.send_a()
            p.open_app()
            p.open().confirm_a(p.iphone, "3F2A9C", "3F2A9C")
        finally:
            u.services.app_container = real
        self.assertTrue(asked)
        self.assertEqual({d for _, d in asked}, {False})
        self.assertEqual(p.u.record.trial["state"], "a_confirmed")

    def earlier(self, p, text):
        with open(os.path.join(p.home, u.EARLIER), "w") as f:
            f.write(text)

    def test_an_open_first_attempt_holds_everything_back(self):
        for text in ('{"schema": 1, "trial": {"state": "a_sent"}}', "{", '{"schema": 1}'):
            p = self.place()
            self.earlier(p, text)
            self.assertTrue(u.unfinished(p.home))
            u_ = p.open()
            seen = u_.look(p.signed_in(), p.team, p.iphone)
            asked = [c for c, _ in u_.plan_a(seen)]
            self.stops("first update trial", u_.begin, seen, asked)
            self.assertEqual(p.changes(), [])

    def test_an_ended_first_attempt_lets_this_one_start(self):
        for state in ("ended", "done"):
            p = self.place()
            self.earlier(p, '{"schema": 1, "trial": {"state": "%s"}}' % state)
            self.assertFalse(u.unfinished(p.home))
            p.send_a()
            self.assertEqual(p.changes(), ["addAppId", "downloadTeamProvisioningProfile"])
            self.assertTrue(os.path.exists(os.path.join(p.home, u.RECORD)))

    def test_it_waits_for_setups_unresolved_update(self):
        p = self.place()
        j = journal.Journal(p.home)
        j.keep_incident({"id": "incident-1", "kind": "update"})
        seen = p.open().look(p.signed_in(), p.team, p.iphone)
        self.assertIn("setup_waits", trial.problems(seen))
        self.stops("can't start", p.u.plan_a, seen)


if __name__ == "__main__":
    unittest.main()

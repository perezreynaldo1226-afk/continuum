"""The trial against the pretend Apple account and iPhone of world.py. Nothing is signed for a real phone, sent or installed."""

import json
import os
import plistlib
import subprocess
import sys
import tempfile
import unittest

import helpers
import world as w
from world import TEAM, UDID, World

import continuum_setup
from baristore.apple import portal
from baristore.device import session
from continuum_setup import Stop, apple, files, journal, ledger, probe, trial, trust

import trial_build                          # qualification/trial_app/build.py, copied here by run_installer_tests.py

NAME = trial.identifier(TEAM)
REAL = os.environ.get("TRIAL_IPA")          # The real unsigned package, where it could be built.


def make_package(path, info=None, more=(), program=None):
    root = "Payload/Trial.app/"
    entries = [(root + "Info.plist", plistlib.dumps(dict(trial_build.INFO, **(info or {}))), 0o644), (root + "PkgInfo", b"APPL????", 0o644),
               (root + "Trial", program or helpers.macho(0x4000), 0o755)] + list(more)
    helpers.make_ipa(path, entries)
    return path


class Place(World):
    """The world, with the trial switched on and a certificate whose key is here."""

    def __init__(self, certificate=True, registered=True, package=None):
        super().__init__()
        continuum_setup.TRIAL = True
        program_folder = self.home
        trial.program.folder = lambda: program_folder
        self.ipa = package or (REAL if REAL else make_package(os.path.join(self.home, "Trial-unsigned.ipa")))
        trial.PACKAGE = dict(zip(("size", "sha256"), trust.digest(self.ipa)))
        if certificate:
            key = portal.load_or_create_key()
            self.service.submitDevelopmentCSR({"csrContent": portal.build_csr(key), "machineId": "MACHINE"})
        if registered:
            self.service.devices.append(UDID)
        self.real_session = session.Session
        device = self.device
        session.Session = lambda record, where, identified: w.Session(record, device, identified)
        self.record.peer.public_key = b"k" * 32
        self.trial = None

    def close(self):
        session.Session = self.real_session
        continuum_setup.TRIAL = False
        if self.trial:
            self.trial.close()

    def open(self):
        if self.setup:
            self.setup.close()
            self.setup = None
        if self.trial:
            self.trial.close()
        self.trial = trial.Trial(self.home)
        return self.trial

    @property
    def iphone(self):
        return trial.TrialPhone(self.record, (session.LOOPBACK, session.PAIRING_PORT))

    @property
    def signed_in(self):
        return trial.guarded(apple.Account(self.service))

    def seen(self):
        t = self.open()
        return t.look(self.signed_in, self.team, self.iphone)

    def agree(self):
        t, account = self.open(), self.signed_in
        seen = t.look(account, self.team, self.iphone)
        t.begin(seen, [code for code, _ in t.plan(seen)])

    def go(self):
        t, account = self.open(), self.signed_in
        try:
            return t.run(account, self.team, self.iphone, self.ipa)
        except Stop as e:
            return "stop: " + str(e)

    def changes(self):
        return [c for c in self.service.calls if c not in trial.READS]


class Case(unittest.TestCase):
    def place(self, **more):
        p = Place(**more)
        self.addCleanup(p.close)
        return p


class Gate(unittest.TestCase):
    def test_off_even_when_live(self):
        """world.py switches LIVE on. The trial has its own switch."""
        self.assertTrue(continuum_setup.LIVE)
        self.assertFalse(continuum_setup.TRIAL)
        for f, a in ((trial.Trial, ("/nowhere",)), (trial.TrialPhone, (None, None)), (trial.sign_in, ("a", "b", None, None)),
                     (trial.main, (["inventory"],)), (trial.main, (["run", "x"],)), (trial.main, (["show"],))):
            with self.assertRaisesRegex(Stop, "test build"):
                f(*a)

    def test_off_in_a_fresh_process(self):
        code = ("import continuum_setup\nfrom continuum_setup import Stop, trial\nassert continuum_setup.TRIAL is False and trial.PACKAGE is None\n"
                "for f, a in ((trial.Trial, ('/x',)), (trial.TrialPhone, (None, None)), (trial.sign_in, ('a', 'b', None, None)), (trial.main, (['inventory'],))):\n"
                "    try:\n        f(*a)\n    except Stop as e:\n        assert 'test build' in str(e)\n        continue\n    raise SystemExit('open')\n"
                "assert trial.CHANGES == {'addAppId', 'downloadTeamProvisioningProfile'} and trial.BUDGET == {'app_ids': 1, 'devices': 0, 'certificates': 0}\n"
                "print('closed')\n")
        r = subprocess.run([sys.executable, "-B", "-c", code], capture_output=True, text=True)
        self.assertEqual((r.stdout, r.returncode), ("closed\n", 0), r.stderr[-600:])

    def test_same_name_as_the_build(self):
        self.assertEqual((trial.BASE, trial.CONTROL, trial.EXECUTABLE), (trial_build.IDENTIFIER, trial_build.CONTROL, trial_build.NAME))


class Trial(Case):
    def test_once_from_start_to_report(self):
        p = self.place()
        summary = trial.summary(p.seen())
        self.assertEqual(summary["problems"], [])
        self.assertEqual(p.changes(), [])
        p.agree()
        report = p.go()
        self.assertEqual(report["result"], "corroborated_by_ios_records", report)
        self.assertEqual({k: report[k] for k in ("install_answer", "app", "name_and_team", "permissions", "signer_name", "control_key", "marker",
                                                 "profile", "profiles_again", "profiles_of_the_test_app")},
                         {"install_answer": "installed", "app": "present", "name_and_team": "same", "permissions": "same", "signer_name": "same",
                          "control_key": "returned", "marker": "returned", "profile": "listed_and_same", "profiles_again": "same",
                          "profiles_of_the_test_app": 1})
        self.assertEqual(p.changes(), ["addAppId", "downloadTeamProvisioningProfile"])
        self.assertEqual((p.device.installs, list(p.device.apps)), (1, [NAME]))
        app = p.device.apps[NAME]
        self.assertEqual(app["Entitlements"], trial.entitlements(TEAM, NAME))
        self.assertNotIn(apple.GROUPS, app["Entitlements"])
        self.assertEqual(p.device.extensions, [])
        # Nothing of it left here or in the staging folder, and the App ID is settled in the shared ledger.
        self.assertFalse([n for n in os.listdir(p.home) if n.startswith("trial-staged-")])
        self.assertFalse([f for f in p.device.files if "trial-" in f])
        self.assertEqual(p.trial.ledger.open(), [])
        self.assertTrue(any(f["identifier"] == NAME for f in p.trial.ledger.record["found"]))
        kept = json.loads(files.read(os.path.join(p.home, trial.REPORT)))
        self.assertEqual(kept, report)
        text = json.dumps(report)
        for private in (TEAM, UDID, NAME, "MACHINE"):
            self.assertNotIn(private, text)
        # Again: only the report. Nothing is asked or installed.
        calls = list(p.service.calls)
        self.assertEqual(p.go(), report)
        self.assertEqual((p.changes(), p.device.installs), (["addAppId", "downloadTeamProvisioningProfile"], 1))
        self.assertEqual([c for c in p.service.calls[len(calls):] if c not in trial.READS], [])
        # And it is never started a second time.
        with self.assertRaisesRegex(Stop, "never started again"):
            p.agree()

    def test_signed_with_its_own_name_and_nothing_more(self):
        p = self.place()
        p.agree()
        p.go()
        t = p.trial.record.trial
        self.assertEqual(t["signed"]["unsigned"], trial.PACKAGE["sha256"])
        self.assertEqual(len(t["signed"]["cdhashes"]), 1)
        self.assertEqual(t["dispatched"], True)
        info = p.device.apps[NAME]
        self.assertEqual((info["CFBundleIdentifier"], info[trial.MARKER], info[trial.CONTROL]), (NAME, t["marker"], "present"))

    def test_only_two_changes_can_leave(self):
        p = self.place()
        account = p.signed_in
        for endpoint in ("submitDevelopmentCSR", "addDevice", "addApplicationGroup", "assignApplicationGroupToAppId", "updateAppId", "addAppId",
                         "downloadTeamProvisioningProfile"):
            with self.assertRaises(trial.Blocked):
                account.service.call(endpoint, TEAM, {})
        self.assertEqual(p.changes(), [])
        with self.assertRaises(trial.Blocked):
            account.guard.allow("addDevice")
        account.guard.allow("addAppId")
        account.service.call("addAppId", TEAM, {"identifier": "x.y", "name": "x"})
        with self.assertRaises(trial.Blocked):
            account.service.call("addAppId", TEAM, {"identifier": "x.z", "name": "x"})


class Phone(Case):
    def test_only_the_trials_questions(self):
        p = self.place()
        iphone = p.iphone
        for f in (iphone.read, lambda: iphone.add_profile(b"x"), lambda: iphone.give_pairing("h", [], None), lambda: iphone.take_back_pairing("h", [])):
            with self.assertRaises(trial.Blocked):
                f()
        self.assertEqual((p.device.sent, p.device.files), ([], {}))

    def test_only_a_pairing_that_proves_the_iphone(self):
        p = self.place()
        p.record.peer.public_key = None
        with self.assertRaisesRegex(Stop, "proves it"):
            p.iphone
        p.record.peer.public_key = b"k" * 32
        with self.assertRaisesRegex(Stop, "proves it"):
            trial.TrialPhone(p.record, ("192.168.1.2", session.PAIRING_PORT))


class Before(Case):
    """Whatever stands in the way, nothing is asked for and nothing is installed."""

    def stopped(self, p, word):
        self.assertIn(word, trial.problems(p.seen()))
        with self.assertRaisesRegex(Stop, "can't start: .*%s" % word):
            p.agree()
        self.assertEqual(p.trial.record.trial, None)
        self.assertEqual((p.changes(), p.device.installs), ([], 0))

    def test_no_certificate_with_its_key_here(self):
        p = self.place(certificate=False)
        self.stopped(p, "no_usable_certificate")
        self.assertNotIn("submitDevelopmentCSR", p.service.calls)

    def test_a_certificate_without_its_key_here(self):
        p = self.place(certificate=False)
        from cryptography.hazmat.primitives.asymmetric import rsa
        p.service.certs.append((w.issue(rsa.generate_private_key(65537, 2048).public_key()), "OTHER"))
        portal.load_or_create_key()
        self.stopped(p, "no_usable_certificate")

    def test_iphone_not_registered(self):
        p = self.place(registered=False)
        self.stopped(p, "device_not_registered")
        self.assertNotIn("addDevice", p.service.calls)

    def test_name_on_the_iphone(self):
        p = self.place()
        p.device.apps[NAME] = {"CFBundleIdentifier": NAME, "Path": "/x/Trial.app"}
        self.stopped(p, "name_on_phone")

    def test_name_on_the_account(self):
        p = self.place()
        p.service.apps[NAME] = set()
        self.stopped(p, "name_on_account")

    def test_no_app_id_left(self):
        p = self.place()
        for n in range(portal.FREE_APP_IDS):
            p.service.apps["some.app%d" % n] = set()
        self.stopped(p, "no_app_id_left")

    def test_three_apps_of_a_free_account(self):
        p = self.place()
        for n in range(3):
            p.device.apps["other.app%d" % n] = {"CFBundleIdentifier": "other.app%d" % n, "Entitlements": {"get-task-allow": True}}
        self.stopped(p, "three_apps")

    def test_an_unconfirmed_request_of_someone_else(self):
        p = self.place()
        p.open().ledger._save(lambda r: r["requests"].append({"team": TEAM, "identifier": "com.other", "askedAt": files.to_swift(files.now()),
                                                               "state": "unknown", "checks": 0}))
        self.stopped(p, "unconfirmed_request")

    def test_setup_has_an_attempt(self):
        p = self.place()
        j = journal.Journal(p.home)
        j._save(lambda r: r["asked"].update({"device:x": 1}))
        self.stopped(p, "setup_waits")

    def test_an_update_plan(self):
        p = self.place()
        p.open().ledger._save(lambda r: r["plans"].append({"flow": "update", "attempt": "6F9619FF-8B86-D011-B42D-00C04FC964FF", "team": TEAM,
                                                            "release": {"digest": "d", "publisher": "p", "sequence": 1}, "identifiers": ["a.b"]}))
        self.stopped(p, "another_plan")

    def test_not_agreed(self):
        p = self.place()
        t, account = p.open(), p.signed_in
        seen = t.look(account, p.team, p.iphone)
        with self.assertRaisesRegex(Stop, "Nothing was changed"):
            t.begin(seen, ["identity"])
        self.assertIn("wasn't agreed", p.go())
        self.assertEqual(p.changes(), [])

    def test_setup_and_trial_never_at_once(self):
        p = self.place()
        p.open()
        with self.assertRaisesRegex(Stop, "already running"):
            p.start()
        p.trial.close()
        p.trial = None
        p.start()
        with self.assertRaisesRegex(Stop, "already running"):
            trial.Trial(p.home)


class Package(Case):
    def refused(self, p, word):
        p.agree()
        self.assertIn(word, p.go())
        self.assertEqual((p.changes(), p.device.installs), ([], 0))

    def test_not_the_reviewed_package(self):
        p = self.place()
        trial.PACKAGE = dict(trial.PACKAGE, sha256="0" * 64)
        self.refused(p, "not the reviewed test package")

    def test_no_package_reviewed(self):
        p = self.place()
        trial.PACKAGE = None
        self.refused(p, "No test package was reviewed")

    def test_package_with_an_extension(self):
        home = tempfile.mkdtemp()
        path = make_package(os.path.join(home, "x.ipa"), more=[
            ("Payload/Trial.app/PlugIns/W.appex/Info.plist", plistlib.dumps({"CFBundleIdentifier": trial.BASE + ".W", "CFBundleExecutable": "W",
                                                                             "CFBundlePackageType": "XPC!"}), 0o644),
            ("Payload/Trial.app/PlugIns/W.appex/W", helpers.macho(0x4000), 0o755)])
        self.refused(self.place(package=path), "other parts")

    def test_package_with_another_name(self):
        path = make_package(os.path.join(tempfile.mkdtemp(), "x.ipa"), info={"CFBundleIdentifier": "com.kdt.livecontainer"})
        self.refused(self.place(package=path), "other parts")

    def test_package_that_asks_for_permissions(self):
        path = make_package(os.path.join(tempfile.mkdtemp(), "x.ipa"), program=w.program("x.y", True))
        self.refused(self.place(package=path), "asks for permissions")


class Unclear(Case):
    def test_app_id_answer_lost_after_it_was_made(self):
        p = self.place()
        p.agree()
        p.service.faults["addAppId"] = "lost"
        self.assertIn("didn't answer clearly", p.go())
        self.assertEqual(p.trial.ledger.open()[0]["identifier"], NAME)
        report = p.go()                     # Only its list is read: it is there.
        self.assertEqual(report["result"], "corroborated_by_ios_records")
        self.assertEqual(p.service.calls.count("addAppId"), 1)

    def test_app_id_answer_lost_and_not_made(self):
        p = self.place()
        p.agree()
        p.service.faults["addAppId"] = portal.PortalError("no answer")
        self.assertIn("didn't answer clearly", p.go())
        for _ in range(2):
            self.assertIn("hasn't confirmed", p.go())
        self.assertEqual((p.service.calls.count("addAppId"), p.device.installs), (1, 0))
        self.assertNotIn("downloadTeamProvisioningProfile", p.service.calls)

    def test_app_id_request_never_left(self):
        p = self.place()
        p.agree()
        p.service.faults["addAppId"] = w.NotWritten("refused before")
        self.assertIn("Nothing was asked", p.go())
        self.assertEqual(p.trial.record.trial["app_id"], "notSent")
        self.assertEqual(p.go()["result"], "corroborated_by_ios_records")
        self.assertEqual(len(p.service.apps), 1)

    def test_profile_answer_lost(self):
        p = self.place()
        p.agree()
        p.service.faults["downloadTeamProvisioningProfile"] = "lost"
        self.assertIn("didn't send the profile", p.go())
        self.assertIn("answer was lost", p.go())
        self.assertEqual((p.service.calls.count("downloadTeamProvisioningProfile"), p.device.installs), (1, 0))

    def test_profile_with_shared_storage(self):
        p = self.place()
        p.agree()
        real = p.service.downloadTeamProvisioningProfile
        p.service.downloadTeamProvisioningProfile = lambda body: {"provisioningProfile": {"encodedProfile": w.profile(
            TEAM, NAME, [c for c, _ in p.service.certs], p.service.devices, ["group.x"], 7)}}
        self.assertIn("doesn't fit the test app alone", p.go())
        p.service.downloadTeamProvisioningProfile = real
        self.assertEqual(p.device.installs, 0)

    def test_install_without_an_answer(self):
        p = self.place()
        p.agree()
        p.device.faults["never"] = True
        report = p.go()
        self.assertEqual((report["install_answer"], p.device.installs), ("no_answer", 1))
        self.assertTrue(p.trial.record.trial["dispatched"])
        self.assertEqual(p.go(), report)
        self.assertEqual(p.device.installs, 1)

    def test_install_refused(self):
        p = self.place()
        p.agree()
        p.device.faults["refuse"] = True
        report = p.go()
        self.assertEqual((report["install_answer"], report["app"], report["result"]), ("refused", "missing", None))
        self.assertEqual(p.go(), report)
        self.assertEqual(p.device.installs, 1)

    def test_the_name_comes_in_the_meantime(self):
        p = self.place()
        p.agree()
        real = trial.TrialPhone.upload

        def upload(self, *a):
            p.device.apps[NAME] = {"CFBundleIdentifier": NAME}
            return real(self, *a)
        trial.TrialPhone.upload = upload
        try:
            self.assertIn("Nothing is installed over it", p.go())
        finally:
            trial.TrialPhone.upload = real
        self.assertEqual(p.device.installs, 0)
        self.assertFalse(p.trial.record.trial["dispatched"])

    def test_ios_updated_in_the_meantime(self):
        p = self.place()
        p.agree()
        p.device.build = "24C200"
        self.assertIn("another iOS version", p.go())
        self.assertEqual(p.changes(), [])

    def test_no_profiles_listed(self):
        """What the diagnostic saw. Evidence for this configuration only."""
        p = self.place()
        p.agree()
        p.device.answers["CopyAll"] = {"Status": 0, "Payload": []}
        report = p.go()
        self.assertEqual((report["profile"], report["profiles_again"], report["result"]), ("not_listed", "same", None))

    def test_a_profile_list_that_can_not_be_read(self):
        p = self.place()
        p.agree()
        p.device.answers["CopyAll"] = {"Status": 0, "Payload": "?"}
        report = p.go()
        self.assertEqual((report["profile"], report["profiles_again"], report["result"]), ("unreadable", "unreadable", None))


@unittest.skipUnless(REAL, "the real unsigned package is built only where swiftc has the iOS SDK; run_installer_tests.py says which")
class RealPackage(Case):
    def test_signs_and_checks_the_built_app(self):
        p = self.place()
        self.assertEqual(p.ipa, REAL)
        p.agree()
        self.assertEqual(p.go()["result"], "corroborated_by_ios_records")


if __name__ == "__main__":
    unittest.main()

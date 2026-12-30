"""The trial against the pretend Apple account and iPhone of world.py. Nothing is signed for a real phone, sent or installed."""

import hashlib
import json
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
import uuid

import helpers
import world as w
from world import DAY, TEAM, UDID, World

import continuum_setup
from baristore.apple import portal
from baristore.device import session
from continuum_setup import Stop, apple, files, journal, ledger, probe, trial, trust

import trial_build                          # qualification/trial_app/build.py, copied here by run_installer_tests.py

NAME = trial.identifier(TEAM)
HOST_UUID = session.host_uuid
REAL = os.environ.get("TRIAL_IPA")          # The real unsigned package, where it could be built.


def make_package(path, info=None, more=(), program=None):
    root = "Payload/Trial.app/"
    entries = [(root + "Info.plist", plistlib.dumps(dict(trial_build.INFO, **(info or {}))), 0o644), (root + "PkgInfo", b"APPL????", 0o644),
               (root + "Trial", program or helpers.macho(0x4000), 0o755)] + list(more)
    helpers.make_ipa(path, entries)
    return path


def snapshot(folder):
    out = {}
    for d, _, names in os.walk(folder):
        for f in names:
            with open(os.path.join(d, f), "rb") as data:
                out[os.path.relpath(os.path.join(d, f), folder)] = hashlib.sha256(data.read()).hexdigest()
    return out


class Place(World):
    """The world as a-Shell has it after the two diagnostics: Documents/.continuum-setup, which has nothing yet, and beside it
    Documents/.continuum-diagnostic/tools with the pairing. The trial switched on, and a certificate whose key is here."""

    def __init__(self, certificate=True, registered=True, package=None):
        super().__init__()
        self.setup.close()
        self.setup = None
        self.documents = tempfile.mkdtemp(prefix="documents-")
        self.home = os.path.join(self.documents, ".continuum-setup")
        os.makedirs(self.home)
        os.environ["BARISTORE_HOME"] = os.path.join(self.home, "tools")
        continuum_setup.TRIAL = True
        home = self.home
        self.real_folder, trial.program.folder = trial.program.folder, lambda: home
        tools = os.path.join(self.documents, ".continuum-diagnostic", "tools")
        os.makedirs(tools)
        self.record.peer.public_key = b"k" * 32
        self.host = uuid.uuid4()
        files.write(os.path.join(tools, "pairing.plist"), self.record.to_xml())
        files.write(os.path.join(tools, "host-uuid"), str(self.host).encode())
        files.write(os.path.join(tools, "baristore.log"), b"the log of the diagnostics\n")
        self.diagnostics = snapshot(os.path.dirname(tools))
        self.ipa = package or (REAL if REAL else make_package(os.path.join(self.documents, "Trial-unsigned.ipa")))
        trial.PACKAGE = dict(zip(("size", "sha256"), trust.digest(self.ipa)))
        if certificate:
            key = portal.load_or_create_key()
            self.service.submitDevelopmentCSR({"csrContent": portal.build_csr(key), "machineId": "MACHINE"})
        if registered:
            self.service.devices.append(UDID)
        self.real_session, device, self.handshakes = session.Session, self.device, []

        def opened(record, where, identified):
            self.handshakes.append((record.to_xml(), where, identified, session.host_uuid()))
            return w.Session(record, device, identified)
        session.Session = opened
        self.trial, self.signed = None, None

    def close(self):
        session.Session = self.real_session
        trial.program.folder = self.real_folder
        continuum_setup.TRIAL = False
        if self.trial:
            self.trial.close()
        if self.setup:
            self.setup.close()
        shutil.rmtree(self.documents, ignore_errors=True)

    def open(self):
        """As if the program was started again."""
        if self.trial:
            self.trial.close()
        self.trial = trial.Trial(self.home)
        return self.trial

    @property
    def iphone(self):
        return trial.TrialPhone(trial.Pairing(trial.diagnostic()), (session.LOOPBACK, session.PAIRING_PORT))

    def signed_in(self):
        account = trial.guarded(apple.Account(self.service))
        trial.choose(account, lambda teams: teams[0])
        return account

    def seen(self):
        return self.open().look(self.signed_in(), self.team, self.iphone)

    def agree(self):
        """`trial run` up to the yes."""
        t, self.signed = self.open(), self.signed_in()
        seen = t.look(self.signed, self.team, self.iphone)
        t.begin(seen, [code for code, _ in t.plan(seen)])

    def go(self, phone_=None):
        """The same run, after the yes."""
        try:
            return self.trial.run(self.signed, self.team, phone_ or self.iphone, self.ipa)
        except Stop as e:
            return "stop: " + str(e)
        except Exception as e:              # Whatever ended it: a later run only reads.
            return "stop: %r" % e

    def later(self, phone=True, account=True):
        """`trial look`, in a new run."""
        t = self.open()
        try:
            return t.observe(self.signed_in() if account else None, self.team, self.iphone if phone else None)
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
        """world.py switches LIVE on. The trial has its own switch. On this branch only the inventory is on."""
        self.assertTrue(continuum_setup.LIVE)
        self.assertEqual((continuum_setup.TRIAL, continuum_setup.TRIAL_INVENTORY), (False, True))
        for f, a in ((trial.main, (["run", "x"],)), (trial.main, (["look"],)), (trial.main, (["show"],)),
                     (trial.Trial.plan, (None, None)), (trial.Trial.begin, (None, None, None)), (trial.Trial.run, (None, None, None, None, None)),
                     (trial.Trial.observe, (None,)), (trial.Guard.allow, (None, "addAppId", "T", {})), (trial.TrialPhone.upload, (None,)),
                     (trial.TrialPhone.install, (None,)), (trial.TrialPhone.remove, (None,))):
            with self.assertRaisesRegex(Stop, "test build"):
                f(*a)

    def test_off_in_a_fresh_process(self):
        code = ("import continuum_setup\nfrom continuum_setup import Stop, trial\nassert continuum_setup.TRIAL is False and continuum_setup.TRIAL_INVENTORY is True and trial.PACKAGE is None\n"
                "for f, a in ((trial.main, (['run', 'x'],)), (trial.main, (['look'],)), (trial.Trial.run, (None,) * 5), (trial.Trial.begin, (None,) * 3),\n"
                "             (trial.Guard.allow, (None, 'addAppId', 'T', {})), (trial.TrialPhone.upload, (None,)), (trial.TrialPhone.install, (None,))):\n"
                "    try:\n        f(*a)\n    except Stop as e:\n        assert 'test build' in str(e)\n        continue\n    raise SystemExit('open')\n"
                "assert trial.CHANGES == {'addAppId', 'downloadTeamProvisioningProfile'} and trial.BUDGET == {'app_ids': 1, 'devices': 0, 'certificates': 0}\n"
                "print('closed')\n")
        r = subprocess.run([sys.executable, "-B", "-c", code], capture_output=True, text=True)
        self.assertEqual((r.stdout, r.returncode), ("closed\n", 0), r.stderr[-600:])

    def test_inventory_alone(self):
        """TRIAL_INVENTORY opens the reading, and nothing that leads to a change, even with a certificate that could be used."""
        p = Place()
        self.addCleanup(p.close)
        kept = continuum_setup.TRIAL_INVENTORY
        continuum_setup.TRIAL, continuum_setup.TRIAL_INVENTORY = False, True
        self.addCleanup(setattr, continuum_setup, "TRIAL_INVENTORY", kept)
        seen = p.seen()
        self.assertEqual(trial.summary(seen)["problems"], [])
        self.assertEqual(set(p.service.calls), set(trial.READS))
        t, account = p.trial, p.signed_in()
        for f, a in ((t.plan, (seen,)), (t.begin, (seen, [])), (t.run, (account, p.team, p.iphone, p.ipa)), (t.observe, ()),
                     (account.guard.allow, ("addAppId", TEAM, trial.app_id_body(NAME))), (trial.main, (["run", "x"],)), (trial.main, (["look"],))):
            with self.assertRaisesRegex(Stop, "test build"):
                f(*a)
        iphone = p.iphone
        for f, a in ((iphone.upload, (p.ipa, "x", trust.digest(p.ipa), lambda *a: None)), (iphone.install, ("/PublicStaging/x.ipa", lambda: None)),
                     (iphone.remove, (["x"],))):
            with self.assertRaisesRegex(Stop, "test build"):
                f(*a)
        self.assertEqual((p.changes(), p.device.installs, p.device.files, p.device.sent, t.record.trial), ([], 0, {}, [], None))
        self.assertFalse(os.path.exists(os.path.join(p.home, trial.RECORD)))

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
        self.assertEqual(p.device.extensions, [])
        # The answer was certain, so neither the signed package nor its upload is left. The App ID is settled in the shared ledger.
        self.assertFalse([n for n in os.listdir(p.home) if n.startswith("trial-staged-")])
        self.assertFalse([f for f in p.device.files if "trial-" in f])
        self.assertEqual(p.trial.ledger.open(), [])
        self.assertTrue(any(f["identifier"] == NAME for f in p.trial.ledger.record["found"]))
        self.assertEqual(files.loads(files.read(os.path.join(p.home, trial.REPORT))), report)
        text = str(report)
        for private in (TEAM, UDID, NAME, "MACHINE"):
            self.assertNotIn(private, text)
        # Later: only the report. Nothing is asked or installed, and the trial is never started again.
        calls = len(p.service.calls)
        self.assertEqual(p.later(), report)
        self.assertEqual((set(p.service.calls[calls:]), p.device.installs), ({"listTeams"}, 1))
        self.assertIn("only once", p.go())
        with self.assertRaisesRegex(Stop, "never started again"):
            p.agree()

    def test_signed_with_its_own_name_and_nothing_more(self):
        p = self.place()
        p.agree()
        p.go()
        t = p.trial.record.trial
        self.assertEqual((t["signed"]["unsigned"], len(t["signed"]["cdhashes"]), t["dispatched"], t["ended"]),
                         (trial.PACKAGE["sha256"], 1, True, "dispatched"))
        info = p.device.apps[NAME]
        self.assertEqual((info["CFBundleIdentifier"], info[trial.MARKER], info[trial.CONTROL]), (NAME, t["marker"], "present"))


class Pairing(Case):
    """The one of the diagnostics, only read. Sign-in and key are Setup's."""

    def test_the_pairing_of_the_diagnostics(self):
        p = self.place()
        p.agree()
        p.go()
        self.assertTrue(p.handshakes)
        for xml, where, identified, host in p.handshakes:
            self.assertEqual((xml, where, identified, host), (p.record.to_xml(), (session.LOOPBACK, session.PAIRING_PORT), True, p.host.bytes))
        # Nothing was written, changed or added beside the diagnostics. Setup's folder has no pairing.
        self.assertEqual(snapshot(os.path.join(p.documents, ".continuum-diagnostic")), p.diagnostics)
        self.assertFalse(os.path.exists(os.path.join(p.home, "tools", "pairing.plist")))
        self.assertIs(session.host_uuid, HOST_UUID)

    def test_missing_or_unproven_pairing(self):
        p = self.place()
        tools = trial.diagnostic()
        os.remove(os.path.join(tools, "host-uuid"))
        with self.assertRaisesRegex(Stop, "isn't there"):
            p.iphone
        files.write(os.path.join(tools, "host-uuid"), str(p.host).encode())
        p.record.peer.public_key = b""
        files.write(os.path.join(tools, "pairing.plist"), p.record.to_xml())
        with self.assertRaisesRegex(Stop, "can't prove"):
            p.iphone
        self.assertEqual(p.handshakes, [])

    def test_only_loopback(self):
        self.place()
        with self.assertRaisesRegex(Stop, "proves it"):
            trial.TrialPhone(trial.Pairing(trial.diagnostic()), ("192.168.1.2", session.PAIRING_PORT))

    def test_found_as_the_diagnostics_did(self):
        p = self.place()
        asked = []
        real = probe.loops, probe.find
        probe.loops = lambda limit: asked.append("loops") or True
        probe.find = lambda limit: asked.append("find") or (session.LOOPBACK, 49999)
        try:
            phone_ = trial.connect(lambda *a: None)
        finally:
            probe.loops, probe.find = real
        self.assertEqual((asked, p.handshakes[-1][1]), (["loops", "find"], (session.LOOPBACK, 49999)))
        self.assertIsInstance(phone_, trial.TrialPhone)

    def test_no_key_is_made(self):
        p = self.place(certificate=False)
        tools = os.path.join(p.home, "tools")
        before = snapshot(tools)
        self.assertEqual(trial.summary(p.seen())["usable_certificate"], False)
        self.assertEqual(snapshot(tools), before)
        self.assertIsNone(portal.load_key())

    def test_only_the_trials_questions(self):
        p = self.place()
        iphone = p.iphone
        for f in (iphone.read, lambda: iphone.add_profile(b"x"), lambda: iphone.give_pairing("h", [], None), lambda: iphone.take_back_pairing("h", [])):
            with self.assertRaises(trial.Blocked):
                f()
        self.assertEqual((p.device.sent, p.device.files), ([], {}))


class Guard(Case):
    """Before any byte leaves: the team that was chosen, the test app's App ID, and that one profile."""

    def blocked(self, account, *call):
        before = len(self.p.service.calls)
        with self.assertRaises(trial.Blocked):
            account.service.call(*call)
        self.assertEqual(self.p.service.calls[before:], [])

    def test_only_the_permitted_request(self):
        self.p = p = self.place()
        account = trial.guarded(apple.Account(p.service))
        self.blocked(account, "listAppIds", TEAM)               # No team chosen yet.
        trial.choose(account, lambda teams: teams[0])
        for endpoint in ("submitDevelopmentCSR", "addDevice", "addApplicationGroup", "assignApplicationGroupToAppId", "updateAppId", "addAppId",
                         "downloadTeamProvisioningProfile"):
            self.blocked(account, endpoint, TEAM, {})
        self.blocked(account, "listAppIds", "OTHERTEAM")
        self.blocked(account, "listAppIds", TEAM, {"x": 1})
        self.blocked(account, "listTeams", TEAM)
        self.blocked(account, "listAppIds", TEAM, None, True)
        for endpoint in ("addDevice", "submitDevelopmentCSR"):
            with self.assertRaises(trial.Blocked):
                account.guard.allow(endpoint, TEAM, {})
        with self.assertRaises(trial.Blocked):
            account.guard.allow("addAppId", "OTHERTEAM", trial.app_id_body(NAME))
        account.guard.allow("addAppId", TEAM, trial.app_id_body(NAME))
        self.blocked(account, "addAppId", TEAM, trial.app_id_body("com.other.app"))
        account.guard.allow("addAppId", TEAM, trial.app_id_body(NAME))
        self.blocked(account, "addAppId", "OTHERTEAM", trial.app_id_body(NAME))
        account.guard.allow("addAppId", TEAM, trial.app_id_body(NAME))
        self.blocked(account, "downloadTeamProvisioningProfile", TEAM, {"appIdId": "id-" + NAME})
        # Through BariStore's own call, as the trial makes it: exactly the body that was permitted, once.
        account.guard.allow("addAppId", TEAM, trial.app_id_body(NAME))
        account.ask_app_id(p.team, NAME)
        self.assertEqual(p.changes(), ["addAppId"])
        with self.assertRaises(ledger.NotSent):             # The guard's refusal, as Setup's account names it: nothing left.
            account.ask_app_id(p.team, NAME)
        self.assertEqual(p.changes(), ["addAppId"])
        account.guard.allow("downloadTeamProvisioningProfile", TEAM, {"appIdId": "id-" + NAME})
        self.blocked(account, "downloadTeamProvisioningProfile", TEAM, {"appIdId": "id-com.other.app"})
        with self.assertRaises(trial.Blocked):
            account.guard.bind("OTHERTEAM")

    def test_inventory_reads_only(self):
        self.p = p = self.place()
        p.seen()
        self.assertEqual(set(p.service.calls), set(trial.READS))
        self.assertEqual((p.device.installs, p.device.sent, p.device.files), (0, [], {}))


class CertificateList(Case):
    """What the inventory says about each certificate: fixed words and dates only."""

    def listed(self, p, extra):
        real = p.service.listAllDevelopmentCerts
        p.service.listAllDevelopmentCerts = lambda body: (lambda r: dict(r, certificates=[dict(c, **extra.get(n, {})) for n, c in enumerate(r["certificates"])]))(real(body))

    def test_words_and_dates_only(self):
        p = self.place()                        # One certificate whose key is here (Place), and one made elsewhere.
        other = w.issue(w.helpers_key().public_key(), called="Rey Example")
        p.service.certs.append((other, "ELSEWHERE"))
        self.listed(p, {0: {"machineName": "BariStore", "serialNumber": "1A2B3C"}, 1: {"machineName": "Rey's MacBook", "serialNumber": "4D5E6F"}})
        summary = trial.summary(p.seen())
        found = summary["certificate_list"]
        self.assertEqual(found["key_file"], "here")
        self.assertEqual(sorted((c["kind"], c["made_by"], c["works_now"], c["key_here"]) for c in found["certificates"]),
                         [("Apple Development", "BariStore", True, True), ("Apple Development", "other", True, False)])
        for c in found["certificates"]:
            self.assertRegex(c["valid_from"], r"^\d{4}-\d{2}-\d{2}$")
            self.assertRegex(c["valid_until"], r"^\d{4}-\d{2}-\d{2}$")
        text = json.dumps(summary)
        for private in (TEAM, UDID, "MACHINE", "ELSEWHERE", "Rey", "MacBook", "1A2B3C", "4D5E6F", "Test"):
            self.assertNotIn(private, text)
        self.assertEqual(set(p.service.calls), set(trial.READS))

    def test_unknown_kind_expired_and_unreadable(self):
        p = self.place(certificate=False)
        name = "Developer ID Application: Someone"
        old = w.issue(w.helpers_key().public_key(), days=1, called="x")
        p.service.certs.append((old, "M"))
        real = p.service.listAllDevelopmentCerts
        p.service.listAllDevelopmentCerts = lambda body: (lambda r: dict(r, certificates=r["certificates"] + [{"certContent": b"junk", "machineId": "M"}]))(real(body))
        w.Clock.shift = 3 * DAY
        self.addCleanup(setattr, w.Clock, "shift", 0)
        found = trial.certificate_list(p.signed_in(), p.team, files.now())
        self.assertEqual(found["key_file"], "none")
        self.assertEqual(sorted((c["kind"], c["works_now"], c["key_here"]) for c in found["certificates"]),
                         [("Apple Development", False, False), ("unreadable", False, False)])
        self.assertFalse(os.path.lexists(os.path.join(p.home, "tools", "signing-key.der")))        # No key is made by reading.
        self.assertNotIn(name, json.dumps(found))

    def test_a_damaged_key_file_is_said_not_read_as_a_key(self):
        p = self.place(certificate=False)
        os.makedirs(os.path.join(p.home, "tools"), exist_ok=True)
        files.write(os.path.join(p.home, "tools", "signing-key.der"), b"not a key")
        self.assertEqual(trial.certificate_list(p.signed_in(), p.team, files.now())["key_file"], "unreadable")
        self.assertEqual(open(os.path.join(p.home, "tools", "signing-key.der"), "rb").read(), b"not a key")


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

    def test_a_certificate_without_its_key_here(self):
        p = self.place(certificate=False)
        from cryptography.hazmat.primitives.asymmetric import rsa
        p.service.certs.append((w.issue(rsa.generate_private_key(65537, 2048).public_key()), "OTHER"))
        portal.load_or_create_key()
        self.stopped(p, "no_usable_certificate")

    def test_iphone_not_registered(self):
        p = self.place(registered=False)
        self.stopped(p, "device_not_registered")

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
        journal.Journal(p.home)._save(lambda r: r["asked"].update({"device:x": 1}))
        self.stopped(p, "setup_waits")

    def test_an_update_plan(self):
        p = self.place()
        p.open().ledger._save(lambda r: r["plans"].append({"flow": "update", "attempt": "6F9619FF-8B86-D011-B42D-00C04FC964FF", "team": TEAM,
                                                            "release": {"digest": "d", "publisher": "p", "sequence": 1}, "identifiers": ["a.b"]}))
        self.stopped(p, "another_plan")

    def test_not_agreed(self):
        p = self.place()
        t, account = p.open(), p.signed_in()
        seen = t.look(account, p.team, p.iphone)
        with self.assertRaisesRegex(Stop, "Nothing was changed"):
            t.begin(seen, ["identity"])
        self.assertEqual(t.record.trial, None)
        self.assertEqual(p.changes(), [])

    def test_the_plan_shows_what_it_rests_on(self):
        p = self.place()
        seen = p.seen()
        lines = dict(p.trial.plan(seen))
        self.assertIn("10 App IDs are left; afterwards 9", lines["app-id"])
        self.assertIn("1 valid certificates", lines["certificate"])
        self.assertIn("whose key is here", lines["certificate"])
        self.assertIn("0 developer-signed apps", lines["install"])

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


class Changed(Case):
    """After the yes, before anything is asked: what was agreed has to be what is there."""

    def nothing_asked(self, p, answer, word):
        self.assertIn(word, answer)
        self.assertEqual((p.changes(), p.device.installs, p.trial.record.trial["ended"]), ([], 0, "stopped"))
        self.assertIn("only once", p.go())

    def test_restart_after_the_yes(self):
        p = self.place()
        p.agree()
        p.device.restart()
        self.nothing_asked(p, p.go(), "restarted")

    def test_ios_updated_after_the_yes(self):
        p = self.place()
        p.agree()
        p.device.build = "24C200"
        self.nothing_asked(p, p.go(), "another iOS version")

    def test_app_ids_used_up_after_the_yes(self):
        p = self.place()
        p.agree()
        p.service.apps["some.other"] = set()
        self.nothing_asked(p, p.go(), "Something changed")

    def test_another_certificate_after_the_yes(self):
        p = self.place()
        p.agree()
        from cryptography.hazmat.primitives.asymmetric import rsa
        p.service.certs.append((w.issue(rsa.generate_private_key(65537, 2048).public_key()), "OTHER"))
        self.nothing_asked(p, p.go(), "Something changed")

    def test_restart_after_the_app_id(self):
        """The connection of one start ends with it: the next request to the iPhone, before the profile is asked for, fails."""
        p = self.place()
        p.agree()
        real = p.service.addAppId

        def made(body):
            answer = real(body)
            p.device.restart()
            p.device.faults["open"] = 1
            return answer
        p.service.addAppId = made
        self.assertIn("stop", p.go())
        self.assertEqual((p.changes(), p.device.installs, p.trial.record.trial["ended"]), (["addAppId"], 0, "stopped"))
        self.assertEqual(p.later()["app_id"], "present")
        self.assertEqual((p.changes(), p.device.installs), (["addAppId"], 0))
        self.assertIn("only once", p.go())

    def test_restart_before_reading_back(self):
        p = self.place()
        p.agree()
        p.device.faults["never"] = True
        real = trial.Trial.finish
        trial.Trial.finish = lambda self, phone_: "not read"        # As if the run ended right after the request.
        try:
            self.assertEqual(p.go(), "not read")
        finally:
            trial.Trial.finish = real
        p.device.restart()
        self.assertIn("restarted", p.later())
        self.assertEqual(p.device.installs, 1)
        self.assertFalse(os.path.exists(os.path.join(p.home, trial.REPORT)))


class Once(Case):
    """An interruption at any step ends the trial there: a later run only reads, and never takes the next step."""

    def only_reading_later(self, p, installs=0):
        changes = p.changes()
        for _ in range(2):
            p.later()
            self.assertEqual((p.changes(), p.device.installs), (changes, installs))
        self.assertIn("only once", p.go())
        with self.assertRaisesRegex(Stop, "never started again"):
            p.agree()

    def test_app_id_answer_lost_after_it_was_made(self):
        p = self.place()
        p.agree()
        p.service.faults["addAppId"] = "lost"
        self.assertIn("didn't answer clearly", p.go())
        self.assertEqual(p.trial.ledger.open()[0]["identifier"], NAME)
        found = p.later()                   # Only Apple's list is read: it is there, and settled in the ledger.
        self.assertEqual((found["state"], found["app_id"], found["profile"]), ("ended_before_install", "present", "not_asked"))
        self.assertEqual(p.trial.ledger.open(), [])
        self.only_reading_later(p)
        self.assertNotIn("downloadTeamProvisioningProfile", p.service.calls)

    def test_app_id_answer_lost_and_not_made(self):
        p = self.place()
        p.agree()
        p.service.faults["addAppId"] = portal.PortalError("no answer")
        self.assertIn("didn't answer clearly", p.go())
        self.assertEqual(p.later()["app_id"], "asked")
        self.assertEqual(p.trial.ledger.open()[0]["identifier"], NAME)       # Still reserved, for everyone.
        self.only_reading_later(p)
        self.assertEqual(p.service.calls.count("addAppId"), 1)

    def test_a_look_needs_the_account_for_an_unconfirmed_app_id(self):
        p = self.place()
        p.agree()
        p.service.faults["addAppId"] = portal.PortalError("no answer")
        p.go()
        self.assertIn("Sign in", p.later(account=False))

    def test_app_id_request_that_never_left(self):
        p = self.place()
        p.agree()
        p.service.faults["addAppId"] = w.NotWritten("refused before")
        self.assertIn("ends here", p.go())
        self.assertEqual(p.trial.record.trial["app_id"], "notSent")
        self.only_reading_later(p)
        self.assertEqual(p.service.apps, {})

    def test_profile_answer_lost(self):
        p = self.place()
        p.agree()
        p.service.faults["downloadTeamProvisioningProfile"] = "lost"
        self.assertIn("didn't send the profile", p.go())
        self.assertEqual(p.later()["profile"], "asked")
        self.only_reading_later(p)
        self.assertEqual(p.service.calls.count("downloadTeamProvisioningProfile"), 1)

    def test_profile_with_shared_storage(self):
        p = self.place()
        p.agree()
        p.service.downloadTeamProvisioningProfile = lambda body: {"provisioningProfile": {"encodedProfile": w.profile(
            TEAM, NAME, [c for c, _ in p.service.certs], p.service.devices, ["group.x"], 7)}}
        self.assertIn("doesn't fit the test app alone", p.go())
        self.only_reading_later(p)

    def test_upload_cut_off(self):
        p = self.place()
        p.agree()
        p.device.faults["upload"] = True
        self.assertIn("stop", p.go())
        t = p.trial.record.trial
        self.assertEqual((len(t["uploads"]), t["remote"], t["dispatched"]), (1, None, False))
        # What may have arrived stays, here and on the iPhone: whether it is whole is not known.
        self.assertTrue([f for f in p.device.files if t["uploads"][0] in f])
        self.assertTrue(os.path.exists(p.trial.staged(t["uploads"][0])))
        self.assertEqual(p.later()["uploads"], 1)
        self.only_reading_later(p)

    def test_install_without_an_answer(self):
        p = self.place()
        p.agree()
        p.device.faults["never"] = True
        report = p.go()
        self.assertEqual((report["install_answer"], p.device.installs), ("no_answer", 1))
        t = p.trial.record.trial
        # Unclear: the package stays, here and on the iPhone.
        self.assertTrue(os.path.exists(p.trial.staged(t["uploads"][0])))
        self.assertTrue([f for f in p.device.files if t["uploads"][0] in f])
        self.assertEqual(p.later(), report)
        self.only_reading_later(p, installs=1)

    def test_install_refused(self):
        p = self.place()
        p.agree()
        p.device.faults["refuse"] = True
        report = p.go()
        self.assertEqual((report["install_answer"], report["app"], report["result"]), ("refused", "missing", None))
        self.only_reading_later(p, installs=1)

    def test_stopped_while_reading_back(self):
        p = self.place()
        p.agree()
        real = trial.read_back

        def cut(*a):
            raise OSError("closed")
        trial.read_back = cut
        try:
            self.assertIn("OSError", p.go())
        finally:
            trial.read_back = real
        self.assertEqual(p.device.installs, 1)
        self.assertEqual(p.later()["install_answer"], "installed")      # Read back later, at the same start.
        self.only_reading_later(p, installs=1)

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
        self.assertEqual((p.device.installs, p.trial.record.trial["dispatched"]), (0, False))
        self.only_reading_later(p)

    def test_no_profiles_listed(self):
        """What the diagnostic saw. Evidence for this configuration only."""
        p = self.place()
        p.agree()
        p.device.answers["CopyAll"] = {"Status": 0, "Payload": []}
        report = p.go()
        self.assertEqual((report["profile"], report["profiles_again"], report["result"]), ("not_listed", "same", None))

    def test_markers_that_say_otherwise(self):
        """A key that iOS tells, but with another value, speaks against the installation. One it doesn't tell leaves it open."""
        for key, value, word in ((trial.MARKER, "trial-someone-else", "different"), (trial.CONTROL, "absent", "different"),
                                 (trial.MARKER, None, "missing"), (trial.CONTROL, None, "missing")):
            p = self.place()
            p.agree()
            real = trial.TrialPhone.test_app

            def told(self, name, key=key, value=value):
                app = real(self, name)
                if app is not None:
                    app = {k: v for k, v in app.items() if k != key}
                    if value is not None:
                        app[key] = value
                return app
            trial.TrialPhone.test_app = told
            try:
                report = p.go()
            finally:
                trial.TrialPhone.test_app = real
            field = "marker" if key == trial.MARKER else "control_key"
            self.assertEqual((report[field], report["result"]), (word, None if word == "different" else "corroborated_by_ios_records"), key)
            p.close()

    def test_a_profile_list_that_can_not_be_read(self):
        p = self.place()
        p.agree()
        p.device.answers["CopyAll"] = {"Status": 0, "Payload": "?"}
        report = p.go()
        self.assertEqual((report["profile"], report["profiles_again"], report["result"]), ("unreadable", "unreadable", None))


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
        path = make_package(os.path.join(tempfile.mkdtemp(), "x.ipa"), more=[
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


@unittest.skipUnless(REAL, "the real unsigned package is built only where swiftc has the iOS SDK; run_installer_tests.py says which")
class RealPackage(Case):
    def test_signs_and_checks_the_built_app(self):
        p = self.place()
        self.assertEqual(p.ipa, REAL)
        p.agree()
        self.assertEqual(p.go()["result"], "corroborated_by_ios_records")


if __name__ == "__main__":
    unittest.main()

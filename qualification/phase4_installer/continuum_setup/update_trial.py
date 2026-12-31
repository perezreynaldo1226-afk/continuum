"""python3 -m continuum_setup.update_trial inventory | install-a PACKAGE | confirm-a | install-b PACKAGE | confirm-b | look | show  [--anisette=…]

Whether a newer version, put over an installed one, keeps that app's data (qualification/UPDATE_TRIAL.md). Not Continuum:
a separate test app (trial_app/update_main.swift) with a name no other app has, one part, no shared storage. Version A writes
one check value, a random number that is no secret, into its Documents and its own keychain; version B, installed over A
with the same name, team, certificate and profile, only reads it. Switched off by its own switch, UPDATE_TRIAL.

What it asks for, all of it: one App ID and one profile, for A. B is signed with A's profile and the same certificate, so it
asks Apple for nothing, and needs no sign-in. Each request to the iPhone is written down first and sent once. The owner opens
each version and types the codes it shows; Setup reads the Documents file itself, read only, and only of the test app. No
step is repeated by itself; anything interrupted, refused or unclear ends that step, and later runs only look. While a trial
is not finished, Setup starts nothing (`unfinished`), and the trial starts nothing while Setup has something open."""

import base64
import hashlib
import json
import os
import plistlib
import re
import sys
import uuid
import zipfile

from baristore import der
from baristore.apple import portal
from baristore.device import services
from baristore.sign import bundle, codesign

from . import Stop, __main__ as program, apple, files, journal, ledger as l, package, phone, probe, trial, trust, verify

BASE = "continuum.qualification.update2"
EXECUTABLE = "UpdateTest"
VERSIONS = {"a": ("1.0", "1"), "b": ("1.1", "2")}
# Size and SHA-256 of each unsigned package that a reviewed run of trial_app/build_update.py printed. None: none is accepted.
PACKAGES = {"a": {"size": 22146, "sha256": "9df5f630ec0f55a8b5c28f577d32fad7ba667d368acfad3ee742b8a900124d21"},
            "b": {"size": 22145, "sha256": "4aac9d6de9876e02e05b2b09384546410d44de2e9771d1d0cd843600992c05f5"}}
MARKER = "ContinuumUpdateTrialMarker"       # Added by signing: the trial's number.
RECORD, REPORT = "update-trial-2.json", "update-trial-2-report.json"
# The first attempt (update1, 2026-12-31): its A installed and iOS 27 stopped it at launch (no scene lifecycle). Its record
# stays as it is, and it has to be ended or done (by the code that made it) before this attempt starts or counts as closed.
EARLIER = "update-trial.json"
CHECK_FILE = "continuum-check.json"
BUDGET = {"app_ids": 1, "profiles": 1, "devices": 0, "certificates": 0}
STATES = ("agreed", "a_sent", "a_confirmed", "b_sent", "done", "ended")


def check(reading=False):
    from . import UPDATE_TRIAL
    if not UPDATE_TRIAL:
        raise Stop("This is a test build. The update trial can't sign in, sign or change an iPhone yet.")


def identifier(team):
    return "%s.%s" % (BASE, team)


def entitlements(team, name):
    """Nothing beyond being itself. Its keychain is its own by its application-identifier: no keychain group is asked for."""
    return trial.entitlements(team, name)


def code(value):
    return value[:6].upper() if isinstance(value, str) and len(value) >= 6 else "NONE"


# Apple: the first trial's guard, behind this switch.

class Guard(trial.Guard):
    def allow(self, endpoint, team, body):
        check()
        if endpoint not in trial.CHANGES or self.team is None or team != self.team:
            raise trial.Blocked(endpoint)
        self.permit = (endpoint, team, json.dumps(body, sort_keys=True))


def sign_in(email, password, ask, status):
    check()
    apple.restrict()
    gs, account = apple.authenticate(email, password, lambda p: ask(*apple.question(p)), status)
    account = apple.Account(portal.Portal(gs, account))
    account.guard = Guard(account.service)
    return account


# The iPhone: the first trial's connection, behind this switch, and one more read: the test app's check file.

class UpdatePhone(trial.TrialPhone):
    def opens(self):
        check()

    def upload(self, *a):
        check()
        return phone.Phone.upload(self, *a)

    def install(self, *a):
        check()
        return phone.Phone.install(self, *a)

    def remove(self, *a):
        check()
        return phone.Phone.remove(self, *a)

    def test_app(self, name):
        found = probe.looked_up(self.session, {"Command": "Lookup", "ClientOptions": {
            "ApplicationType": probe.EVERY, "BundleIDs": [name],
            "ReturnAttributes": ["CFBundleIdentifier", "CFBundleVersion", "CFBundleShortVersionString", "SignerIdentity", "Entitlements",
                                 MARKER]}})
        if any(i.lower() != name.lower() for i in found):
            raise probe.Malformed()
        return next(iter(found.values()), None)

    def check_file(self, name):
        """The test app's check file, read only, or None. Only this file, only of the test app. Through its container
        (VendContainer, which its get-task-allow allows): it doesn't share its Documents (no UIFileSharingEnabled), and
        VendDocuments answered InstallationLookupFailed for it on the iPhone, 2026-12-31."""
        afc = services.app_container(self.session, name, False)
        try:
            if CHECK_FILE not in afc.read_dir("/Documents"):
                return None
            data = afc.read_file("/Documents/" + CHECK_FILE, 4097)
        finally:
            afc.close()
        try:
            found = json.loads(data.decode()) if len(data) <= 4096 else None
        except (UnicodeDecodeError, ValueError):
            found = None
        if not isinstance(found, dict) or not isinstance(found.get("value"), str) or not re.fullmatch(r"[0-9a-f]{32}", found["value"]) or \
                found.get("written_by") not in ("A", "B") or not isinstance(found.get("seen_by"), list) or \
                not all(v in ("A", "B") for v in found["seen_by"]):
            return {"unreadable": True}
        return found


def connect(status):
    return trial.connect(status, UpdatePhone)


# The packages.

def check_package(path, step):
    if PACKAGES is None or PACKAGES.get(step) is None:
        raise Stop("No test package was reviewed yet. Nothing was changed.")
    if trust.digest(path) != (PACKAGES[step]["size"], PACKAGES[step]["sha256"]):
        raise Stop("This is not the reviewed package of version %s. Nothing was changed." % step.upper())
    return inspect(path, step)


def inspect(path, step):
    ipa = bundle.Ipa(path)
    main, bundles = ipa.main_app(), ipa.bundles()
    with zipfile.ZipFile(path) as z:
        names = [n for n in z.namelist() if not n.endswith("/")]
    root = main.dir + "/"
    version, number = VERSIONS[step]
    if len(bundles) != 1 or main.kind != bundle.APP or main.id != BASE or main.executable != EXECUTABLE or \
            sorted(names) != sorted(root + n for n in ("Info.plist", "PkgInfo", EXECUTABLE)) or \
            (main.info.get("CFBundleShortVersionString"), main.info.get("CFBundleVersion")) != (version, number) or \
            any(k in main.info for k in (MARKER, trial.MARKER, "ALTAppGroups", phone.MARKER)):
        raise Stop("The test package has other parts than the reviewed one. Nothing was changed.")
    with bundle.archive(path) as reader:
        if ipa.signed_entitlements(root + EXECUTABLE, reader):
            raise Stop("The test package asks for permissions. Nothing was changed.")
    return ipa, main


def sign(source, out, step, name, team, certificate, profile, marker, status):
    ipa, main = inspect(source, step)
    leaf = der.cert_info(certificate["der"])
    who = codesign.Identity(certificate["der"], package.chain(leaf), certificate["key"], team, der.name_value(leaf.subject, "2.5.4.3") or "")
    plan = bundle.Plan(who, {main.dir: bundle.Signing(name, profile["data"], entitlements(team, name))}, {main.dir: {MARKER: marker}})
    ipa.write(bundle.sign(ipa, plan, out, lambda done, total: status("Signing", done * 100 // max(total, 1))))


def check_signed(path, source, step, name, team, certificate, profile, marker, udid, now):
    before = trust.digest(path)
    _, main = inspect(source, step)
    found = verify.package(path, source, {main.dir: name}, certificate, {main.dir + "/Info.plist", main.dir + "/embedded.mobileprovision"})
    signed = found[main.dir]
    with zipfile.ZipFile(path) as z:
        verify.need(z.read(main.dir + "/embedded.mobileprovision") == profile["data"], "another permission")
        info = plistlib.loads(z.read(main.dir + "/Info.plist"))
    verify.need(info == dict(main.info, CFBundleIdentifier=name, **{MARKER: marker}), "a changed description")
    verify.need(all(s.entitlements == entitlements(team, name) for s in signed), "other permissions")
    verify.need(trial.fits(profile, team, name, certificate, udid, now), "another profile")
    verify.need(trust.digest(path) == before, "a changed file")
    return before, sorted({s.cdhash for s in signed})


# The record, in Setup's folder, under the lock of the account ledger.

class Record:
    def __init__(self, folder):
        self.path = os.path.join(folder, RECORD)
        try:
            data = files.read(self.path)
            self.data = files.loads(data) if data is not None else {"schema": 1, "trial": None}
            t = self.data["trial"]
            if self.data["schema"] != 1 or t is not None and (
                    not uuid.UUID(t["id"]) or t["identifier"] != identifier(t["team"]) or t["state"] not in STATES or
                    not all(isinstance(t["steps"].get(s), dict) for s in ("a", "b"))):
                raise ValueError("damaged")
        except (OSError, ValueError, KeyError, TypeError, AttributeError):
            raise Stop("The record of the update trial is damaged. Nothing was changed.") from None

    @property
    def trial(self):
        return self.data["trial"]

    def save(self, **values):
        data = json.loads(json.dumps(self.data))
        data["trial"].update(values)
        files.write(self.path, json.dumps(data).encode())
        self.data = data

    def step(self, which, **values):
        self.save(steps=dict(self.trial["steps"], **{which: dict(self.trial["steps"][which], **values)}))

    def begin(self, trial_):
        if self.trial is not None:
            raise Stop("The update trial was started before. It is never started again. Run: update_trial look")
        data = dict(self.data, trial=trial_)
        files.write(self.path, json.dumps(data).encode())
        self.data = data


def earlier_closed(folder):
    """The first attempt's record: none, or ended or done. Anything else, a damaged one too, is open."""
    try:
        data = files.read(os.path.join(folder, EARLIER))
        return data is None or files.loads(data)["trial"]["state"] in ("done", "ended")
    except (OSError, ValueError, KeyError, TypeError):
        return False


def unfinished(folder):
    """Whether an update trial holds everything else back: started and not ended or done. Setup's plan asks this. A record that
    can't be read holds it back, too, and so does the first attempt's while it is open."""
    if not earlier_closed(folder):
        return True
    try:
        t = Record(folder).trial
    except Stop:
        return True
    return t is not None and t["state"] not in ("done", "ended")


def new_step():
    return {"uploads": [], "remote": None, "signed": None, "dispatched": False, "answer": None, "boot": None, "seen": None}


class UpdateTrial:
    def __init__(self, folder, status=lambda text, percent=None: None):
        check()
        self.folder, self.status = folder, status
        self.mine = None                        # The step this very run agreed to. Only it asks for anything, and only now.
        self.ledger = l.Ledger(folder)          # Setup's lock: neither runs while the other does.
        try:
            self.record = Record(folder)
        except BaseException:
            self.ledger.close()
            raise

    def close(self):
        self.ledger.close()

    # Before A.

    def look(self, account, team, phone_):
        seen = trial.inventory(account, team, phone_, self.ledger, self.folder, files.now())
        name = identifier(team.id)
        # Setup's open work holds it back, an unresolved update too.
        seen.update(identifier=name, on_account=seen["portal"].has(name), on_phone=phone_.test_app(name) is not None,
                    setup_waits=seen["setup_waits"] or bool(journal.Journal(self.folder).unresolved()))
        return seen

    def plan_a(self, seen):
        check()
        if self.record.trial is not None:
            raise Stop("The update trial was started before. It is never started again. Run: update_trial look")
        found = trial.problems(seen)
        if found:
            raise Stop("The update trial can't start: %s. Nothing was changed." % ", ".join(found))
        name, c = seen["identifier"], seen["certificate"]
        left = "%d App IDs are left; afterwards %d." % (seen["app_ids_left"], seen["app_ids_left"] - 1) if seen["free"] else "It is a paid account."
        return [("identity", "A test app called %s is installed, in two versions one after the other. It is not Continuum and shares "
                             "nothing with your apps." % name),
                ("app-id", "Apple is asked for the App ID %s, once, and for its profile, once, for this iPhone. %s No device or "
                           "certificate is added or changed, and none is taken away." % (name, left)),
                ("certificate", "Both versions are signed with the certificate %s (serial %s), whose key is here." % (c["name"], c["serial"])),
                ("install", "The iPhone is asked once to install version A. You open it, and type the codes it shows. Later, version B "
                            "is put over it, signed with the same profile: nothing more is asked from Apple. You open it, and type its codes."),
                ("data", "Each version keeps one check value in its Documents and its keychain. Setup reads the Documents file of the "
                         "test app, only that file. The value is a random number and no secret."),
                ("once", "If the iPhone restarts during a step, or anything is interrupted, refused or unclear, that step ends there. "
                         "Later runs only look. Another attempt needs a new review."),
                ("exclusive", "Until the trial is done or ended, Continuum Setup starts nothing, and nothing else may ask for App IDs "
                              "with this Apple ID.")]

    def begin(self, seen, agreed):
        check()
        if not earlier_closed(self.folder):
            raise Stop("The first update trial (update1) is still open. End it with the program that started it. Nothing was changed.")
        asked = sorted(c for c, _ in self.plan_a(seen))
        if sorted(agreed) != asked:
            raise Stop("Nothing was changed.")
        b = trial.bound(seen)
        c = seen["certificate"]
        self.record.begin({"id": str(uuid.uuid4()), "team": b["team"], "identifier": b["identifier"], "agreed": b, "codes": asked,
                           "state": "agreed", "app_id": None, "profile": None, "marker": "update-" + uuid.uuid4().hex,
                           "certificate": {"der": base64.b64encode(c["der"]).decode(), "fingerprint": c["fingerprint"]},
                           "value": None, "steps": {"a": new_step(), "b": new_step()}, "ended": None})
        self.mine = ("a", self.record.trial["id"])

    def facts(self, phone_, boot=None):
        """This iPhone and this iOS, and, within a step, this start."""
        a, f = self.record.trial["agreed"], phone_.facts()
        if (f["udid"], f["os"], f["build"]) != (a["udid"], a["os"], a["build"]):
            raise Stop("This is another iPhone or another iOS version than the trial was agreed for. Nothing more is done.")
        if boot is not None and f["boot"] != boot:
            raise Stop("The iPhone was restarted during this step. Nothing more is asked; later runs only look.")
        return f

    def end(self, why):
        self.record.save(state="ended", ended=why)

    def run_a(self, account, team, phone_, path):
        check()
        t = self.record.trial
        if t is None or self.mine != ("a", t["id"]) or t["state"] != "agreed":
            raise Stop("Only the run that was agreed to asks for anything, and only once. Run: update_trial look")
        self.mine = None
        try:
            if team.id != t["team"] or account.guard.team != t["team"]:
                raise Stop("This is another Apple ID than the trial was agreed for.")
            f = self.facts(phone_)
            self.record.step("a", boot=f["boot"])
            seen = self.look(account, team, phone_)
            found = trial.problems(seen)
            if found or trial.bound(seen) != t["agreed"]:
                raise Stop("Something changed since you agreed (%s). Nothing was asked." % (", ".join(found) or "the account or the iPhone"))
            check_package(path, "a")
            app = trial.Trial.app_id(self, account, team, seen)
            profile = trial.Trial.profile(self, account, team, app, seen["certificate"])
            self.install("a", phone_, path, dict(seen["certificate"]), profile)
        except BaseException as e:
            if not self.record.trial["steps"]["a"]["dispatched"]:
                if self.record.trial["state"] != "ended":
                    self.end("stopped before A was sent")
                raise
            self.record.save(state="a_sent")
            if not isinstance(e, Exception):
                raise
            raise Stop("The iPhone was asked to install version A. What happened is only read now: open it, then update_trial confirm-a.") from None
        self.record.save(state="a_sent")

    # The shared install of either version: one upload of its own, written down first, and one request to install it.

    def staged(self, name):
        return os.path.join(self.folder, "update-trial-staged-%s.ipa" % name)

    def install(self, step, phone_, path, certificate, profile):
        t, name = self.record.trial, str(uuid.uuid4())
        boot = t["steps"][step]["boot"]
        self.record.step(step, uploads=t["steps"][step]["uploads"] + [name])
        signed = self.staged(name)
        sign(path, signed, step, t["identifier"], t["team"], certificate, profile, t["marker"], self.status)
        done, cdhashes = check_signed(signed, path, step, t["identifier"], t["team"], certificate, profile, t["marker"], t["agreed"]["udid"], files.now())
        if trust.digest(path) != (PACKAGES[step]["size"], PACKAGES[step]["sha256"]):
            raise Stop("The test package changed while it was signed. Nothing was installed.")
        self.record.step(step, signed={"size": done[0], "sha256": done[1], "cdhashes": cdhashes, "profile": profile["digest"], "upload": name})
        self.facts(phone_, boot)
        there = phone_.test_app(t["identifier"])
        if step == "a" and there is not None:
            raise Stop("An app with the test name is on the iPhone. Nothing is installed over it.")
        if step == "b" and not self.is_a(there):
            raise Stop("What is on the iPhone under the test name isn't this trial's version A. Nothing is installed over it.")
        remote = phone_.upload(signed, "update-trial-" + name, done, self.status)
        self.record.step(step, remote=remote)
        self.facts(phone_, boot)
        if profile["until"] <= files.now():
            raise Stop("The profile ran out in the meantime. Nothing was installed.")
        self.status("Installing")
        try:
            answer = phone_.install(remote, lambda: self.record.step(step, dispatched=True))
        except phone.NotAsked:
            raise
        except Exception:
            if not self.record.trial["steps"][step]["dispatched"]:
                raise
            answer = None
        self.record.step(step, answer={True: "installed", False: "refused", None: "no_answer"}[answer])
        if answer is not None:
            os.remove(signed)
            try:
                phone_.remove(["update-trial-" + name])
            except Exception:
                pass

    def is_a(self, app):
        t = self.record.trial
        return app is not None and app.get(MARKER) == t["marker"] and app.get("CFBundleVersion") == VERSIONS["a"][1]

    # After A: the owner opened it, and types what it shows.

    def confirm_a(self, phone_, documents, keychain):
        check()
        t = self.record.trial
        if t is None or t["state"] != "a_sent":
            raise Stop("Version A isn't waiting to be confirmed. Run: update_trial look")
        self.facts(phone_)
        app, found = phone_.test_app(t["identifier"]), phone_.check_file(t["identifier"])
        self.record.step("a", seen={"app": self.is_a(app), "file": bool(found and not found.get("unreadable"))})
        value = found.get("value") if found and not found.get("unreadable") else None
        if not self.is_a(app) or value is None or found["written_by"] != "A" or code(value) != documents.upper() or code(value) != keychain.upper():
            self.end("version A wasn't confirmed")
            raise Stop("Version A, its check file and the codes you typed don't all agree. The trial ends here; nothing more is installed.")
        self.record.save(state="a_confirmed", value=hashlib.sha256(value.encode()).hexdigest())

    # B: over A, with A's profile and certificate. No sign-in, nothing asked from Apple.

    def plan_b(self, phone_):
        check()
        t = self.record.trial
        if t is None or t["state"] != "a_confirmed":
            raise Stop("Version B comes only after version A was confirmed. Run: update_trial look")
        self.facts(phone_)
        profile = apple.read_profile(files.b64(t["profile"]["data"]))
        if profile["until"] <= files.now() + 3600:
            raise Stop("Version A's profile runs out within the hour. B would need another one from Apple, which this trial doesn't ask "
                       "for. Nothing was changed.")
        return [("over-a", "Version B of the test app is put over version A, with the same name, certificate and profile. Nothing is "
                           "asked from Apple. Only the test app is touched."),
                ("once", "The iPhone is asked once. If it restarts during this step, or anything is unclear, the step ends there.")]

    def begin_b(self, phone_, agreed):
        asked = sorted(c for c, _ in self.plan_b(phone_))
        if sorted(agreed) != asked:
            raise Stop("Nothing was changed.")
        self.record.step("b", boot=self.facts(phone_)["boot"])
        self.mine = ("b", self.record.trial["id"])

    def run_b(self, phone_, path):
        check()
        t = self.record.trial
        if t is None or self.mine != ("b", t["id"]) or t["state"] != "a_confirmed":
            raise Stop("Only the run that was agreed to asks for anything, and only once. Run: update_trial look")
        self.mine = None
        self.record.save(state="b_sent")        # From here on: only looked at, also if nothing was sent.
        try:
            check_package(path, "b")
            certificate = self.certificate()
            profile = apple.read_profile(files.b64(t["profile"]["data"]))
            self.install("b", phone_, path, certificate, profile)
        except BaseException:
            if not self.record.trial["steps"]["b"]["dispatched"]:
                self.end("stopped before B was sent")
            raise

    def certificate(self):
        """A's certificate, with the key that is here; never another."""
        t = self.record.trial
        key = portal.load_key()
        data = files.b64(t["certificate"]["der"])
        found = apple.certificate(data, key) if key is not None else None
        if found is None or not found["has_key"] or found["fingerprint"] != t["certificate"]["fingerprint"] or not found["from"] <= files.now() < found["until"]:
            raise Stop("The certificate of version A, or its key here, can't be used now. Nothing was installed.")
        return dict(found, key=key, team=t["team"])

    # After B.

    def confirm_b(self, phone_, opened, documents, keychain):
        """What B found, from iOS, from the check file and from the owner. Words only, and kept."""
        check()
        t = self.record.trial
        if t is None or t["state"] != "b_sent" or not t["steps"]["b"]["dispatched"]:
            raise Stop("Version B isn't waiting to be confirmed. Run: update_trial look")
        self.facts(phone_)
        app, found = phone_.test_app(t["identifier"]), phone_.check_file(t["identifier"])
        value = found.get("value") if found and not found.get("unreadable") else None
        same = lambda v: v is not None and hashlib.sha256(v.encode()).hexdigest() == t["value"]
        expected = "UNKNOWN" if value is None else code(value)
        report = {
            "schema": 1, "install_answer_b": t["steps"]["b"]["answer"] or "no_answer",
            "version": "new" if app is not None and app.get(MARKER) == t["marker"] and app.get("CFBundleVersion") == VERSIONS["b"][1]
            else "old" if self.is_a(app) else "missing",
            "opened": "yes" if opened else "no",
            "documents_file": "missing" if found is None else "unreadable" if value is None else "same" if same(value) else "different",
            "seen_by_b": "yes" if found and "B" in (found.get("seen_by") or []) else "no",
            "documents_code": "same" if same(value) and documents.upper() == expected else "different" if documents.upper() not in ("", "NONE") else "missing",
            "keychain_code": "same" if same(value) and keychain.upper() == expected else "different" if keychain.upper() not in ("", "NONE") else "missing"}
        report["result"] = "data_kept" if report["version"] == "new" and opened and all(
            report[k] in ("same", "yes") for k in ("documents_file", "seen_by_b", "documents_code", "keychain_code")) else "not_shown"
        files.write(os.path.join(self.folder, REPORT), json.dumps(report, indent=1).encode())
        self.record.save(state="done")
        return report

    def observe(self):
        t = self.record.trial
        if t is None:
            return {"state": "not_started"}
        kept = files.read(os.path.join(self.folder, REPORT))
        if kept is not None:
            return files.loads(kept)
        return {"state": t["state"], "ended": t["ended"], "app_id": t["app_id"] or "not_asked",
                "a": {k: t["steps"]["a"][k] for k in ("dispatched", "answer")}, "b": {k: t["steps"]["b"][k] for k in ("dispatched", "answer")}}

    def end_unfinished(self):
        """The owner's typed decision to end a trial that can't go on. It stays on record."""
        t = self.record.trial
        if t is None or t["state"] in ("done", "ended"):
            raise Stop("No update trial is open.")
        self.end("by the owner, at " + t["state"])


def main(arguments=None):
    words = sys.argv[1:] if arguments is None else arguments
    check()
    if words and words[-1].startswith("--anisette="):
        apple.choose_servers(words[-1].split("=", 1)[1])
        words = words[:-1]
    commands = {"inventory": 1, "install-a": 2, "confirm-a": 1, "install-b": 2, "confirm-b": 1, "look": 1, "show": 1, "end": 1}
    if not words or commands.get(words[0]) != len(words):
        raise Stop(__doc__.split("\n")[0])
    os.umask(0o077)
    home = program.folder()
    os.makedirs(home, mode=0o700, exist_ok=True)
    os.environ["BARISTORE_HOME"] = os.path.join(home, "tools")
    say = program.say
    if words[0] == "show":
        kept = files.read(os.path.join(home, REPORT))
        return say(kept.decode() if kept is not None else "There is no report yet.")
    u = UpdateTrial(home, program.status)
    phone_ = account = team = None
    try:
        if words[0] == "look":
            return say(json.dumps(u.observe(), indent=1))
        if words[0] == "end":
            if input("Type END to end the update trial where it is (it stays on record): ").strip() != "END":
                raise Stop("Nothing was changed.")
            u.end_unfinished()
            return say("Ended. It stays on record.")
        if words[0] in ("inventory", "install-a"):
            if not program.yes("Sign in to Apple now, once?"):
                raise Stop("Nothing was signed in.")
            account, team = program.sign_in(sign_in, trial.choose, "The update trial reads your developer account first.")
        phone_ = program.reading("Looking for this iPhone", connect)
        if words[0] == "inventory":
            return say(json.dumps(trial.summary(u.look(account, team, phone_)), indent=1))
        if words[0] == "install-a":
            seen = u.look(account, team, phone_)
            asked = u.plan_a(seen)
            for _, line in asked:
                say("- " + line)
            u.begin(seen, [c for c, _ in asked] if program.yes("Go on?") else [])
            u.run_a(account, team, phone_, words[1])
            return say("Version A was sent. Open \"Continuum Update Test\" on the iPhone, then run: update_trial confirm-a")
        if words[0] == "confirm-a":
            say("Open \"Continuum Update Test\" now, if you haven't. Answer only after that.")
            u.confirm_a(phone_, input("The Documents code it shows: ").strip(), input("The Keychain code it shows: ").strip())
            return say("Version A confirmed. Later: update_trial install-b PACKAGE")
        if words[0] == "install-b":
            asked = u.plan_b(phone_)
            for _, line in asked:
                say("- " + line)
            u.begin_b(phone_, [c for c, _ in asked] if program.yes("Go on?") else [])
            u.run_b(phone_, words[1])
            return say("Version B was sent. Open \"Continuum Update Test\", then run: update_trial confirm-b")
        say("Open \"Continuum Update Test\" now. Answer only after that.")
        opened = program.yes("Did it open, and does it say \"version B\"?")
        documents = input("The Documents code it shows (or NONE): ").strip() if opened else ""
        keychain = input("The Keychain code it shows (or NONE): ").strip() if opened else ""
        return say(json.dumps(u.confirm_b(phone_, opened, documents, keychain), indent=1))
    finally:
        if phone_ is not None:
            phone_.close()
        u.close()


if __name__ == "__main__":
    try:
        main()
    except (Stop, KeyboardInterrupt, EOFError) as e:
        sys.exit(str(e) or "Stopped. Nothing is repeated by itself.")
    except Exception as e:
        sys.exit("Something went wrong (%s). Nothing is repeated by itself. Send this line." % type(e).__name__)

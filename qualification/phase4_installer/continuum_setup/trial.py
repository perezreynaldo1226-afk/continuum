"""python3 -m continuum_setup.trial inventory | run PACKAGE | show

One first installation of a separate test app, once, to see what iOS says about an app that was just signed
(qualification/FIRST_INSTALL_TRIAL.md). It is not Continuum: no extension, no shared storage, no shared keychain, and a
name that no other app has. It is switched off by its own switch, TRIAL, and nothing else opens it.

`inventory` signs in and only reads: the account, its certificates, App IDs and devices, and on the iPhone only whether an
app with the test name is there. `run` asks for at most one App ID and one profile, signs with a certificate whose key is
here already, and asks the iPhone once to install. Every request is written down before it is sent, and none that wasn't
answered is sent again. Then it reads back what iOS says about the test app, and keeps a report of words and numbers."""

import base64
import json
import os
import plistlib
import re
import sys
import uuid
import zipfile

from baristore import der
from baristore.apple import gsa, portal
from baristore.device import session
from baristore.sign import bundle, codesign

from . import Stop, __main__ as program, apple, files, journal, ledger as l, link, package, phone, probe, trust, verify

# The reviewed name of the test app (qualification/trial_app/build.py). It is signed as BASE + "." + the team.
BASE = "continuum.qualification.trial1"
EXECUTABLE = "Trial"
# Size and SHA-256 of the unsigned package that the reviewed CI run built. None: no package is accepted.
PACKAGE = None
CONTROL = "ContinuumTrialControl"       # In the package before signing.
MARKER = "ContinuumTrialMarker"         # Added by signing: the attempt's number.
RECORD, REPORT = "trial.json", "trial-report.json"
# All the App IDs, profiles and installations the trial may cause.
BUDGET = {"app_ids": 1, "devices": 0, "certificates": 0}
# What the account is asked. Everything else is refused before it leaves, and the two changes only once each, when the trial
# has written down that it asks.
READS = frozenset({"listTeams", "listAllDevelopmentCerts", "listAppIds", "listDevices"})
CHANGES = frozenset({"addAppId", "downloadTeamProvisioningProfile"})
FREE_APPS = 3


def check_trial():
    from . import TRIAL
    if not TRIAL:
        raise Stop("This is a test build. The trial can't sign in, sign or change an iPhone yet.")


def identifier(team):
    return "%s.%s" % (BASE, team)


def entitlements(team, name):
    """What the test app may do: nothing beyond being itself. No keychain group, no app group."""
    return {"application-identifier": "%s.%s" % (team, name), "com.apple.developer.team-identifier": team, "get-task-allow": True}


class Blocked(Stop):
    def __init__(self, what):
        super().__init__("The trial stopped itself from asking Apple for %s. Nothing was sent." % what)


class Guard:
    """Wraps the account's only way out. `allow(endpoint)` lets one change leave, once."""

    def __init__(self, service):
        if not hasattr(service, "unguarded"):
            service.unguarded = service.call
        self.service, self.real, self.allowed, self.sent = service, service.unguarded, set(), []
        service.call = self.call

    def allow(self, endpoint):
        if endpoint not in CHANGES:
            raise Blocked(endpoint)
        self.allowed.add(endpoint)

    def call(self, endpoint, team=None, body=None, watch=False):
        if endpoint not in READS:
            if endpoint not in self.allowed:
                raise Blocked(endpoint)
            self.allowed.discard(endpoint)
        self.sent.append(endpoint)
        return self.real(endpoint, team, body, watch)


def sign_in(email, password, ask, status):
    """Like apple.sign_in, behind the trial's own switch."""
    check_trial()
    apple.restrict()
    gs, account = gsa.login(email, password, lambda p: ask(p.message, p.options), status)
    return guarded(apple.Account(portal.Portal(gs, account)))


def guarded(account):
    account.guard = Guard(account.service)
    return account


class TrialPhone(phone.Phone):
    """The iPhone this runs on, through the pairing that is there and that proves it. Behind the trial's switch, not LIVE."""

    def __init__(self, record, where):
        check_trial()
        if where[0] != session.LOOPBACK or session.override_endpoint() or not record.peer.public_key:
            raise Stop("The trial only uses this iPhone, through a pairing that proves it. Nothing was asked.")
        self.record, self.session = record, session.Session(record, where, True)

    # What Setup's phone can do beyond this: list everything, add a profile, write into an app's storage. Not the trial's.
    def read(self, *_):
        raise Blocked("a look at every app")

    def add_profile(self, *_):
        raise Blocked("a profile on the iPhone")

    def give_pairing(self, *_):
        raise Blocked("a file in an app")

    take_back_pairing = give_pairing

    def facts(self):
        p = self.session.properties
        said = {"udid": p.get("UniqueDeviceID"), "boot": p.get("BootSessionUUID"), "os": p.get("OSVersion"), "build": p.get("BuildVersion")}
        if not all(isinstance(v, str) and v for v in said.values()):
            raise Stop("The iPhone doesn't say which start or iOS version this is. Nothing was changed.")
        return said

    def test_app(self, name):
        """What iOS says about the test app, and about nothing else."""
        found = probe.looked_up(self.session, {"Command": "Lookup", "ClientOptions": {
            "ApplicationType": probe.EVERY, "BundleIDs": [name],
            "ReturnAttributes": ["CFBundleIdentifier", "ApplicationType", "Path", "SignerIdentity", "Entitlements", CONTROL, MARKER]}})
        others = [i for i in found if i.lower() != name.lower()]
        if others:
            raise probe.Malformed()
        return found.get(name) or next((a for i, a in found.items() if i.lower() == name.lower()), None)

    def own_apps(self):
        """How many apps signed by a personal or paid Apple ID there are. Only the number is kept."""
        return sum(1 for a in phone.listed(self.session, "User", ("CFBundleIdentifier", "Entitlements")) if probe.is_own(a))

    def profiles(self):
        return probe.Answer(self.session)


def connect(status):
    record = link.record()
    if not record.peer.public_key:
        raise Stop("This pairing can't prove that it is this iPhone. The trial doesn't use it. Nothing was asked.")
    return TrialPhone(record, session.endpoint(lambda percent: status("Looking for this iPhone", percent)))


# The trial's own record, in Setup's folder, under the lock of the account ledger.

class Record:
    def __init__(self, folder):
        self.path = os.path.join(folder, RECORD)
        try:
            data = files.read(self.path)
            self.data = files.loads(data) if data is not None else {"schema": 1, "trial": None}
            t = self.data["trial"]
            if self.data["schema"] != 1 or t is not None and (not uuid.UUID(t["id"]) or t["identifier"] != identifier(t["team"]) or
                                                               t["app_id"] not in (None, "asked", "notSent", "present") or
                                                               type(t["dispatched"]) is not bool):
                raise ValueError("damaged")
        except (OSError, ValueError, KeyError, TypeError):
            raise Stop("The record of the trial is damaged. Nothing was changed.") from None

    @property
    def trial(self):
        return self.data["trial"]

    def save(self, **values):
        data = json.loads(json.dumps(self.data))
        data["trial"].update(values)
        files.write(self.path, json.dumps(data).encode())
        self.data = data

    def begin(self, trial):
        if self.trial is not None:
            raise Stop("The trial was started before. It is never started again. Run: trial show")
        data = dict(self.data, trial=trial)
        files.write(self.path, json.dumps(data).encode())
        self.data = data


# Reading, before anything is asked.

def inventory(account, team, phone_, ledger, folder, now):
    """Everything the trial depends on, read now. Changes nothing. Private: it stays here."""
    name = identifier(team.id)
    portal_, _ = account.app_ids(team)
    certificates = account.certificates(team)
    own = account.own_certificate(team)
    facts = phone_.facts()
    on_phone = phone_.test_app(name)
    waiting = journal.Journal(folder)
    return {
        "team": team.id, "free": bool(team.free), "identifier": name, "portal": portal_, "app_ids_left": portal_.remaining,
        "on_account": portal_.has(name), "certificates": len(certificates),
        "certificate": usable(own, team, now), "device": account.has_device(team, facts["udid"]),
        "phone": facts, "on_phone": on_phone is not None, "own_apps": phone_.own_apps(),
        "setup_waits": bool(waiting.attempt or waiting.record["asked"] or waiting.record["uploads"]),
        "open": [r["identifier"] for r in ledger.open(team.id)], "plans": [p["flow"] for p in ledger.record["plans"] if p["team"] == team.id]}


def usable(own, team, now):
    """The certificate whose key is here, if it is the team's and works now. Never a new one."""
    if own is None or own["team"] != team.id or not own["has_key"] or not own["from"] <= now < own["until"] or not own["serial"]:
        return None
    return own


def problems(seen, trial=None):
    """Why the trial can't go on, as words. Empty if it can."""
    name, out = seen["identifier"], []
    mine = trial is not None and trial["app_id"] in ("asked", "present")
    if seen["setup_waits"]:
        out.append("setup_waits")
    if seen["plans"]:
        out.append("another_plan")
    if [i for i in seen["open"] if not (mine and i.lower() == name.lower())]:
        out.append("unconfirmed_request")
    if seen["certificate"] is None:
        out.append("no_usable_certificate")
    if not seen["device"]:
        out.append("device_not_registered")
    if seen["on_phone"] and not (trial and trial["dispatched"]):
        out.append("name_on_phone")
    if seen["on_account"] and not mine:
        out.append("name_on_account")
    if not seen["on_account"] and not mine and seen["app_ids_left"] < BUDGET["app_ids"]:
        out.append("no_app_id_left")
    if seen["free"] and seen["own_apps"] >= FREE_APPS and not (trial and trial["dispatched"]):
        out.append("three_apps")
    return out


def summary(seen):
    """Only words and numbers."""
    return {"account": "free" if seen["free"] else "paid", "app_ids_left": min(seen["app_ids_left"], 999), "name_on_account": seen["on_account"],
            "certificates": seen["certificates"], "usable_certificate": seen["certificate"] is not None, "device_registered": seen["device"],
            "name_on_phone": seen["on_phone"], "developer_signed_apps": seen["own_apps"], "setup_waits": seen["setup_waits"],
            "open_requests": len(seen["open"]), "plans": len(seen["plans"]), "problems": problems(seen)}


def check_package(path):
    """The unsigned package, as the reviewed CI run built it: one app, the test name, nothing inside it."""
    if PACKAGE is None:
        raise Stop("No test package was reviewed yet. Nothing was changed.")
    if trust.digest(path) != (PACKAGE["size"], PACKAGE["sha256"]):
        raise Stop("This is not the reviewed test package. Nothing was changed.")
    return inspect(path)


def inspect(path):
    ipa = bundle.Ipa(path)
    main, bundles = ipa.main_app(), ipa.bundles()
    with zipfile.ZipFile(path) as z:
        names = [n for n in z.namelist() if not n.endswith("/")]
    root = main.dir + "/"
    if len(bundles) != 1 or main.kind != bundle.APP or main.id != BASE or main.executable != EXECUTABLE or \
            sorted(names) != sorted(root + n for n in ("Info.plist", "PkgInfo", EXECUTABLE)) or main.info.get(CONTROL) != "present" or \
            any(k in main.info for k in (MARKER, "ALTAppGroups", phone.MARKER)):
        raise Stop("The test package has other parts than the reviewed one. Nothing was changed.")
    with bundle.archive(path) as reader:
        if ipa.signed_entitlements(root + EXECUTABLE, reader):
            raise Stop("The test package asks for permissions. Nothing was changed.")
    return ipa, main


def fits(profile, team, name, certificate, udid, now):
    """A profile for the test app alone: its team and name, this certificate, this iPhone, no shared storage, and nothing that the
    app would be signed with beyond `entitlements`."""
    allowed = profile["entitlements"]
    return (profile["team"] == team and profile["identifier"].lower() == name.lower() and certificate["fingerprint"] in profile["certificates"] and
            apple.has(profile["devices"], udid) and profile["until"] > now and not profile["groups"] and
            verify.covers(allowed, entitlements(team, name)))


def sign(source, out, name, team, certificate, profile, marker, status=lambda text, percent=None: None):
    ipa, main = inspect(source)
    leaf = der.cert_info(certificate["der"])
    who = codesign.Identity(certificate["der"], package.chain(leaf), certificate["key"], team, der.name_value(leaf.subject, "2.5.4.3") or "")
    plan = bundle.Plan(who, {main.dir: bundle.Signing(name, profile["data"], entitlements(team, name))}, {main.dir: {MARKER: marker}})
    packing = bundle.sign(ipa, plan, out, lambda done, total: status("Signing", done * 100 // max(total, 1)))
    ipa.write(packing)


def check_signed(path, source, name, team, certificate, profile, marker, udid, now):
    """Reads the signed package from the file and checks all of it. (its size and SHA-256, the cdhash)"""
    before = trust.digest(path)
    old, main = inspect(source)
    found = verify.package(path, source, {main.dir: name}, certificate, {main.dir + "/Info.plist", main.dir + "/embedded.mobileprovision"})
    signed = found[main.dir]
    with zipfile.ZipFile(path) as z:
        verify.need(z.read(main.dir + "/embedded.mobileprovision") == profile["data"], "another permission")
        info = plistlib.loads(z.read(main.dir + "/Info.plist"))
    verify.need(info == dict(main.info, CFBundleIdentifier=name, **{MARKER: marker}), "a changed description")
    verify.need(all(s.entitlements == entitlements(team, name) for s in signed), "other permissions")
    verify.need(fits(profile, team, name, certificate, udid, now), "another profile")
    verify.need(trust.digest(path) == before, "a changed file")
    return before, sorted({s.cdhash for s in signed})


# Afterwards: only reading, and only about the test app.

def read_back(phone_, trial, profile, certificate_name):
    app = phone_.test_app(trial["identifier"])
    first, again = phone_.profiles(), phone_.profiles()
    team, name = trial["team"], trial["identifier"]
    e = app.get("Entitlements") if app else None
    said = lambda key, wanted: "missing" if app is None or key not in app else "returned" if app[key] == wanted else "different"
    ours = [p for p in first.profiles if p["team"] == team and p["identifier"].lower() == name.lower()]
    state = first.state()
    if state[1] == "empty":
        listed = "not_listed"
    elif state[0] != probe.PASS:
        listed = "unreadable"
    elif not ours:
        listed = "not_listed"
    else:
        listed = "listed_and_same" if any(p["digest"] == profile["digest"] for p in ours) and len(ours) == 1 else "listed_but_different"
    return {
        "app": "present" if app else "missing",
        "name_and_team": "missing" if not isinstance(e, dict) else "same" if (
            e.get("application-identifier"), e.get("com.apple.developer.team-identifier")) == ("%s.%s" % (team, name), team) else "different",
        "permissions": "missing" if not isinstance(e, dict) else "same" if e == entitlements(team, name) else "different",
        "signer_name": "missing" if app is None or not probe.text(app.get("SignerIdentity")) else "same" if app["SignerIdentity"] == certificate_name else "different",
        "control_key": said(CONTROL, "present"), "marker": said(MARKER, trial["marker"]),
        "profile": listed, "profiles_again": twice(first, again),
        "profiles_listed": len(first.found), "profiles_of_the_test_app": len(ours)}


def twice(first, again):
    """Whether two lists of profiles in a row say the same: both complete and equal, or both empty."""
    if first.state()[0] == probe.PASS:
        return {probe.PASS: "same", probe.UNAVAILABLE: "different"}.get(again.same(first)[0], "unreadable") if again.state()[0] == probe.PASS else "unreadable"
    if first.state()[1] == "empty":
        return "same" if again.state()[1] == "empty" else "different" if again.state()[0] == probe.PASS else "unreadable"
    return "unreadable"


WORDS = {"present", "missing", "same", "different", "returned", "not_listed", "unreadable", "listed_and_same", "listed_but_different",
         "installed", "refused", "no_answer", "free", "paid"}
KEYS = {"schema", "revision", "program", "os", "build", "install_answer", "app", "name_and_team", "permissions", "signer_name", "control_key",
        "marker", "profile", "profiles_again", "profiles_listed", "profiles_of_the_test_app", "result"}


def only_words(report):
    for k, v in report.items():
        good = k in KEYS and (v is None or type(v) is int or isinstance(v, str) and (
            v in WORDS or k in probe.SHAPES and re.fullmatch(probe.SHAPES[k], v) or k == "result" and v == "corroborated_by_ios_records"))
        if not good:
            raise Stop("The report had something in it that doesn't belong there. It was not kept.")


def result(found):
    """At best that iOS's records agree with what was signed. Never that the signer is proven."""
    agrees = found["app"] == "present" and all(found[k] == "same" for k in ("name_and_team", "permissions", "signer_name")) and \
        found["profile"] == "listed_and_same" and found["profiles_again"] == "same"
    return "corroborated_by_ios_records" if agrees else None


# The trial itself.

class Trial:
    def __init__(self, folder, status=lambda text, percent=None: None):
        check_trial()
        self.folder, self.status = folder, status
        self.ledger = l.Ledger(folder)          # Setup's lock: neither runs while the other does.
        try:
            self.record = Record(folder)
        except BaseException:
            self.ledger.close()
            raise

    def close(self):
        self.ledger.close()

    def look(self, account, team, phone_):
        return inventory(account, team, phone_, self.ledger, self.folder, files.now())

    def plan(self, seen):
        """[what the owner agrees to]. Changes nothing."""
        if self.record.trial is not None:
            raise Stop("The trial was started before. It is never started again. Run: trial show")
        found = problems(seen)
        if found:
            raise Stop("The trial can't start: %s. Nothing was changed." % ", ".join(found))
        name = seen["identifier"]
        return [("identity", "A test app called %s is installed on this iPhone. It is not Continuum and shares nothing with your apps." % name),
                ("app-id", "Apple is asked for the App ID %s, once. It stays used until Apple frees it." % name),
                ("profile", "Apple is asked once for its profile, for this iPhone and the certificate you have. No certificate or device is added."),
                ("install", "The iPhone is asked once to install it. Nothing is installed over an app, and nothing is deleted or renewed."),
                ("exclusive", "Until this is finished, nothing else may ask for App IDs with this Apple ID.")]

    def begin(self, seen, agreed):
        asked = sorted(code for code, _ in self.plan(seen))
        if sorted(agreed) != asked:
            raise Stop("Nothing was changed.")
        p = seen["phone"]
        self.record.begin({"id": str(uuid.uuid4()), "team": seen["team"], "identifier": seen["identifier"], "udid": p["udid"], "os": p["os"],
                           "build": p["build"], "certificate": seen["certificate"]["fingerprint"], "agreed": asked, "app_id": None,
                           "profile": None, "signed": None, "upload": None, "dispatched": False, "answer": None,
                           "marker": "trial-" + uuid.uuid4().hex})

    def same_phone(self, facts):
        t = self.record.trial
        if (facts["udid"], facts["os"], facts["build"]) != (t["udid"], t["os"], t["build"]):
            raise Stop("This is another iPhone or another iOS version than the trial was agreed for. Nothing more is done.")

    def run(self, account, team, phone_, path):
        t = self.record.trial
        if t is None:
            raise Stop("The trial wasn't agreed to yet. Nothing was changed.")
        if team.id != t["team"]:
            raise Stop("This is another Apple ID than the trial was agreed for.")
        self.same_phone(phone_.facts())
        if t["dispatched"]:
            return self.finish(phone_)
        seen = self.look(account, team, phone_)
        found = problems(seen, t)
        if found:
            raise Stop("The trial can't go on: %s. Nothing more was asked." % ", ".join(found))
        certificate = seen["certificate"]
        if certificate["fingerprint"] != t["certificate"]:
            raise Stop("The certificate changed since the trial was agreed. Nothing more is done.")
        check_package(path)                 # Before anything is asked for.
        app = self.app_id(account, team, seen)
        profile = self.profile(account, team, app, certificate)
        return self.install(phone_, path, certificate, profile)

    def app_id(self, account, team, seen):
        """The one App ID, through the account ledger: written down before it is asked, and never asked again without an answer."""
        t, name, now = self.record.trial, self.record.trial["identifier"], files.now()
        portal_ = seen["portal"]
        if t["app_id"] == "asked" and self.ledger.is_open(name, team.id):
            if name not in self.ledger.check_requests(portal_, now):
                raise Stop("Apple hasn't confirmed the App ID yet. It is not asked for again. Try again later.")
        elif not portal_.has(name):
            if t["app_id"] not in (None, "notSent"):
                raise Stop("The App ID that was asked for isn't there. It is not asked for again. Nothing more is done.")
            if not portal_.is_current(team.id, now) or portal_.remaining < BUDGET["app_ids"] or self.ledger.reserved(team.id):
                raise l.PortalUnusable()
            taken = files.to_swift(portal_.taken)
            if not all(r["team"] != team.id or taken > max(r["askedAt"], r.get("checkedAt", r["askedAt"])) for r in self.ledger.record["requests"]):
                raise l.PortalUnusable()

            def asked(record):
                record["requests"] = [r for r in record["requests"] if not l._is(r, name, team.id)]
                record["requests"].append({"team": team.id, "identifier": name, "askedAt": files.to_swift(now), "state": "unknown", "checks": 0})
            self.ledger._save(asked)
            self.record.save(app_id="asked")
            account.guard.allow("addAppId")
            try:
                account.ask_app_id(team, name)
            except l.NotSent:
                def undo(record):
                    for r in record["requests"]:
                        if l._is(r, name, team.id):
                            r["state"] = "notSent"
                self.ledger._save(undo)
                self.record.save(app_id="notSent")
                raise
            except Exception:
                raise Stop("Apple didn't answer clearly about the App ID. It is not asked for again. Try again later: only its list is read.") from None
            portal_, _ = account.app_ids(team)
            if name not in self.ledger.check_requests(portal_, files.now()):
                raise Stop("Apple hasn't confirmed the App ID yet. It is not asked for again. Try again later.")
        self.record.save(app_id="present")
        _, apps = account.app_ids(team)
        if name.lower() not in apps:
            raise l.PortalUnusable()
        return apps[name.lower()]

    def profile(self, account, team, app, certificate):
        t, now = self.record.trial, files.now()
        if t["profile"] is None:
            self.record.save(profile="asked")
            account.guard.allow("downloadTeamProvisioningProfile")
            try:
                data = account.service.profile(team.id, app)
            except Exception:
                raise Stop("Apple didn't send the profile. It is not asked for again. Nothing more is done.") from None
            found = apple.read_profile(data)
            self.record.save(profile={"digest": found["digest"], "until": found["until"], "data": base64.b64encode(data).decode()})
        elif t["profile"] == "asked":
            raise Stop("A profile was asked for and its answer was lost. It is not asked for again. Nothing more is done.")
        found = apple.read_profile(files.b64(self.record.trial["profile"]["data"]))
        if not fits(found, t["team"], t["identifier"], certificate, t["udid"], now):
            raise Stop("Apple's profile doesn't fit the test app alone. Nothing was installed.")
        return found

    def staged(self, name):
        return os.path.join(self.folder, "trial-staged-%s.ipa" % name)

    def install(self, phone_, path, certificate, profile):
        t = self.record.trial
        if t["upload"] is None:
            self.record.save(upload=str(uuid.uuid4()))
        name = self.record.trial["upload"]
        signed = self.staged(name)
        try:
            sign(path, signed, t["identifier"], t["team"], certificate, profile, t["marker"], self.status)
            done, code = check_signed(signed, path, t["identifier"], t["team"], certificate, profile, t["marker"], t["udid"], files.now())
            if trust.digest(path) != (PACKAGE["size"], PACKAGE["sha256"]):
                raise Stop("The test package changed while it was signed. Nothing was installed.")
            self.record.save(signed={"size": done[0], "sha256": done[1], "cdhashes": code, "profile": profile["digest"],
                                     "certificate": certificate["fingerprint"], "unsigned": PACKAGE["sha256"]})
            remote = phone_.upload(signed, "trial-" + name, done, self.status)
        finally:
            try:
                os.remove(signed)
            except OSError:
                pass
        facts = phone_.facts()
        self.same_phone(facts)
        if phone_.test_app(t["identifier"]) is not None:
            raise Stop("An app with the test name is on the iPhone now. Nothing is installed over it.")
        if profile["until"] <= files.now():
            raise Stop("The profile ran out in the meantime. Nothing was installed.")
        self.status("Installing")
        try:
            answer = phone_.install(remote, lambda: self.record.save(dispatched=True, boot=facts["boot"], remote=remote))
        except phone.NotAsked:
            raise
        except Exception:
            if not self.record.trial["dispatched"]:
                raise
            answer = None
        self.record.save(answer={True: "installed", False: "refused", None: "no_answer"}[answer])
        return self.finish(phone_)

    def finish(self, phone_):
        """The report: once, then only shown again."""
        path = os.path.join(self.folder, REPORT)
        kept = files.read(path)
        if kept is not None:
            return files.loads(kept)
        t = self.record.trial
        profile = apple.read_profile(files.b64(t["profile"]["data"]))
        found = read_back(phone_, t, profile, profile["certificates"].get(t["certificate"]))
        commit, digest = probe.revision()
        report = dict({"schema": 1, "revision": commit, "program": digest, "os": t["os"], "build": t["build"], "install_answer": t["answer"] or "no_answer"},
                      **found)
        report["result"] = result(found)
        only_words(report)
        files.write(path, json.dumps(report, indent=1).encode())
        if t["answer"] in ("installed", "refused") and t.get("remote"):
            try:
                phone_.remove(["trial-" + t["upload"]])
            except Exception:
                pass                        # Only the package without a key is left. iOS removes staged files by itself.
        return report


def main(arguments=None):
    words = sys.argv[1:] if arguments is None else arguments
    check_trial()
    if not words or words[0] not in ("inventory", "run", "show") or len(words) > (2 if words[0] == "run" else 1):
        raise Stop(__doc__.split("\n")[0])
    os.umask(0o077)
    home = program.folder()
    os.makedirs(home, mode=0o700, exist_ok=True)
    os.environ["BARISTORE_HOME"] = os.path.join(home, "tools")
    if words[0] == "show":
        kept = files.read(os.path.join(home, REPORT))
        if kept is None:
            raise Stop("There is no report yet.")
        return program.say(kept.decode())
    t = Trial(home, program.status)
    phone_ = None
    try:
        phone_ = connect(program.status)
        say = program.say
        say("Your password goes to Apple only. It is not saved.")
        account = sign_in(input("Apple ID: ").strip(), __import__("getpass").getpass("Password: "), program.ask_code, program.status)
        team = account.team(program.choose_team)
        if words[0] == "inventory":
            return say(json.dumps(summary(t.look(account, team, phone_)), indent=1))
        if t.record.trial is None:
            seen = t.look(account, team, phone_)
            asked = t.plan(seen)
            for _, line in asked:
                say("- " + line)
            t.begin(seen, [code for code, _ in asked] if program.yes("Go on?") else [])
        say(json.dumps(t.run(account, team, phone_, words[1] if len(words) > 1 else "Trial-unsigned.ipa"), indent=1))
    finally:
        if phone_ is not None:
            phone_.close()
        t.close()


if __name__ == "__main__":
    try:
        main()
    except (Stop, KeyboardInterrupt, EOFError) as e:
        sys.exit(str(e) or "Stopped. Nothing is repeated by itself.")
    except Exception as e:
        sys.exit("Something went wrong (%s). Nothing is repeated by itself. Send this line." % type(e).__name__)

"""python3 -m continuum_setup.trial inventory [--anisette=new,io] | preflight [--anisette=new,io] | run PACKAGE | look | show

One first installation of a separate test app, once, to see what iOS says about an app that was just signed
(qualification/FIRST_INSTALL_TRIAL.md). It is not Continuum: no extension, no shared storage, no shared keychain, and a
name that no other app has. It is switched off by its own switch, TRIAL, and nothing else opens it.

`preflight` signs in to nothing: before any Apple ID is asked for, whether Apple, the anisette servers and this iPhone answer.
`inventory` runs it first, and asks before it signs in. Then it only reads: the account, its certificates, App IDs and devices, and on the iPhone the number of
developer-signed apps and whether an app with the test name is there. `run` shows exactly what will be asked, and after a
yes asks for one App ID and one profile, signs with a certificate whose key is here already, and asks the iPhone once to
install. Every request is written down before it is sent. If the iPhone restarts, or anything is interrupted, refused or
unclear, the trial ends there. `look` only reads, ever: whether Apple has the App ID that wasn't confirmed, and after the
request to install, what iOS says about the test app. The report has words and numbers only.

It uses the pairing of the two diagnostics (Documents/.continuum-diagnostic/tools) and only reads it. Sign-in and signing key
are Setup's (Documents/.continuum-setup/tools)."""

import base64
import json
import os
import plistlib
import re
import sys
import uuid
import zipfile

from baristore import crypto, der
from baristore.apple import gsa, portal
from baristore.device import session
from baristore.pairing import identity, netinfo
from baristore.sign import bundle, codesign

from . import Stop, __main__ as program, apple, files, journal, ledger as l, package, phone, probe, trust, verify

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


def check_trial(reading=False):
    """TRIAL opens all of it. TRIAL_INVENTORY opens only what `inventory` needs, which reads: no permit, no plan, no run."""
    from . import TRIAL, TRIAL_INVENTORY
    if not (TRIAL or reading and TRIAL_INVENTORY):
        raise Stop("This is a test build. The trial can't sign in, sign or change an iPhone yet.")


def identifier(team):
    return "%s.%s" % (BASE, team)


def entitlements(team, name):
    """What the test app may do: nothing beyond being itself. No keychain group, no app group."""
    return {"application-identifier": "%s.%s" % (team, name), "com.apple.developer.team-identifier": team, "get-task-allow": True}


class Blocked(Stop):
    def __init__(self, what):
        super().__init__("The trial stopped itself from asking for %s. Nothing was sent." % what)


def app_id_body(name):
    """What apple.Account.ask_app_id sends for the test app, exactly."""
    return {"identifier": name, "name": portal.clean_name("Continuum " + name.rsplit(".", 1)[-1])}


class Guard:
    """Wraps the account's only way out (portal.Portal.call: the team goes into the request there). Once a team is bound every request
    has to be for it. Lists are let through without a body; a change only with the one permit `allow` gave, for exactly this
    endpoint, team and body, once."""

    def __init__(self, service):
        if not hasattr(service, "unguarded"):
            service.unguarded = service.call
        self.service, self.real, self.team, self.permit, self.sent = service, service.unguarded, None, None, []
        service.call = self.call

    def bind(self, team):
        if self.team not in (None, team):
            raise Blocked("another team")
        self.team = team

    def allow(self, endpoint, team, body):
        check_trial()
        if endpoint not in CHANGES or self.team is None or team != self.team:
            raise Blocked(endpoint)
        self.permit = (endpoint, team, json.dumps(body, sort_keys=True))

    def call(self, endpoint, team=None, body=None, watch=False):
        if watch or not isinstance(endpoint, str):
            raise Blocked("a watch")
        if endpoint == "listTeams":
            if team is not None or body:
                raise Blocked(endpoint)
        elif self.team is None or team != self.team:
            raise Blocked("another team")
        elif endpoint in READS:
            if body:
                raise Blocked(endpoint)
        elif self.permit != (endpoint, team, json.dumps(body, sort_keys=True)):
            raise Blocked(endpoint)
        else:
            self.permit = None
        self.sent.append(endpoint)
        return self.real(endpoint, team, body, watch)


def sign_in(email, password, ask, status):
    """Like apple.sign_in, behind the trial's own switch."""
    check_trial(reading=True)
    apple.restrict()
    gs, account = apple.authenticate(email, password, lambda p: ask(*apple.question(p)), status)
    return guarded(apple.Account(portal.Portal(gs, account)))


def guarded(account):
    account.guard = Guard(account.service)
    return account


def choose(account, pick):
    """The team, and from then on only it."""
    team = account.team(pick)
    account.guard.bind(team.id)
    return team


# The pairing of the two diagnostics. Only read: it stays where it is, and nothing is written into its folder.

def diagnostic():
    return os.path.join(probe.folder(), "tools")


class Pairing:
    def __init__(self, tools):
        try:
            data, host = files.read(os.path.join(tools, "pairing.plist")), files.read(os.path.join(tools, "host-uuid"), 64)
            self.record = identity.PairingRecord.from_bytes(data) if data else None
            self.host = uuid.UUID(host.decode().strip()).bytes if host else None
        except (OSError, ValueError, UnicodeDecodeError):
            self.record = self.host = None
        if self.record is None or self.host is None:
            raise Stop("The pairing of the diagnostics isn't there or can't be read. The trial makes none. Nothing was asked.")
        if not self.record.peer.public_key:
            raise Stop("The pairing of the diagnostics can't prove that it is this iPhone. Nothing was asked.")


class TrialPhone(phone.Phone):
    """The iPhone this runs on, through the pairing of the diagnostics. Behind the trial's switch, not LIVE."""

    def __init__(self, pairing, where):
        self.opens()
        if where[0] != session.LOOPBACK or session.override_endpoint() or not pairing.record.peer.public_key:
            raise Stop("The trial only uses this iPhone, through a pairing that proves it. Nothing was asked.")
        # The handshake presents the host UUID of the diagnostics, as they did. BariStore would make a new one here otherwise.
        real = session.host_uuid
        session.host_uuid = lambda: pairing.host
        try:
            self.record, self.session = pairing.record, session.Session(pairing.record, where, True)
        finally:
            session.host_uuid = real

    def opens(self):
        check_trial(reading=True)

    # What Setup's phone can do beyond this: list everything, add a profile, write into an app's storage. Not the trial's.
    def read(self, *_):
        raise Blocked("a look at every app")

    def add_profile(self, *_):
        raise Blocked("a profile on the iPhone")

    def give_pairing(self, *_):
        raise Blocked("a file in an app")

    take_back_pairing = give_pairing

    # The three that write to the iPhone: only with TRIAL, also when called directly. The inventory alone can't reach them.
    def upload(self, *a):
        check_trial()
        return super().upload(*a)

    def install(self, *a):
        check_trial()
        return super().install(*a)

    def remove(self, *a):
        check_trial()
        return super().remove(*a)

    def facts(self):
        p = self.session.properties
        said = {"udid": p.get("UniqueDeviceID"), "boot": p.get("BootSessionUUID"), "os": p.get("OSVersion"), "build": p.get("BuildVersion")}
        if not all(isinstance(v, str) and v for v in said.values()):
            raise Stop("The iPhone doesn't say which start or iOS version this is. Nothing was changed.")
        return dict(said, model=phone.model_name(p.get("ProductType")))

    def test_app(self, name):
        """What iOS says about the test app, and about nothing else. Also the proof that this connection, of this start of the iPhone, still works."""
        found = probe.looked_up(self.session, {"Command": "Lookup", "ClientOptions": {
            "ApplicationType": probe.EVERY, "BundleIDs": [name],
            "ReturnAttributes": ["CFBundleIdentifier", "ApplicationType", "Path", "SignerIdentity", "Entitlements", CONTROL, MARKER]}})
        if any(i.lower() != name.lower() for i in found):
            raise probe.Malformed()
        return next(iter(found.values()), None)

    def own_apps(self):
        """How many apps signed by a personal or paid Apple ID there are. Only the number is kept."""
        return sum(1 for a in phone.listed(self.session, "User", ("CFBundleIdentifier", "Entitlements")) if probe.is_own(a))

    def profiles(self):
        return probe.Answer(self.session)


def connect(status, kind=None):
    """Through the loopback VPN, the way the diagnostics found the iPhone: no port is written down."""
    kind = kind or TrialPhone
    pairing = Pairing(diagnostic())
    limit = probe.Limit(60)
    probe.loops(limit)
    status("Looking for this iPhone")
    return kind(pairing, probe.find(limit))


# Before the sign-in, with no Apple ID: whether all that the inventory needs answers. Only fixed words and numbers are shown.

APPLE = ("https://gsa.apple.com/", "https://developerservices2.apple.com/")
SAID = {True: "yes", False: "no", None: "can't be told"}


def preflight(status, find=None):
    """(lines, ready). Nothing is signed in, sent with an Apple ID or changed: Apple's two hosts asked for their front page only
    (HEAD), through Continuum's own client (BariStore's trust in Apple's roots; only Apple and the chosen servers); each chosen
    anisette server asked what it is (client_info, as a sign-in asks first); the network; and this iPhone found through the
    diagnostics' pairing, read only, and let go. `find`: connect, or a pretend one."""
    apple.restrict()
    commit, program_ = probe.revision()
    lines, ready = ["Preflight (Continuum's own words; no Apple ID was asked for or sent):", "  program: %s" % program_], True
    client = apple.Client(timeout=15, fresh=True)
    for url in APPLE:
        host = url.split("/")[2]
        status("Checking %s" % host)
        try:
            r = client.head(url)
            r.close()
        except Exception as e:
            ready = False
            lines.append("  %s: not reached (%s)" % (host, apple.network(e) or "it failed"))
            continue
        # An answer to a front page without a sign-in: 404 and 401 are what Apple's hosts give. A redirect, 429 or 5xx is not ready.
        if 300 <= r.status < 400 or r.status == 429 or r.status >= 500:
            ready = False
            lines.append("  %s: reached, but not ready (HTTP %d%s)" % (
                host, r.status, ": redirected" if r.status < 400 else ": too many requests" if r.status == 429 else ": unavailable"))
        else:
            lines.append("  %s: reached (HTTP %d)" % (host, r.status))
    answered = 0
    for name in apple.CHOSEN:
        status("Asking the anisette server %s" % name)
        try:
            apple.REAL["advertised"](client, apple.SERVERS[name])
        except Exception as e:
            lines.append("  anisette %s: %s" % (name, apple.headers_fault(e)))
            continue
        answered += 1
        lines.append("  anisette %s: answered" % name)
    ready = ready and answered > 0
    lines.append("  Anisette connection check: client-info only; actual cached headers are checked before the sign-in page.")
    wifi = netinfo.wifi_joined()
    lines.append("  Wi-Fi: %s; mobile data: %s" % (SAID[wifi], SAID[netinfo.cellular_up()]))
    if wifi is False:                   # BariStore's own rule: iOS takes no connection on mobile data alone. Not even tried.
        ready, found = False, None
        lines.append("  iPhone: not tried (not on Wi-Fi: the iPhone takes no connection on mobile data alone)")
    else:
        try:
            found = (find or connect)(status)
        except Exception as e:
            found = e
    if isinstance(found, Exception):
        e = found
        ready = False
        lines.append("  iPhone: not found (%s)" % (
            "the loopback VPN didn't answer: is LocalDevVPN on?" if isinstance(e, session.NoRoute) else
            "its pairing service didn't answer" if isinstance(e, session.OpenError) else
            "no answer in time" if isinstance(e, TimeoutError) else str(e) if type(e) is Stop else type(e).__name__))
    elif found is not None:
        found.close()
        lines.append("  iPhone: found through the existing pairing, read only")
    lines.append("  Network checks passed; cached-header readiness still required." if ready else "  Not ready: nothing was signed in. Don't sign in for now: send these lines.")
    return lines, ready


# The trial's own record, in Setup's folder, under the lock of the account ledger.

STEPS = (None, "asked", "notSent", "present")


class Record:
    def __init__(self, folder):
        self.path = os.path.join(folder, RECORD)
        try:
            data = files.read(self.path)
            self.data = files.loads(data) if data is not None else {"schema": 2, "trial": None}
            t = self.data["trial"]
            if self.data["schema"] != 2 or t is not None and (not uuid.UUID(t["id"]) or t["identifier"] != identifier(t["team"]) or
                                                               t["app_id"] not in STEPS or type(t["dispatched"]) is not bool or
                                                               not isinstance(t["uploads"], list) or not isinstance(t["agreed"], dict)):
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
            raise Stop("The trial was started before. It is never started again. Run: trial look")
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
        "setup_waits": bool(waiting.attempt or waiting.record["asked"] or waiting.record["uploads"] or journal.prerequisite_waits(folder, certificates=False)),
        "open": [r["identifier"] for r in ledger.open(team.id)], "plans": [p["flow"] for p in ledger.record["plans"] if p["team"] == team.id],
        "certificate_list": certificate_list(account, team, now)}


# What may be said about each listed certificate: only these words, and dates.
KINDS = ("Apple Development", "iPhone Developer", "Apple Distribution", "iPhone Distribution")
MAKERS = ("AltStore", "SideStore", "BariStore", "LiveContainer", "Sideloadly")


def certificate_list(account, team, now):
    """Each certificate the team lists, in words: its kind and the tool that asked for it (each only from a fixed list, else
    "other"), the days it is valid, whether it works now, and whether Continuum's key is its key. Nothing that identifies the
    certificate, the team or a person: no serial, no name, no number. Only reads, and makes no key."""
    key, out = portal.load_key(), []
    key_file = "here" if key is not None else ("unreadable" if os.path.lexists(apple.state.mine("signing-key.der")) else "none")
    for c in account.service.certificates(team.id):
        content = portal._content(c)
        try:
            info = der.cert_info(content) if content else None
        except (ValueError, IndexError, TypeError):
            info = None
        if info is None:
            out.append({"kind": "unreadable", "made_by": "other", "valid_from": None, "valid_until": None, "works_now": False,
                        "key_here": False})
            continue
        kind = (der.name_value(info.subject, "2.5.4.3") or "").split(":", 1)[0].strip()
        maker = portal._s(c, "machineName")
        out.append({"kind": kind if kind in KINDS else "other", "made_by": maker if maker in MAKERS else "other",
                    "valid_from": day(info.not_before), "valid_until": day(info.not_after),
                    "works_now": info.not_before <= now < info.not_after,
                    "key_here": key is not None and portal.spki_matches(info.spki, crypto.rsa_public_pkcs1(key))})
    return {"key_file": key_file, "certificates": sorted(out, key=lambda c: (c["valid_until"] or "", c["kind"], c["made_by"]))}


def day(seconds):
    import time
    return time.strftime("%Y-%m-%d", time.gmtime(seconds))


def usable(own, team, now):
    """The certificate whose key is here, if it is the team's and works now. Never a new one."""
    if own is None or own["team"] != team.id or not own["has_key"] or not own["from"] <= now < own["until"] or not own["serial"]:
        return None
    return dict(own, name=der.name_value(der.cert_info(own["der"]).subject, "2.5.4.3") or "")


def problems(seen):
    """Why the trial can't start, as words. Empty if it can."""
    out = []
    if seen["setup_waits"]:
        out.append("setup_waits")
    if seen["plans"]:
        out.append("another_plan")
    if seen["open"]:
        out.append("unconfirmed_request")
    if seen["certificate"] is None:
        out.append("no_usable_certificate")
    if not seen["device"]:
        out.append("device_not_registered")
    if seen["on_phone"]:
        out.append("name_on_phone")
    if seen["on_account"]:
        out.append("name_on_account")
    if seen["app_ids_left"] < BUDGET["app_ids"]:
        out.append("no_app_id_left")
    if seen["free"] and seen["own_apps"] >= FREE_APPS:
        out.append("three_apps")
    return out


def summary(seen):
    """Only words and numbers."""
    return {"account": "free" if seen["free"] else "paid", "app_ids_left": min(seen["app_ids_left"], 999), "name_on_account": seen["on_account"],
            "certificates": seen["certificates"], "usable_certificate": seen["certificate"] is not None, "device_registered": seen["device"],
            "name_on_phone": seen["on_phone"], "developer_signed_apps": seen["own_apps"], "setup_waits": seen["setup_waits"],
            "open_requests": len(seen["open"]), "plans": len(seen["plans"]), "problems": problems(seen),
            "certificate_list": seen["certificate_list"]}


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
    """At best that iOS's records agree with what was signed. Never that the signer is proven. A key that iOS doesn't tell leaves
    that open; one that it tells otherwise speaks against it."""
    agrees = found["app"] == "present" and all(found[k] == "same" for k in ("name_and_team", "permissions", "signer_name")) and \
        found["profile"] == "listed_and_same" and found["profiles_again"] == "same" and \
        all(found[k] in ("returned", "missing") for k in ("marker", "control_key"))
    return "corroborated_by_ios_records" if agrees else None


# The trial itself.

def bound(seen):
    """What the owner agrees to, as it was read. A mutation needs a fresh reading that is the same."""
    c, p = seen["certificate"], seen["phone"]
    return {"team": seen["team"], "identifier": seen["identifier"], "udid": p["udid"], "os": p["os"], "build": p["build"], "boot": p["boot"],
            "certificate": c["fingerprint"] if c else None, "certificates": seen["certificates"], "app_ids_left": seen["app_ids_left"],
            "own_apps": seen["own_apps"], "device": seen["device"], "free": seen["free"]}


class Trial:
    def __init__(self, folder, status=lambda text, percent=None: None):
        check_trial(reading=True)
        self.folder, self.status = folder, status
        self.mine = None                        # The trial this very run began. Only for it, and only now, is anything asked.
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
        check_trial()
        if self.record.trial is not None:
            raise Stop("The trial was started before. It is never started again. Run: trial look")
        found = problems(seen)
        if found:
            raise Stop("The trial can't start: %s. Nothing was changed." % ", ".join(found))
        name, c = seen["identifier"], seen["certificate"]
        left = "%d App IDs are left; afterwards %d." % (seen["app_ids_left"], seen["app_ids_left"] - 1) if seen["free"] else "It is a paid account."
        return [("identity", "A test app called %s is installed on this iPhone. It is not Continuum and shares nothing with your apps." % name),
                ("app-id", "Apple is asked for the App ID %s, once. It stays used until Apple frees it. %s" % (name, left)),
                ("certificate", "It is signed with the certificate %s (serial %s, valid until %s), whose key is here. No certificate is made, changed "
                                "or revoked. The account has %d valid certificates." % (
                                    c["name"], c["serial"], __import__("time").strftime("%Y-%m-%d", __import__("time").gmtime(c["until"])), seen["certificates"])),
                ("profile", "Apple is asked once for its profile, for this iPhone. No device is added."),
                ("install", "The iPhone is asked once to install it. Nothing is installed over an app, and nothing is deleted or renewed. "
                            "There are %d developer-signed apps on it now." % seen["own_apps"]),
                ("once", "If the iPhone restarts, or anything is interrupted, refused or unclear, the trial ends there. Later runs only look. "
                         "Another attempt needs a new review."),
                ("exclusive", "Until this is finished, nothing else may ask for App IDs with this Apple ID.")]

    def begin(self, seen, agreed):
        check_trial()
        asked = sorted(code for code, _ in self.plan(seen))
        if sorted(agreed) != asked:
            raise Stop("Nothing was changed.")
        b = bound(seen)
        self.record.begin({"id": str(uuid.uuid4()), "team": b["team"], "identifier": b["identifier"], "agreed": b, "codes": asked,
                           "started": False, "app_id": None, "profile": None, "signed": None, "uploads": [], "remote": None,
                           "dispatched": False, "answer": None, "ended": None, "marker": "trial-" + uuid.uuid4().hex})
        self.mine = self.record.trial["id"]

    def check(self, phone_, dispatched=False):
        """Right before each request and before reading back: this iPhone, this iOS, this start, and a connection that still answers."""
        t = self.record.trial
        a, f = t["agreed"], phone_.facts()
        if (f["udid"], f["os"], f["build"]) != (a["udid"], a["os"], a["build"]):
            raise Stop("This is another iPhone or another iOS version than the trial was agreed for. Nothing more is done.")
        if f["boot"] != a["boot"]:
            raise Stop("The iPhone was restarted since the trial was agreed. Nothing more is asked or read.")
        app = phone_.test_app(t["identifier"])     # Over this connection: it ends when the iPhone restarts.
        if app is not None and not dispatched:
            raise Stop("An app with the test name is on the iPhone. Nothing is installed over it.")
        return app

    def end(self, why):
        self.record.save(ended=why)

    def run(self, account, team, phone_, path):
        """Everything the trial asks for, in the run that the owner agreed to, once."""
        check_trial()
        t = self.record.trial
        if t is None or self.mine != t["id"] or t["started"]:
            raise Stop("Only the run that was agreed to asks for anything, and only once. Run: trial look")
        self.mine = None                        # Whatever happens now, this run can't start it again either.
        self.record.save(started=True)
        try:
            if team.id != t["team"] or account.guard.team != t["team"]:
                raise Stop("This is another Apple ID than the trial was agreed for.")
            self.check(phone_)
            seen = self.look(account, team, phone_)
            found = problems(seen)
            if found or bound(seen) != t["agreed"]:
                raise Stop("Something changed since you agreed (%s). Nothing was asked." % (", ".join(found) or "the account or the iPhone"))
            check_package(path)             # Before anything is asked for.
            self.check(phone_)
            app = self.app_id(account, team, seen)
            self.check(phone_)
            profile = self.profile(account, team, app, seen["certificate"])
            self.install(phone_, path, seen["certificate"], profile)
        except BaseException as e:
            if self.record.trial["ended"] is None:
                self.end("dispatched" if self.record.trial["dispatched"] else "stopped")
            if not self.record.trial["dispatched"] or not isinstance(e, Exception):
                raise
            raise Stop("The iPhone was asked to install. What happened is only read now: run trial look.") from None
        self.end("dispatched")
        return self.finish(phone_)

    def app_id(self, account, team, seen):
        """The one App ID, through the account ledger: written down before it is asked, and never asked again."""
        name, now, portal_ = self.record.trial["identifier"], files.now(), seen["portal"]
        if portal_.has(name) or not portal_.is_current(team.id, now) or portal_.remaining < BUDGET["app_ids"] or self.ledger.reserved(team.id):
            raise l.PortalUnusable()
        taken = files.to_swift(portal_.taken)
        if not all(r["team"] != team.id or taken > max(r["askedAt"], r.get("checkedAt", r["askedAt"])) for r in self.ledger.record["requests"]):
            raise l.PortalUnusable()

        def asked(record):
            record["requests"] = [r for r in record["requests"] if not l._is(r, name, team.id)]
            record["requests"].append({"team": team.id, "identifier": name, "askedAt": files.to_swift(now), "state": "unknown", "checks": 0})
        self.ledger._save(asked)
        self.record.save(app_id="asked")
        account.guard.allow("addAppId", team.id, app_id_body(name))
        try:
            account.ask_app_id(team, name)
        except l.NotSent:
            def undo(record):
                for r in record["requests"]:
                    if l._is(r, name, team.id):
                        r["state"] = "notSent"
            self.ledger._save(undo)
            self.record.save(app_id="notSent")
            raise Stop("Apple couldn't be reached, and nothing was asked. The trial ends here: another attempt needs a new review.") from None
        except Exception:
            raise Stop("Apple didn't answer clearly about the App ID. It is not asked for again. Later: trial look, which only reads.") from None
        portal_, apps = account.app_ids(team)
        if name not in self.ledger.check_requests(portal_, files.now()):
            raise Stop("Apple hasn't confirmed the App ID yet. It is not asked for again. Later: trial look, which only reads.")
        self.record.save(app_id="present")
        app = apps.get(name.lower())
        if app is None or app.identifier.lower() != name.lower():
            raise l.PortalUnusable()
        return app

    def profile(self, account, team, app, certificate):
        t = self.record.trial
        self.record.save(profile="asked")
        account.guard.allow("downloadTeamProvisioningProfile", team.id, {"appIdId": app.id})
        try:
            data = account.service.profile(team.id, app)
        except Exception:
            raise Stop("Apple didn't send the profile. It is not asked for again. The trial ends here.") from None
        found = apple.read_profile(data)
        self.record.save(profile={"digest": found["digest"], "until": found["until"], "data": base64.b64encode(data).decode()})
        if not fits(found, t["team"], t["identifier"], certificate, t["agreed"]["udid"], files.now()):
            raise Stop("Apple's profile doesn't fit the test app alone. Nothing was installed.")
        return found

    def staged(self, name):
        return os.path.join(self.folder, "trial-staged-%s.ipa" % name)

    def install(self, phone_, path, certificate, profile):
        """One upload under a name of its own, written down first, and one request to install it."""
        t, name = self.record.trial, str(uuid.uuid4())
        self.record.save(uploads=t["uploads"] + [name])
        signed = self.staged(name)
        sign(path, signed, t["identifier"], t["team"], certificate, profile, t["marker"], self.status)
        done, code = check_signed(signed, path, t["identifier"], t["team"], certificate, profile, t["marker"], t["agreed"]["udid"], files.now())
        if trust.digest(path) != (PACKAGE["size"], PACKAGE["sha256"]):
            raise Stop("The test package changed while it was signed. Nothing was installed.")
        self.record.save(signed={"size": done[0], "sha256": done[1], "cdhashes": code, "profile": profile["digest"],
                                 "certificate": certificate["fingerprint"], "unsigned": PACKAGE["sha256"], "upload": name})
        self.check(phone_)
        remote = phone_.upload(signed, "trial-" + name, done, self.status)
        self.record.save(remote=remote)
        self.check(phone_)
        if profile["until"] <= files.now():
            raise Stop("The profile ran out in the meantime. Nothing was installed.")
        self.status("Installing")
        try:
            answer = phone_.install(remote, lambda: self.record.save(dispatched=True))
        except phone.NotAsked:
            raise
        except Exception:
            if not self.record.trial["dispatched"]:
                raise
            answer = None
        self.record.save(answer={True: "installed", False: "refused", None: "no_answer"}[answer])
        if answer is not None:
            # Only when the answer is certain: then nothing can use the package any more.
            os.remove(signed)
            try:
                phone_.remove(["trial-" + name])
            except Exception:
                pass

    def finish(self, phone_):
        """The report: read once, at the same start of the iPhone, then only shown again."""
        path = os.path.join(self.folder, REPORT)
        kept = files.read(path)
        if kept is not None:
            return files.loads(kept)
        t = self.record.trial
        self.check(phone_, dispatched=True)
        profile = apple.read_profile(files.b64(t["profile"]["data"]))
        found = read_back(phone_, t, profile, profile["certificates"].get(t["agreed"]["certificate"]))
        commit, digest = probe.revision()
        report = dict({"schema": 1, "revision": commit, "program": digest, "os": t["agreed"]["os"], "build": t["agreed"]["build"],
                       "install_answer": t["answer"] or "no_answer"}, **found)
        report["result"] = result(found)
        only_words(report)
        files.write(path, json.dumps(report, indent=1).encode())
        return report

    def needs_account(self):
        t = self.record.trial
        return t is not None and t["app_id"] == "asked" and self.ledger.is_open(t["identifier"], t["team"])

    def observe(self, account=None, team=None, phone_=None):
        """What a later run may do: read. The App ID that is not confirmed yet is looked for in Apple's list; after the request to install,
        the iPhone is read back. Nothing is ever asked for again, and no step is taken that wasn't taken."""
        check_trial()
        t = self.record.trial
        if t is None:
            raise Stop("No trial was started.")
        kept = files.read(os.path.join(self.folder, REPORT))
        if kept is not None:
            return files.loads(kept)
        if self.needs_account():
            if account is None or team is None or team.id != t["team"]:
                raise Stop("Sign in with the Apple ID of the trial to see whether Apple has the App ID. Nothing is asked for.")
            portal_, _ = account.app_ids(team)
            if t["identifier"] in self.ledger.check_requests(portal_, files.now()):
                self.record.save(app_id="present")
        if t["dispatched"]:
            if phone_ is None:
                raise Stop("The iPhone is needed to read back what it did.")
            return self.finish(phone_)
        return {"state": "ended_before_install", "app_id": self.record.trial["app_id"] or "not_asked",
                "profile": "received" if isinstance(t["profile"], dict) else t["profile"] or "not_asked", "uploads": len(t["uploads"])}


def main(arguments=None):
    words = sys.argv[1:] if arguments is None else arguments
    recovering = words[:1] == ["recover-inventory"]
    check_trial(reading=words[:1] in (["inventory"], ["preflight"], ["recover-inventory"]))
    if recovering:
        if len(words) != 1:
            raise Stop("Use recover-inventory alone.")
        apple.choose_servers("io,new")  # The previous live run failed on new; prefer io before any account request.
        words = ["inventory"]
    if words[:1] in (["inventory"], ["preflight"]) and len(words) == 2 and words[1].startswith("--anisette="):
        apple.choose_servers(words[1].split("=", 1)[1])         # Only from apple.SERVERS, one or two.
        words = words[:1]
    if not words or words[0] not in ("inventory", "preflight", "run", "look", "show") or len(words) != (2 if words[0] == "run" else 1):
        raise Stop(__doc__.split("\n")[0])
    os.umask(0o077)
    home = program.folder()
    os.makedirs(home, mode=0o700, exist_ok=True)
    # Setup's own: the sign-in and the signing key. The pairing is read from the diagnostics' folder, and nothing is written there.
    os.environ["BARISTORE_HOME"] = os.path.join(home, "tools")
    if words[0] == "show":
        kept = files.read(os.path.join(home, REPORT))
        if kept is None:
            raise Stop("There is no report yet.")
        return program.say(kept.decode())
    say = program.say
    if words[0] in ("inventory", "preflight"):
        lines, ready = preflight(program.status)
        for line in lines:
            say(line)
        if not ready:
            raise Stop("Not ready. Nothing was signed in.")
        if words[0] == "preflight":
            try:
                lines, ready = apple.prepare_sign_in(program.status)
                for line in lines:
                    say(line)
                if not ready:
                    raise Stop("Authentication data isn't ready. No Apple ID or password was requested.")
                return None
            finally:
                apple.prepared = None
        if not program.yes("Sign in to Apple now, once, to read the account?"):
            raise Stop("Nothing was signed in.")
    t = Trial(home, program.status)
    phone_ = account = team = None
    try:
        if words[0] == "run" and t.record.trial is not None:
            raise Stop("The trial was started before. It is never started again. Run: trial look")
        if words[0] != "look" or t.needs_account():
            if recovering:
                account, team = program.sign_in(sign_in, choose, "Continuum's one-time recovery inventory only reads your developer account.", recovery=True)
            else:
                account, team = program.sign_in(sign_in, choose, "Continuum's inventory only reads your developer account: it changes nothing.")
        if words[0] != "look" or (t.record.trial and t.record.trial["dispatched"]):
            phone_ = program.reading("Looking for this iPhone", connect)
        if words[0] == "inventory":
            seen = program.reading("Reading the account and the iPhone", lambda status: t.look(account, team, phone_),
                                   watch=[(account.service, "call"), (phone_, "facts", "test_app", "own_apps", "profiles")])
            return say(json.dumps(summary(seen), indent=1))
        if words[0] == "look":
            return say(json.dumps(t.observe(account, team, phone_), indent=1))
        seen = t.look(account, team, phone_)
        asked = t.plan(seen)
        for _, line in asked:
            say("- " + line)
        t.begin(seen, [code for code, _ in asked] if program.yes("Go on?") else [])
        say(json.dumps(t.run(account, team, phone_, words[1]), indent=1))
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

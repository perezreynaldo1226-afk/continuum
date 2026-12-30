"""python3 -m continuum_setup.prerequisites look | device | certificate | revoke [--anisette=new,io]

What the first installation needs from the Apple ID before it can start, one request per run and each agreed to on its own:
`device` asks Apple once to register this iPhone, `certificate` asks once for one signing certificate whose key is made and
kept here. Nothing else: no App ID, profile, app group, upload or installation, and nothing is ever revoked or removed.

Before the question the account and the iPhone are read again (the trial's inventory), and what is agreed to is bound to that
reading: the request goes out only if a fresh reading right before it is the same. The request is written down before it is
sent (journal.once, in a journal of its own), sent once, and after an unclear answer only looked for, never sent again. If
Apple says it has no room for a certificate, that is the end of it here. `look` only reads.
`revoke` takes off one certificate the owner chooses, after warnings and a typed phrase: never one of Continuum's, never by itself.
Switched off by PREREQUISITE_DEVICE, PREREQUISITE_CERTIFICATE and PREREQUISITE_REVOKE, one for each."""

import hashlib
import json
import os
import sys

from baristore import crypto, der
from baristore.apple import gsa, portal
from baristore.device import services

from . import Stop, __main__ as program, apple, files, journal, ledger as l, phone, probe, setup, trial

RECORD = "prerequisites.json"
# The two requests, and the reads around them (the trial's). Everything else is refused before it leaves.
CHANGES = {"device": "addDevice", "certificate": apple.CERTIFICATE_REQUEST}
STATES = journal.PREREQUISITE_STATES
REVOKE = "revokeDevelopmentCert"                # BariStore's Portal.revoke: the same endpoint and body. Asked for only here, once.
PHRASE = "revoke certificate"                   # What the owner types instead of yes.
NEVER = "never"                                 # What the owner types to say Continuum was never installed on this iPhone.
OPEN = ("asked", "unclear")


def check(what=None):
    """`what`: only its own switch opens it. None: reading, which either opens."""
    from . import PREREQUISITE_CERTIFICATE, PREREQUISITE_DEVICE, PREREQUISITE_REVOKE
    opened = {"device": PREREQUISITE_DEVICE is True, "certificate": PREREQUISITE_CERTIFICATE is True, "revoke": PREREQUISITE_REVOKE is True}
    if not (opened[what] if what is not None else any(opened.values())):
        raise Stop("This is a test build. It can't %s yet." % {"device": "register an iPhone", "certificate": "ask for a certificate", "revoke": "revoke a certificate"}.get(
            what, "register an iPhone or ask for a certificate"))


class Guard(trial.Guard):
    """The trial's: lists only, bound to one team, and a change only with the one permit for exactly this endpoint, team and body."""

    agreed = None                               # The one operation the run took up as agreed: no other permit before or besides it.

    def allow(self, endpoint, team, body):
        what = dict({e: w for w, e in CHANGES.items()}, **{REVOKE: "revoke"}).get(endpoint)
        if what is None or what != self.agreed or self.team is None or team != self.team:
            raise trial.Blocked(endpoint)
        check(what)
        self.permit = (endpoint, team, json.dumps(body, sort_keys=True))


class ReadingPhone(trial.TrialPhone):
    """The trial's look at this iPhone, through the pairing of the diagnostics, behind this switch. It never writes to the iPhone."""

    def opens(self):
        check()

    def upload(self, *_):
        raise trial.Blocked("a file on the iPhone")

    install = remove = upload

    def user_apps(self):
        """Every app on this iPhone, as iOS lists them: whole, or a Stop. Each answer has to be a list of apps that each have a
        name, the last one has to say it is complete, and no app may come twice. Unlike phone.listed, nothing is left out."""
        bad = Stop("This iPhone's list of apps came back incomplete, so it can't be told which certificates its apps use. Nothing was asked.")
        s = services.ServiceConn.open(self.session, services.INSTALL)
        try:
            s.send({"Command": "Browse", "ClientOptions": {"ApplicationType": "User",
                                                            "ReturnAttributes": ["CFBundleIdentifier", "Entitlements", phone.MARKER]}})
            out, listed = [], False
            while True:
                reply = s.recv()
                rows = reply.get("CurrentList", []) if isinstance(reply, dict) else None
                listed = listed or isinstance(reply, dict) and "CurrentList" in reply
                if not isinstance(rows, list) or "Error" in reply or not all(
                        isinstance(a, dict) and isinstance(a.get("CFBundleIdentifier"), str) and a["CFBundleIdentifier"] for a in rows):
                    raise bad
                out += rows
                if reply.get("Status") == "Complete":
                    break
                if reply.get("Status") != "BrowsingApplications":
                    raise bad
        finally:
            s.close()
        if not listed or len({a["CFBundleIdentifier"].lower() for a in out}) != len(out):
            raise bad                                   # "Complete" alone ends a list; it is no list.
        return out


def sign_in(email, password, ask, status):
    check()
    apple.restrict()
    gs, account = apple.authenticate(email, password, lambda p: ask(*apple.question(p)), status)
    account = apple.Account(portal.Portal(gs, account))
    account.guard = Guard(account.service)
    return account


def bound(seen, what):
    """What the owner agrees to, as read. The same reading right before the request, or nothing is sent."""
    p, c = seen["phone"], seen["certificate"]
    return {"what": what, "team": seen["team"], "free": seen["free"], "udid": p["udid"], "model": p["model"], "os": p["os"],
            "build": p["build"], "boot": p["boot"], "device": seen["device"], "certificates": seen["certificates"],
            "listed": seen["listed"], "certificate": c["fingerprint"] if c else None}


def whole_list(account, team):
    """Apple's list of the team's certificates, as it came: a list of entries, or a Stop. Without it nothing can be told, least of
    all that a certificate is gone (BariStore's `certificates` makes an empty list of a missing one)."""
    answer = account.service.call("listAllDevelopmentCerts", team.id)
    rows = answer.get("certificates") if isinstance(answer, dict) else None
    if not isinstance(rows, list) or not all(isinstance(c, dict) for c in rows):
        raise Stop("Apple's list of certificates came back incomplete, so nothing can be told from it. Nothing was asked.")
    return rows


def listed(account, team):
    """Every certificate the team lists, as [SHA-256, valid from, valid until], sorted: another one in place of one is another list."""
    out = []
    for c in whole_list(account, team):
        content = portal._content(c)
        try:
            info = der.cert_info(content) if content else None
        except (ValueError, IndexError, TypeError):
            info = None
        if info is None:
            raise Stop("Apple lists a certificate that can't be read, so what you agree to couldn't be checked again. Nothing was asked.")
        out.append([hashlib.sha256(content).hexdigest(), info.not_before, info.not_after])
    return sorted(out)


def entries(account, team):
    """Each listed certificate, as needed to choose one and to ask for it: never shown, never written down whole. Stops on one that
    can't be read, whose serial isn't the one inside the certificate itself, or on the same certificate or serial twice: the
    serial is what Apple revokes, so it has to be the chosen certificate's own."""
    out = []
    for c in whole_list(account, team):
        content = portal._content(c)
        try:
            info = der.cert_info(content) if content else None
            public = bytes(der.children(der.read(info.spki)[0].content)[1].content)[1:] if info else None
            number = bytes(der.read(info.serial)[0].content) if info else b""
        except (ValueError, IndexError, TypeError, AttributeError):
            info = public = None
            number = b""
        if info is None or not public:
            raise Stop("Apple lists a certificate that can't be read, so which one is which can't be told. Nothing was asked.")
        serial = portal._serial(c)
        if not number or number[0] & 0x80 or int.from_bytes(number, "big") == 0 or not serial or \
                not all(ch in "0123456789abcdefABCDEF" for ch in serial) or int(serial, 16) != int.from_bytes(number, "big"):
            raise Stop("Apple lists a certificate whose number isn't the one inside it. Nothing was asked.")
        kind = (der.name_value(info.subject, "2.5.4.3") or "").split(":", 1)[0].strip()
        maker = portal._s(c, "machineName")
        out.append({"fingerprint": hashlib.sha256(content).hexdigest(), "key": hashlib.sha256(public).hexdigest(),
                    "kind": kind if kind in trial.KINDS else "other", "made_by": maker if maker in trial.MAKERS else "other",
                    "name": maker, "from": info.not_before, "until": info.not_after, "machine": portal._s(c, "machineId"),
                    "serial": serial, "number": int(serial, 16)})
    if len({e["number"] for e in out}) != len(out):          # The same certificate twice has its number twice too.
        raise Stop("Apple lists the same certificate twice. Nothing was asked.")
    return out


def fingerprint(key):
    return hashlib.sha256(crypto.rsa_public_pkcs1(key)).hexdigest()


def problems(seen, record, revocations=None):
    out = []
    if seen["setup_waits"]:
        out.append("setup_waits")
    if seen["plans"]:
        out.append("another_plan")
    if seen["open"]:
        out.append("unconfirmed_request")
    if any(r and r["state"] in OPEN for r in record.values()) or any(r["state"] in OPEN for r in revocations or {}):
        out.append("unconfirmed_prerequisite")
    return out


class Record:
    def __init__(self, folder):
        self.path = os.path.join(folder, RECORD)
        try:
            data = files.read(self.path)
            self.data = journal.check_prerequisites(files.loads(data) if data is not None else {"schema": 1, "device": None, "certificate": None})
        except (OSError, ValueError, KeyError, TypeError):
            raise Stop("The record of the prerequisites is damaged. Nothing was changed.") from None

    def ops(self):
        return {w: self.data[w] for w in CHANGES}

    def revocations(self):
        return self.data.get("revocations", {})

    def save_revocation(self, fingerprint_, value):
        self.save("revocations", dict(self.revocations(), **{fingerprint_: value}))

    def save(self, what, value):
        data = dict(self.data, **{what: value})
        files.write(self.path, json.dumps(data).encode())
        self.data = data


class Prerequisites:
    def __init__(self, folder, status=lambda text, percent=None: None):
        check()
        self.folder, self.status = folder, status
        self.ledger = l.Ledger(folder)          # Setup's lock: neither this, Setup nor the trial runs while another does.
        try:
            self.record = Record(folder)
            os.makedirs(os.path.join(folder, journal.PREREQUISITES_FOLDER), mode=0o700, exist_ok=True)
            self.journal = journal.Journal(os.path.join(folder, journal.PREREQUISITES_FOLDER))
        except BaseException:
            self.ledger.close()
            raise
        self.mine = None                        # What this very run agreed to. Only it, and only now, is asked.

    def close(self):
        self.ledger.close()

    def look(self, account, team, phone_):
        every = listed(account, team)            # First: one that can't be read stops it here, before anything else reads it.
        return dict(trial.inventory(account, team, phone_, self.ledger, self.folder, files.now()), listed=every)

    def plan(self, seen, what):
        """[(code, what the owner agrees to)]. Changes nothing."""
        if what not in CHANGES:
            raise Stop(__doc__.split("\n")[0])
        check(what)
        r = self.record.data[what]
        if r is not None and r["state"] != "notSent":
            raise Stop({"done": "That was done already.", "full": "Apple said it has no room for another certificate. It is not asked again here: "
                        "that needs a new review."}.get(r["state"], "Apple hasn't confirmed the earlier request. It is never sent again. Run: "
                                                                     "prerequisites look"))
        found = problems(seen, self.record.ops(), self.record.revocations().values())
        if found:
            raise Stop("This can't start: %s. Nothing was changed." % ", ".join(found))
        p = seen["phone"]
        if what == "device":
            if seen["device"]:
                raise Stop("Apple knows this iPhone already. Nothing is asked.")
            return [("device", "Apple will be asked once to register this iPhone (%s, iOS %s (%s), its number ending in %s) to this Apple ID. "
                               "It can't be taken off again before the membership year ends." % (
                                   p.get("model") or setup.DEVICE_NAME, p["os"], p["build"], p["udid"][-8:])),
                    ("only", "Nothing else is asked for or changed: no certificate, App ID, profile or app. If Apple's answer is unclear, "
                             "it is only looked for afterwards, never sent again.")]
        if seen["certificate"] is not None:
            raise Stop("A certificate whose key is here works already. Nothing is asked.")
        return [("certificate", "Apple will be asked once for one new signing certificate for this Apple ID. Its key is made and kept "
                                "here. The Apple ID has %d certificates that still work, and Apple doesn't say beforehand whether there is "
                                "room for another: if there is none, it says so, and that is the end of it here." % seen["certificates"]),
                ("only", "No certificate is revoked, and nothing else is asked for or changed: no device, App ID, profile or app. If "
                         "Apple's answer is unclear, it is only looked for afterwards, never sent again.")]

    def begin(self, seen, what, agreed):
        asked = sorted(code for code, _ in self.plan(seen, what))
        if sorted(agreed) != asked:
            raise Stop("Nothing was changed.")
        self.mine = bound(seen, what)

    def run(self, account, team, phone_):
        """The one request this run agreed to."""
        check()
        agreed, self.mine = self.mine, None
        if agreed is None:
            raise Stop("Only the run that was agreed to asks, and only once.")
        what = account.guard.agreed = agreed["what"]
        check(what)
        if team.id != agreed["team"] or account.guard.team != agreed["team"]:
            raise Stop("This is another Apple ID than was agreed to. Nothing was asked.")
        if what == "revoke":
            return self.run_revoke(account, team, phone_, agreed)
        seen = self.look(account, team, phone_)
        if bound(seen, what) != agreed or problems(seen, self.record.ops(), self.record.revocations().values()):
            raise Stop("Something changed since you agreed. Nothing was asked.")
        intent = {"agreed": agreed, "state": "asked", "at": files.now()}
        if what == "certificate":
            key = self.key()
            intent.update(key=fingerprint(key), machine=apple.state_machine())        # Which request it is: only that one settles it.
            body = {"csrContent": portal.build_csr(key), "machineName": portal.MACHINE_NAME, "machineId": intent["machine"]}
            ask = lambda: account.certificate(team, self.journal)
        else:
            body = {"deviceNumber": agreed["udid"], "name": setup.DEVICE_NAME}
            ask = lambda: account.device(team, agreed["udid"], setup.DEVICE_NAME, self.journal)
        self.record.save(what, intent)
        account.guard.allow(CHANGES[what], team.id, body)
        try:
            ask()
        except l.NotSent:
            self.record.save(what, dict(self.record.data[what], state="notSent"))
            raise Stop("Apple couldn't be reached, and nothing was asked. It may be agreed to again.") from None
        except BaseException as e:
            full = isinstance(e.__cause__, portal.PortalError) and e.__cause__.code == portal.CERTS_FULL
            if full:        # A certain refusal: nothing can still arrive. Only this request's entry is settled.
                self.settle(self.entry(what, self.record.data[what]))
            self.record.save(what, dict(self.record.data[what], state="full" if full else "unclear"))
            if full:
                raise Stop("Apple said this Apple ID has no room for another certificate. Nothing was revoked, and it is not asked again here.") from None
            if isinstance(e, Exception):
                raise Stop("Apple's answer wasn't clear. It is not sent again. Later: prerequisites look, which only reads.") from None
            raise
        finally:
            account.guard.permit = account.guard.agreed = None
        if not self.there(account, team, what, self.record.data[what]):
            self.record.save(what, dict(self.record.data[what], state="unclear"))
            raise Stop("Apple's answer doesn't show exactly what was asked for. It is not sent again. Later: prerequisites look.")
        self.record.save(what, dict(self.record.data[what], state="done"))
        return {"done": what}

    # Revoking one certificate the owner chooses.

    def never_installed(self, seen, phone_):
        """Revoking is only for before Continuum is ever installed with this Setup: then no copy's certificate needs protecting.
        Shown by nothing in the account ledger (no App ID asked for or found, no plan, no release or keys accepted), and by a
        whole, fresh list of the iPhone's apps that agrees with the reading agreed to and has no app with Continuum's mark.
        A copy's mark alone is never taken as proof of which certificate it has. An open attempt already stops it all (setup_waits).
        Gives a digest of the whole list (each app's name, whether it is one's own, whether it has the mark), which the owner's
        agreement is bound to: another app in place of one is another list. It stays here."""
        r = self.ledger.record
        if r["requests"] or r["found"] or r["plans"] or "accepted" in r or "keys" in r:
            raise Stop("Continuum may have been installed from here, and which certificate it uses can't be proven. Nothing was asked.")
        apps = phone_.user_apps()
        if any(phone.MARKER in a for a in apps):
            raise Stop("A copy of Continuum is on this iPhone, and which certificate it uses can't be proven. Nothing was asked.")
        if sum(1 for a in apps if probe.is_own(a)) != seen["own_apps"]:
            raise Stop("This iPhone's apps changed while they were read. Nothing was asked.")
        return hashlib.sha256(json.dumps(sorted([a["CFBundleIdentifier"].lower(), probe.is_own(a), phone.MARKER in a] for a in apps)).encode()).hexdigest()

    def protected(self):
        """A test of whether a listed certificate is, or may be, Continuum's: its key is here; it is the one a request here asked
        for (also when the key is gone); Continuum's machine asked for it; or Continuum's or BariStore's name is on it, however
        Apple writes it (Continuum asks under its own name, BariStore under its). A key file that can't be read is uncertainty,
        and stops it all. An open request or attempt needs no test here: while one is open, nothing starts (setup_waits)."""
        key = portal.load_key()
        if key is None and os.path.lexists(apple.state.mine("signing-key.der")):
            raise Stop("Continuum's signing key can't be read, so its certificate can't be told apart. Nothing was asked.")
        keys = {fingerprint(key)} if key is not None else set()
        if self.record.data["certificate"] is not None:
            keys.add(self.record.data["certificate"]["key"])
        machine = apple.state.read_text("machine").strip()
        names = ("continuum", "baristore", portal.MACHINE_NAME.strip().lower())
        return lambda e: e["key"] in keys or bool(machine and e["machine"] == machine) or \
            any(n and n in e["name"].lower() for n in names)

    def choices(self, account, team, seen, phone_):
        """The certificates that may be taken off, from a reading that is the same as `seen`. Changes nothing."""
        check("revoke")
        if not seen["free"]:
            raise Stop("This is only for a free Apple ID. Nothing was changed.")
        if not seen["device"]:
            raise Stop("This iPhone isn't registered with this Apple ID. Nothing was changed.")
        found = problems(seen, self.record.ops(), self.record.revocations().values())
        if found:
            raise Stop("This can't start: %s. Nothing was changed." % ", ".join(found))
        every = entries(account, team)
        if sorted([e["fingerprint"], e["from"], e["until"]] for e in every) != seen["listed"]:
            raise Stop("Apple's list changed while it was read. Nothing was asked.")
        self.apps = self.never_installed(seen, phone_)
        mine = self.protected()
        shown = sorted((e for e in every if not mine(e)), key=lambda e: (e["until"], e["fingerprint"]))
        if not shown:
            raise Stop("None of the listed certificates may be taken off here. Nothing was asked.")
        return shown

    def plan_revoke(self, e):
        check("revoke")
        maker = e["made_by"] if e["made_by"] != "other" else "another tool"
        return ["Apple will be asked once to revoke this certificate: %s, made by %s, valid %s to %s." % (
                    e["kind"], maker, trial.day(e["from"]), trial.day(e["until"])),
                "Every app signed with it stops opening at once. The tool that made it may stop working too, if its own app is "
                "signed with it. Nothing here brings them back: they have to be signed and installed again by their tool.",
                "It can't be undone. That tool may later revoke Continuum's certificate in turn.",
                "This is only for an iPhone on which Continuum was never installed: then none of its certificates is in use.",
                "Nothing else is asked for or changed. If Apple's answer is unclear, it is only looked for afterwards, never sent again."]

    def begin_revoke(self, seen, e, never, typed):
        """`never`: the owner's word that Continuum was never installed on this iPhone. The apps that `choices` read go with it."""
        check("revoke")
        if never.strip().lower() != NEVER or typed.strip().lower() != PHRASE or getattr(self, "apps", None) is None:
            raise Stop("Nothing was changed.")
        self.mine = dict(bound(seen, "revoke"), fingerprint=e["fingerprint"], apps=self.apps, never=True)

    def run_revoke(self, account, team, phone_, agreed):
        fp = agreed["fingerprint"]
        if fp in self.record.revocations() and self.record.revocations()[fp]["state"] != "notSent":
            raise Stop("That certificate was asked about before. It is never asked again. Run: prerequisites look")
        seen = self.look(account, team, phone_)
        if bound(seen, "revoke") != {k: v for k, v in agreed.items() if k not in ("fingerprint", "apps", "never")} or \
                problems(seen, self.record.ops(), self.record.revocations().values()):
            raise Stop("Something changed since you agreed. Nothing was asked.")
        chosen = [e for e in self.choices(account, team, seen, phone_) if e["fingerprint"] == fp]
        if self.apps != agreed["apps"] or agreed["never"] is not True:
            raise Stop("Something changed since you agreed: the iPhone's apps. Nothing was asked.")
        if len(chosen) != 1 or not chosen[0]["serial"]:
            raise Stop("That certificate isn't one that may be taken off any more. Nothing was asked.")
        body = {"serialNumber": chosen[0]["serial"]}             # Only in the request: never written down or shown.
        self.record.save_revocation(fp, {"agreed": agreed, "fingerprint": fp, "state": "asked", "at": files.now()})
        account.guard.allow(REVOKE, team.id, body)
        try:
            self.journal.once("revoke:" + fp, lambda: True if fp not in [e["fingerprint"] for e in entries(account, team)] else None,
                              lambda: account.change(REVOKE, team, body))
        except l.NotSent:
            self.record.save_revocation(fp, dict(self.record.revocations()[fp], state="notSent"))
            raise Stop("Apple couldn't be reached, and nothing was asked. It may be agreed to again.") from None
        except BaseException as e:
            self.record.save_revocation(fp, dict(self.record.revocations()[fp], state="unclear"))
            if isinstance(e, Exception):
                raise Stop("Apple's answer wasn't clear. It is not sent again. Later: prerequisites look, which only reads.") from None
            raise
        finally:
            account.guard.permit = account.guard.agreed = None
        self.record.save_revocation(fp, dict(self.record.revocations()[fp], state="done"))
        return {"done": "revoke"}

    @staticmethod
    def entry(what, r):
        """The name of the request in the journal (Account.device's, Account.certificate's journal.once)."""
        return ("device:" + hashlib.sha256(r["agreed"]["udid"].encode()).hexdigest()) if what == "device" else "certificate:" + r["key"]

    def settle(self, name):
        self.journal._save(lambda record: record["asked"].pop(name, None))

    def there(self, account, team, what, r):
        """Whether exactly what was asked for is there: this iPhone; or one certificate that works now, for the very key that was
        asked for (still here, unchanged) and its machine. Anything else, also two, isn't proof."""
        if what == "device":
            return account.has_device(team, r["agreed"]["udid"])
        key = portal.load_key()
        if key is None or fingerprint(key) != r["key"]:
            return False
        found = [c for c in account.service.certificates(team.id) if portal._content(c) and portal._s(c, "machineId") == r["machine"]
                 and (lambda f: f["has_key"] and f["from"] <= files.now() < f["until"] and f["serial"])(apple.certificate(portal._content(c), key))]
        return len(found) == 1

    def key(self):
        """The key the request is for: the one here, or a new one. A file in its place that isn't a key is never written over."""
        path = apple.state.mine("signing-key.der")
        key = portal.load_key()
        if key is not None:
            return key
        if os.path.lexists(path):
            raise Stop("Something that isn't a signing key is where Continuum keeps it. It is never replaced. Nothing was asked.")
        key = crypto.rsa_generate(2048)         # BariStore's load_or_create_key would write over what appears meanwhile.
        os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
        try:
            files.publish(path, crypto.rsa_to_der(key))
        except FileExistsError:
            raise Stop("A signing key appeared here meanwhile. It is never replaced. Nothing was asked.") from None
        if portal.load_key() is None or fingerprint(portal.load_key()) != fingerprint(key):
            raise Stop("The new signing key can't be read back. Nothing was asked.")
        return key

    def observe(self, account, team):
        """Only reads: whether what wasn't confirmed is there now."""
        check()
        out = {}
        for what, r in self.record.ops().items():
            state = r["state"] if r else "not_asked"
            if state in OPEN:
                if account is None or team is None or team.id != r["agreed"]["team"]:
                    raise Stop("Sign in with the Apple ID that was asked, to see what Apple did. Nothing is asked for.")
                if what == "certificate" and not ("key" in r and "machine" in r):
                    raise Stop("The record doesn't say which certificate was asked for. Nothing is settled. Send this message.")
                if self.there(account, team, what, r):
                    self.settle(self.entry(what, r))
                    self.record.save(what, dict(r, state="done"))
                    state = "done"
            out[what] = state
        for fp, r in self.record.revocations().items():
            state = r["state"]
            if state in OPEN:
                if account is None or team is None or team.id != r["agreed"]["team"]:
                    raise Stop("Sign in with the Apple ID that was asked, to see what Apple did. Nothing is asked for.")
                if fp not in [e["fingerprint"] for e in entries(account, team)]:
                    self.settle("revoke:" + fp)
                    self.record.save_revocation(fp, dict(r, state="done"))
                    state = "done"
            out.setdefault("revoked", []).append(state)
        return out


def main(arguments=None):
    words = sys.argv[1:] if arguments is None else arguments
    check()
    if len(words) == 2 and words[1].startswith("--anisette="):
        apple.choose_servers(words[1].split("=", 1)[1])
        words = words[:1]
    if len(words) != 1 or words[0] not in ("look", "device", "certificate", "revoke"):
        raise Stop(__doc__.split("\n")[0])
    check(words[0] if words[0] in ("device", "certificate", "revoke") else None)
    os.umask(0o077)
    home = program.folder()
    os.makedirs(home, mode=0o700, exist_ok=True)
    os.environ["BARISTORE_HOME"] = os.path.join(home, "tools")
    p = Prerequisites(home, program.status)
    phone_ = None
    try:
        account, team = program.sign_in(sign_in, trial.choose, "Continuum asks for nothing before you agree to it.")
        if words[0] == "look":
            return program.say(json.dumps(p.observe(account, team), indent=1))
        phone_ = program.reading("Looking for this iPhone", lambda status: trial.connect(status, ReadingPhone))
        seen = p.look(account, team, phone_)
        if words[0] == "revoke":
            shown = p.choices(account, team, seen, phone_)
            for n, e in enumerate(shown, 1):
                program.say("  %d. %s, made by %s, valid %s to %s" % (n, e["kind"], e["made_by"] if e["made_by"] != "other" else "another tool",
                                                                 trial.day(e["from"]), trial.day(e["until"])))
            choice = input("Which one should be taken off? Number, or Enter to stop: ").strip()
            if not choice.isdigit() or not 1 <= int(choice) <= len(shown):
                raise Stop("Nothing was changed.")
            for line in p.plan_revoke(shown[int(choice) - 1]):
                program.say("- " + line)
            never = input('Was Continuum ever installed on this iPhone? If it never was, type "%s": ' % NEVER)
            p.begin_revoke(seen, shown[int(choice) - 1], never, input('Type "%s" to go on: ' % PHRASE))
            return program.say(json.dumps(p.run(account, team, phone_), indent=1))
        asked = p.plan(seen, words[0])
        for _, line in asked:
            program.say("- " + line)
        p.begin(seen, words[0], [code for code, _ in asked] if program.yes("Go on?") else [])
        program.say(json.dumps(p.run(account, team, phone_), indent=1))
    finally:
        if phone_ is not None:
            phone_.close()
        p.close()


if __name__ == "__main__":
    try:
        main()
    except (Stop, KeyboardInterrupt, EOFError) as e:
        sys.exit(str(e) or "Stopped. Nothing is repeated by itself.")
    except Exception as e:
        sys.exit("Something went wrong (%s). Nothing is repeated by itself. Send this line." % type(e).__name__)

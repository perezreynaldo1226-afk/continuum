"""python3 -m continuum_setup.prerequisites look | device | certificate [--anisette=new,io]

What the first installation needs from the Apple ID before it can start, one request per run and each agreed to on its own:
`device` asks Apple once to register this iPhone, `certificate` asks once for one signing certificate whose key is made and
kept here. Nothing else: no App ID, profile, app group, upload or installation, and nothing is ever revoked or removed.

Before the question the account and the iPhone are read again (the trial's inventory), and what is agreed to is bound to that
reading: the request goes out only if a fresh reading right before it is the same. The request is written down before it is
sent (journal.once, in a journal of its own), sent once, and after an unclear answer only looked for, never sent again. If
Apple says it has no room for a certificate, that is the end of it here. `look` only reads.
Switched off by PREREQUISITE_DEVICE and PREREQUISITE_CERTIFICATE, one for each."""

import hashlib
import json
import os
import sys

from baristore import crypto, der
from baristore.apple import gsa, portal

from . import Stop, __main__ as program, apple, files, journal, ledger as l, setup, trial

RECORD = "prerequisites.json"
# The two requests, and the reads around them (the trial's). Everything else is refused before it leaves.
CHANGES = {"device": "addDevice", "certificate": apple.CERTIFICATE_REQUEST}
STATES = journal.PREREQUISITE_STATES
OPEN = ("asked", "unclear")


def check(what=None):
    """`what`: only its own switch opens it. None: reading, which either opens."""
    from . import PREREQUISITE_CERTIFICATE, PREREQUISITE_DEVICE
    opened = {"device": PREREQUISITE_DEVICE is True, "certificate": PREREQUISITE_CERTIFICATE is True}
    if not (opened[what] if what is not None else any(opened.values())):
        raise Stop("This is a test build. It can't %s yet." % {"device": "register an iPhone", "certificate": "ask for a certificate"}.get(
            what, "register an iPhone or ask for a certificate"))


class Guard(trial.Guard):
    """The trial's: lists only, bound to one team, and a change only with the one permit for exactly this endpoint, team and body."""

    def allow(self, endpoint, team, body):
        what = {e: w for w, e in CHANGES.items()}.get(endpoint)
        if what is None or self.team is None or team != self.team:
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


def sign_in(email, password, ask, status):
    check()
    apple.restrict()
    gs, account = gsa.login(email, password, lambda p: ask(*apple.question(p)), status)
    account = apple.Account(portal.Portal(gs, account))
    account.guard = Guard(account.service)
    return account


def bound(seen, what):
    """What the owner agrees to, as read. The same reading right before the request, or nothing is sent."""
    p, c = seen["phone"], seen["certificate"]
    return {"what": what, "team": seen["team"], "free": seen["free"], "udid": p["udid"], "model": p["model"], "os": p["os"],
            "build": p["build"], "boot": p["boot"], "device": seen["device"], "certificates": seen["certificates"],
            "listed": seen["listed"], "certificate": c["fingerprint"] if c else None}


def listed(account, team):
    """Every certificate the team lists, as [SHA-256, valid from, valid until], sorted: another one in place of one is another list."""
    out = []
    for c in account.service.certificates(team.id):
        content = portal._content(c)
        try:
            info = der.cert_info(content) if content else None
        except (ValueError, IndexError, TypeError):
            info = None
        if info is None:
            raise Stop("Apple lists a certificate that can't be read, so what you agree to couldn't be checked again. Nothing was asked.")
        out.append([hashlib.sha256(content).hexdigest(), info.not_before, info.not_after])
    return sorted(out)


def fingerprint(key):
    return hashlib.sha256(crypto.rsa_public_pkcs1(key)).hexdigest()


def problems(seen, record):
    out = []
    if seen["setup_waits"]:
        out.append("setup_waits")
    if seen["plans"]:
        out.append("another_plan")
    if seen["open"]:
        out.append("unconfirmed_request")
    if any(r and r["state"] in OPEN for r in record.values()):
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
        found = problems(seen, self.record.ops())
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
        what = agreed["what"]
        check(what)
        if team.id != agreed["team"] or account.guard.team != agreed["team"]:
            raise Stop("This is another Apple ID than was agreed to. Nothing was asked.")
        seen = self.look(account, team, phone_)
        if bound(seen, what) != agreed or problems(seen, self.record.ops()):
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
            account.guard.permit = None
        if not self.there(account, team, what, self.record.data[what]):
            self.record.save(what, dict(self.record.data[what], state="unclear"))
            raise Stop("Apple's answer doesn't show exactly what was asked for. It is not sent again. Later: prerequisites look.")
        self.record.save(what, dict(self.record.data[what], state="done"))
        return {"done": what}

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
        return out


def main(arguments=None):
    words = sys.argv[1:] if arguments is None else arguments
    check()
    if len(words) == 2 and words[1].startswith("--anisette="):
        apple.choose_servers(words[1].split("=", 1)[1])
        words = words[:1]
    if len(words) != 1 or words[0] not in ("look", "device", "certificate"):
        raise Stop(__doc__.split("\n")[0])
    check(words[0] if words[0] in CHANGES else None)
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

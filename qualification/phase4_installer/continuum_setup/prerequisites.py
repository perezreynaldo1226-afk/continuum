"""python3 -m continuum_setup.prerequisites look | device | certificate [--anisette=new,io]

What the first installation needs from the Apple ID before it can start, one request per run and each agreed to on its own:
`device` asks Apple once to register this iPhone, `certificate` asks once for one signing certificate whose key is made and
kept here. Nothing else: no App ID, profile, app group, upload or installation, and nothing is ever revoked or removed.

Before the question the account and the iPhone are read again (the trial's inventory), and what is agreed to is bound to that
reading: the request goes out only if a fresh reading right before it is the same. The request is written down before it is
sent (journal.once, in a journal of its own), sent once, and after an unclear answer only looked for, never sent again. If
Apple says it has no room for a certificate, that is the end of it here. `look` only reads. Switched off by PREREQUISITES."""

import hashlib
import json
import os
import sys

from baristore.apple import gsa, portal

from . import Stop, __main__ as program, apple, files, journal, ledger as l, setup, trial

RECORD = "prerequisites.json"
# The two requests, and the reads around them (the trial's). Everything else is refused before it leaves.
CHANGES = {"device": "addDevice", "certificate": apple.CERTIFICATE_REQUEST}
STATES = ("asked", "notSent", "done", "unclear", "full")
OPEN = ("asked", "unclear")


def check():
    from . import PREREQUISITES
    if not PREREQUISITES:
        raise Stop("This is a test build. It can't register an iPhone or ask for a certificate yet.")


class Guard(trial.Guard):
    """The trial's: lists only, bound to one team, and a change only with the one permit for exactly this endpoint, team and body."""

    def allow(self, endpoint, team, body):
        check()
        if endpoint not in CHANGES.values() or self.team is None or team != self.team:
            raise trial.Blocked(endpoint)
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
    return {"what": what, "team": seen["team"], "free": seen["free"], "udid": p["udid"], "os": p["os"], "build": p["build"],
            "boot": p["boot"], "device": seen["device"], "certificates": seen["certificates"],
            "certificate": c["fingerprint"] if c else None}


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
            self.data = files.loads(data) if data is not None else {"schema": 1, "device": None, "certificate": None}
            if self.data["schema"] != 1 or set(self.data) != {"schema", "device", "certificate"} or any(
                    r is not None and (r["state"] not in STATES or r["agreed"]["what"] != w) for w, r in self.ops().items()):
                raise ValueError("damaged")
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
        return trial.inventory(account, team, phone_, self.ledger, self.folder, files.now())

    def plan(self, seen, what):
        """[(code, what the owner agrees to)]. Changes nothing."""
        check()
        if what not in CHANGES:
            raise Stop(__doc__.split("\n")[0])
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
        if team.id != agreed["team"] or account.guard.team != agreed["team"]:
            raise Stop("This is another Apple ID than was agreed to. Nothing was asked.")
        seen = self.look(account, team, phone_)
        if bound(seen, what) != agreed or problems(seen, self.record.ops()):
            raise Stop("Something changed since you agreed. Nothing was asked.")
        if what == "certificate":
            key = self.key()
            body = {"csrContent": portal.build_csr(key), "machineName": portal.MACHINE_NAME, "machineId": apple.state_machine()}
            ask = lambda: account.certificate(team, self.journal)
        else:
            body = {"deviceNumber": agreed["udid"], "name": setup.DEVICE_NAME}
            ask = lambda: account.device(team, agreed["udid"], setup.DEVICE_NAME, self.journal)
        self.record.save(what, {"agreed": agreed, "state": "asked", "at": files.now()})
        account.guard.allow(CHANGES[what], team.id, body)
        try:
            ask()
        except l.NotSent:
            self.record.save(what, dict(self.record.data[what], state="notSent"))
            raise Stop("Apple couldn't be reached, and nothing was asked. It may be agreed to again.") from None
        except BaseException as e:
            full = isinstance(e.__cause__, portal.PortalError) and e.__cause__.code == portal.CERTS_FULL
            if full:        # A certain refusal: nothing can still arrive.
                self.journal._save(lambda record: record["asked"].clear())
            self.record.save(what, dict(self.record.data[what], state="full" if full else "unclear"))
            if full:
                raise Stop("Apple said this Apple ID has no room for another certificate. Nothing was revoked, and it is not asked again here.") from None
            if isinstance(e, Exception):
                raise Stop("Apple's answer wasn't clear. It is not sent again. Later: prerequisites look, which only reads.") from None
            raise
        finally:
            account.guard.permit = None
        self.record.save(what, dict(self.record.data[what], state="done"))
        return {"done": what}

    def key(self):
        """The key the request is for: the one here, or a new one. A file in its place that isn't a key is never written over."""
        path = apple.state.mine("signing-key.der")
        key = portal.load_key()
        if key is None and os.path.lexists(path):
            raise Stop("Something that isn't a signing key is where Continuum keeps it. It is never replaced. Nothing was asked.")
        return key or portal.load_or_create_key()

    def observe(self, account, team):
        """Only reads: whether what wasn't confirmed is there now."""
        check()
        out = {}
        for what, r in self.record.ops().items():
            state = r["state"] if r else "not_asked"
            if state in OPEN:
                if account is None or team is None or team.id != r["agreed"]["team"]:
                    raise Stop("Sign in with the Apple ID that was asked, to see what Apple did. Nothing is asked for.")
                there = account.has_device(team, r["agreed"]["udid"]) if what == "device" else account.own_certificate(team) is not None
                if there:
                    name = ("device:" + hashlib.sha256(r["agreed"]["udid"].encode()).hexdigest()) if what == "device" else None
                    self.journal._save(lambda record: [record["asked"].pop(k) for k in list(record["asked"])
                                                       if k == name or (name is None and k.startswith("certificate:"))])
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

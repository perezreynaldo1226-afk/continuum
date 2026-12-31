"""One installation or repair, written down before every step that changes
something outside. The rules are those of BootstrapCoordinator.swift."""

import json
import os
import uuid

from . import Stop, files, ledger

PREPARED, STAGED, INSTALLING, PRESENT = "prepared", "staged", "installing", "present"
# "opened" is only what the user said. It does not prove that Continuum can renew itself.
OPENED, NOT_INSTALLED, NEEDS_REPAIR = "opened", "notInstalled", "needsRepair"
# An update whose outcome, or whose launch and data, are not confirmed: open, so that nothing else starts, until it is.
REVIEW = "review"
FINISHED = (OPENED, NOT_INSTALLED, NEEDS_REPAIR)


PREREQUISITES_FOLDER = "prerequisites"     # prerequisites.py's own journal, in Setup's folder.


PREREQUISITE_STATES = ("asked", "notSent", "done", "unclear", "full")


def check_prerequisites(record):
    """prerequisites.json, whole: the schema, a known state, and who and what was asked for (for a certificate also its key and
    machine). Else ValueError, KeyError or TypeError."""
    if not isinstance(record, dict) or record["schema"] != 1 or not {"schema", "device", "certificate"} <= set(record) <= {
            "schema", "device", "certificate", "revocations"}:
        raise ValueError("damaged")
    if not isinstance(record.get("revocations", {}), dict):
        raise ValueError("damaged")
    for fingerprint, r in record.get("revocations", {}).items():
        a = r["agreed"]
        if not (isinstance(fingerprint, str) and len(fingerprint) == 64 and r["fingerprint"] == fingerprint and a["fingerprint"] == fingerprint) or \
                r["state"] not in PREREQUISITE_STATES or a["what"] != "revoke" or not all(isinstance(a[k], str) and a[k] for k in ("team", "udid")) or a["never"] is not True or \
                not (isinstance(a["apps"], str) and len(a["apps"]) == 64) or \
                isinstance(r["at"], bool) or not isinstance(r["at"], (int, float)):
            raise ValueError("damaged")
    for what in ("device", "certificate"):
        r = record[what]
        if r is None:
            continue
        a = r["agreed"]
        if r["state"] not in PREREQUISITE_STATES or a["what"] != what or not all(isinstance(a[k], str) and a[k] for k in ("team", "udid")) or \
                isinstance(r["at"], bool) or not isinstance(r["at"], (int, float)):
            raise ValueError("damaged")
        if what == "certificate" and not (isinstance(r["key"], str) and len(r["key"]) == 64 and isinstance(r["machine"], str) and r["machine"]):
            raise ValueError("damaged")
    return record


def prerequisite_waits(folder, certificates=True):
    """Whether prerequisites.py has something open: a request in its journal, or one its record says it asked for and that
    isn't settled (a stop between the two saves leaves only one of them), or a record that can't be read. With
    `certificates`, also Apple's refusal of a certificate, which only a reviewed decision settles: until then nothing else
    asks for one either."""
    try:
        if Journal(os.path.join(folder, PREREQUISITES_FOLDER)).record["asked"]:
            return True
        data = files.read(os.path.join(folder, "prerequisites.json"))
        if data is None:
            return False
        record = check_prerequisites(files.loads(data))
        states = [r["state"] for r in (record["device"], record["certificate"]) if r is not None]
        states += [r["state"] for r in record.get("revocations", {}).values()]
        return any(s in ("asked", "unclear") for s in states) or certificates and record["certificate"] is not None and \
            record["certificate"]["state"] == "full"
    except (Stop, OSError, ValueError, KeyError, TypeError):
        return True


class Journal:
    def __init__(self, folder):
        self.folder, self.path = folder, os.path.join(folder, "attempt.json")
        try:
            data = files.read(self.path)
            self.record = files.loads(data) if data is not None else {"schema": 1, "attempt": None, "asked": {}, "uploads": []}
            a = self.record["attempt"]
            if self.record["schema"] != 1 or not isinstance(self.record["asked"], dict) or not all(
                    uuid.UUID(u) for u in self.record["uploads"]) or (a is not None and (
                    a["phase"] not in FINISHED + (PREPARED, STAGED, INSTALLING, PRESENT, REVIEW) or type(a["dispatched"]) is not bool or
                    (a["dispatched"] and not a["boot"]) or not isinstance(a["target"]["bundles"], dict) or not uuid.UUID(a["id"]) or any(
                    type(q["seen"]) is not bool or not q["digest"] or q["until"] < 0 or "boot" not in q for q in a["profiles"].values()) or
                    not isinstance(a["pairings"], list) or not isinstance(a["code"], dict))):
                raise ValueError("damaged")
        except (OSError, ValueError, KeyError, TypeError):
            raise Stop("The record of the installation is damaged. Nothing was changed.") from None

    def unresolved(self):
        """The ids of updates that were ended unconfirmed and not released after a review."""
        return [i["id"] for i in self.record.get("incidents", []) if not i.get("released")]

    def keep_incident(self, a):
        """Kept for good, also when the next attempt replaces this one."""
        kept = {k: a.get(k) for k in ("id", "kind", "review", "reply", "boot", "udid", "before", "release", "target")}
        self._save(lambda record: record.setdefault("incidents", []).append(dict(kept, released=False, at=files.now())))

    def release_incident(self, ident):
        if ident not in self.unresolved():
            raise Stop("No unresolved update has that id.")
        self._save(lambda record: [i.update(released=files.now()) for i in record["incidents"] if i["id"] == ident])

    @property
    def attempt(self):
        a = self.record["attempt"]
        return a if a is not None and a["phase"] not in FINISHED else None

    def _save(self, change):
        record = json.loads(json.dumps(self.record))
        change(record)
        files.write(self.path, json.dumps(record).encode())
        self.record = record

    def update(self, **values):
        self._save(lambda record: record["attempt"].update(values))

    def begin(self, attempt):
        if self.attempt is not None:
            raise Stop("Another installation is not finished yet. Run: continuum continue")
        self._save(lambda record: record.update(attempt=dict(attempt, phase=PREPARED, dispatched=False, boot=None, profiles={}, pairings=[], code={})))

    def new_upload(self):
        """A name for one, on disk before the phone has it: only what is listed here is ever removed from there."""
        name = str(uuid.uuid4())
        self._save(lambda record: record["uploads"].append(name))
        return name

    def removed(self, names):
        self._save(lambda record: record.update(uploads=[u for u in record["uploads"] if u not in names]))

    def staged_path(self, name):
        return os.path.join(self.folder, "staged-%s.ipa" % name)

    def clear_staged(self):
        """The packages made here. One that is signed has the key in it, so none is kept longer than one run."""
        for name in os.listdir(self.folder):
            if name.startswith("staged-") and name.endswith(".ipa"):
                try:
                    os.remove(os.path.join(self.folder, name))
                except OSError:
                    pass

    def waits(self):
        """Whether a permission was sent and never seen on the phone. That it ran out does not settle it."""
        return any(q["boot"] and not q["seen"] for q in self.attempt["profiles"].values())

    def new_pairing(self):
        """A name for one, on disk before the phone has it."""
        name = "Continuum-%s.mobiledevicepairing" % uuid.uuid4()
        self._save(lambda record: record["attempt"]["pairings"].append(name))
        return name

    def abandon(self):
        a = self.attempt
        if a is not None and a.get("kind") == "update" and a["phase"] in (PRESENT, REVIEW):
            raise Stop("This update isn't confirmed yet, so it can't be cancelled like this. Run: continuum continue")
        if a is not None and a["phase"] == PRESENT:
            # Everything that was asked for is settled. Only the user's part is missing.
            return self.finish(NEEDS_REPAIR)
        if a is None or a["dispatched"] or self.waits():
            raise Stop("This can't be cancelled any more. Run: continuum continue")
        self._save(lambda record: record.update(attempt=None))
        self.clear_staged()

    def dispatch(self, boot):
        """On disk before the installer is asked, and never taken back."""
        a = self.attempt
        if a is None or a["dispatched"] or a["phase"] != STAGED or not boot:
            raise Stop("The phone can't be asked to install now.")
        self.update(dispatched=True, boot=boot, phase=INSTALLING)

    def profile(self, role, **values):
        self._save(lambda record: record["attempt"]["profiles"][role].update(values))

    def finish(self, phase):
        self.update(phase=phase)
        self.clear_staged()

    # Everything else that may only be asked for once: a certificate, a device, an app group.

    def is_asked(self, what):
        return what in self.record["asked"]

    def once(self, what, look, ask):
        """What `look` finds; else asks for it once and looks again. Unless that ended with NotSent it is only looked for
        from then on."""
        found = look()
        if found is not None:
            if self.is_asked(what):
                self._save(lambda record: record["asked"].pop(what))
            return found
        if self.is_asked(what):
            raise Stop("Apple hasn't confirmed an earlier request (%s). It is not sent again. Try again later." % what.split(":")[0])
        self._save(lambda record: record["asked"].update({what: files.now()}))
        try:
            ask()
        except ledger.NotSent:
            self._save(lambda record: record["asked"].pop(what))
            raise
        found = look()
        if found is None:
            raise Stop("Apple hasn't confirmed the request yet (%s). Try again in a minute." % what.split(":")[0])
        self._save(lambda record: record["asked"].pop(what))
        return found

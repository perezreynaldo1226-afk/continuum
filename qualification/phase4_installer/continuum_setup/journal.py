"""One installation or repair, written down before every step that changes
something outside. The rules are those of BootstrapCoordinator.swift."""

import json
import os
import uuid

from . import Stop, files

PREPARED, STAGED, INSTALLING, PRESENT = "prepared", "staged", "installing", "present"
INSTALLED, NOT_INSTALLED, NEEDS_REPAIR = "installed", "notInstalled", "needsRepair"
FINISHED = (INSTALLED, NOT_INSTALLED, NEEDS_REPAIR)


class Journal:
    def __init__(self, folder):
        self.folder, self.path = folder, os.path.join(folder, "attempt.json")
        try:
            data = files.read(self.path)
            self.record = files.loads(data) if data is not None else {"schema": 1, "attempt": None, "asked": {}}
            a = self.record["attempt"]
            if self.record["schema"] != 1 or not isinstance(self.record["asked"], dict) or (a is not None and (
                    a["phase"] not in FINISHED + (PREPARED, STAGED, INSTALLING, PRESENT) or type(a["dispatched"]) is not bool or
                    (a["dispatched"] and not a["boot"]) or not isinstance(a["target"]["bundles"], dict) or not uuid.UUID(a["id"]))):
                raise ValueError("damaged")
        except (OSError, ValueError, KeyError, TypeError):
            raise Stop("The record of the installation is damaged. Nothing was changed.") from None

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
        self._save(lambda record: record.update(attempt=dict(attempt, phase=PREPARED, dispatched=False, boot=None, staged=None)))

    def staged_path(self, name):
        return os.path.join(self.folder, "staged-%s.ipa" % name)

    def clear_staged(self):
        """Only files with a name given here, and only once no step needs them."""
        a = self.attempt
        kept = a["staged"]["id"] if a and a["staged"] else None
        for name in os.listdir(self.folder):
            if name.startswith("staged-") and name.endswith(".ipa") and name != "staged-%s.ipa" % kept:
                try:
                    os.remove(os.path.join(self.folder, name))
                except OSError:
                    pass

    def abandon(self):
        if self.attempt is None or self.attempt["dispatched"]:
            raise Stop("This can't be cancelled any more. Run: continuum continue")
        self._save(lambda record: record.update(attempt=None))
        self.clear_staged()

    def dispatch(self, boot):
        """On disk before the installer is asked, and never taken back."""
        a = self.attempt
        if a is None or a["dispatched"] or a["phase"] != STAGED or not boot:
            raise Stop("The phone can't be asked to install now.")
        self.update(dispatched=True, boot=boot, phase=INSTALLING)

    def finish(self, phase):
        self.update(phase=phase)
        self.clear_staged()

    # Everything else that may only be asked for once: a certificate, a device, an app group.

    def is_asked(self, what):
        return what in self.record["asked"]

    def once(self, what, look, ask, not_sent):
        """What `look` finds; else asks for it once and looks again. Without an answer it is only looked for from then
        on. `not_sent(error)`: whether nothing can have been made."""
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
        except Exception as e:
            if not_sent(e):
                self._save(lambda record: record["asked"].pop(what))
            raise
        found = look()
        if found is None:
            raise Stop("Apple hasn't confirmed the request yet (%s). Try again in a minute." % what.split(":")[0])
        self._save(lambda record: record["asked"].pop(what))
        return found

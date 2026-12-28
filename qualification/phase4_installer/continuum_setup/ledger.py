"""The account ledger of phase4/AccountLedger.swift, on the same file, so that
no App ID is asked for twice, whoever asks."""

import base64
import json
import os
import uuid

from . import Stop, files

MAX_AGE = 300


class LedgerError(Stop):
    pass


class PortalUnusable(LedgerError):
    def __init__(self):
        super().__init__("Apple's list of App IDs is not up to date. Try again in a minute.")


class NotEnough(LedgerError):
    def __init__(self):
        super().__init__("Your Apple ID has no App IDs left for this. App IDs of a free account are free again after a week.")


class WrongStep(LedgerError):
    def __init__(self):
        super().__init__("Apple hasn't confirmed an earlier request. Run: continuum check")


class NotSent(Exception):
    """The request certainly never left, or was refused as a whole."""


class Portal:
    """One whole look at the App IDs of a team. `taken`: from before the list was asked for."""

    def __init__(self, team, taken, identifiers, remaining):
        self.team, self.taken, self.identifiers, self.remaining = team, taken, list(identifiers), remaining

    def is_current(self, team, now):
        names = {i.lower() for i in self.identifiers}
        return self.team == team and 0 <= now - self.taken <= MAX_AGE and len(names) == len(self.identifiers)

    def has(self, identifier):
        return identifier.lower() in (i.lower() for i in self.identifiers)


def _is(entry, identifier, team):
    return entry["team"] == team and entry["identifier"].lower() == identifier.lower()


def _check(record):
    """Raises unless every value is what the Swift side reads."""
    def text(d, *names):
        if not isinstance(d, dict) or not all(isinstance(d[n], str) for n in names):
            raise ValueError("damaged")
    release = lambda r: (text(r, "digest", "publisher"), int.__index__(r["sequence"]))
    if int.__index__(record["schema"]) != 1:
        raise ValueError("unknown format")
    for r in record["requests"]:
        text(r, "team", "identifier", "state")
        files.from_swift(r["askedAt"])
        int.__index__(r["checks"])
        if r["state"] not in ("unknown", "notSent") or ("checkedAt" in r and files.from_swift(r["checkedAt"]) is None):
            raise ValueError("damaged")
    for f in record["found"]:
        text(f, "team", "identifier")
        files.from_swift(f["seenAt"])
    for p in record["plans"]:
        text(p, "flow", "attempt", "team")
        uuid.UUID(p["attempt"])
        release(p["release"])
        if p["flow"] not in ("update", "bootstrap") or not all(isinstance(i, str) for i in p["identifiers"]):
            raise ValueError("damaged")
    if "accepted" in record:
        release(record["accepted"])
    if "keys" in record:
        k = record["keys"]
        text(k, "digest", "file")
        files.b64(k["file"])
        int.__index__(k["epoch"]), int.__index__(k["releaseFloor"])
        if not all(isinstance(p, str) for p in k["publishers"]):
            raise ValueError("damaged")
    return record


class Ledger:
    FLOW = "bootstrap"

    def __init__(self, folder):
        self.path = os.path.join(folder, "account.json")
        self.lock = files.Lock(os.path.join(folder, "account.lock"))
        try:
            data = files.read(self.path)
            self.record = _check(files.loads(data)) if data is not None else {"schema": 1, "requests": [], "found": [], "plans": []}
        except (OSError, ValueError, KeyError, TypeError):
            self.lock.close()
            # Only a missing file means that nothing was ever asked.
            raise LedgerError("The record of your App IDs is damaged. Nothing was changed.") from None

    def close(self):
        self.lock.close()

    def _save(self, change):
        record = json.loads(json.dumps(self.record))
        change(record)
        data = json.dumps(record).encode()
        if len(data) > files.MAX:
            raise LedgerError("The record of your App IDs is too large.")
        files.write(self.path, data)
        self.record = record

    @property
    def accepted(self):
        return self.record.get("accepted")

    @property
    def keys(self):
        k = self.record.get("keys")
        return dict(k, file=files.b64(k["file"])) if k else None

    def open(self, team=None):
        return [r for r in self.record["requests"] if r["state"] == "unknown" and team in (None, r["team"])]

    def is_open(self, identifier, team):
        return any(_is(r, identifier, team) for r in self.open())

    def adopt(self, keys):
        """A key list that `trust.verify_keys` accepted."""
        def change(record):
            record["keys"] = dict(keys.accepted, file=base64.b64encode(keys.accepted["file"]).decode())
            if "accepted" in record and record["accepted"]["publisher"] not in keys.accepted["publishers"]:
                del record["accepted"]
        self._save(change)

    def check_not_older(self, release):
        a = self.accepted
        if a and not (release["sequence"] > a["sequence"] or (release["sequence"], release["digest"]) == (a["sequence"], a["digest"])):
            raise LedgerError("A newer version of Continuum was already accepted. Download it first.")

    def begin(self, attempt, release, team, identifiers):
        self.check_not_older(release)

        def change(record):
            record["accepted"] = release
            record["plans"] = [p for p in record["plans"] if p["flow"] != self.FLOW] + [
                {"flow": self.FLOW, "attempt": attempt, "release": release, "team": team, "identifiers": list(identifiers)}]
        self._save(change)

    def keep_plan(self, attempt):
        stays = lambda p: p["flow"] != self.FLOW or p["attempt"] == attempt
        if not all(map(stays, self.record["plans"])):
            self._save(lambda record: record.update(plans=[p for p in record["plans"] if stays(p)]))

    def reserved(self, team):
        """What has to be left for others: open requests, and App IDs that an update still plans to ask for."""
        found = lambda i: any(_is(f, i, team) for f in self.record["found"])
        return {r["identifier"].lower() for r in self.open(team)} | {
            i.lower() for p in self.record["plans"] if p["flow"] != self.FLOW and p["team"] == team for i in p["identifiers"] if not found(i)}

    def _settle(self, record, identifiers, portal):
        for i in identifiers:
            seen = [f["seenAt"] for f in record["found"] if _is(f, i, portal.team)] + [files.to_swift(portal.taken)]
            for name in ("requests", "found"):
                record[name] = [e for e in record[name] if not _is(e, i, portal.team)]
            record["found"].append({"team": portal.team, "identifier": i, "seenAt": max(seen)})

    def register(self, identifier, attempt, team, wanted, now, portal, ask):
        """True if the App ID is there already, False once it was asked for. Only `NotSent`, thrown by `ask`, means that
        nothing can still arrive."""
        plans = self.record["plans"]
        place = next((n for n, p in enumerate(plans) if (p["flow"], p["attempt"], p["team"]) == (self.FLOW, attempt, team)), None)
        if place is None or identifier not in plans[place]["identifiers"] or self.is_open(identifier, team):
            raise WrongStep()
        self.check_not_older(plans[place]["release"])
        taken = files.to_swift(portal.taken)
        newer = all(r["team"] != team or taken > max(r["askedAt"], r.get("checkedAt", r["askedAt"])) for r in self.record["requests"])
        if not portal.is_current(team, now) or not newer:
            raise PortalUnusable()
        if portal.has(identifier):
            self._save(lambda record: self._settle(record, [identifier], portal))
            return True
        if any(f["team"] == team and not portal.has(f["identifier"]) and taken <= f["seenAt"] for f in self.record["found"]):
            raise PortalUnusable()
        needs = [identifier] + list(wanted) + [i for p in plans[:place] if p["team"] == team for i in p["identifiers"]] + [
            r["identifier"] for r in self.open(team)]
        if len({i.lower() for i in needs if not portal.has(i)}) > portal.remaining:
            raise NotEnough()

        def change(record):
            for name in ("requests", "found"):
                record[name] = [e for e in record[name] if not _is(e, identifier, team)]
            record["requests"].append({"team": team, "identifier": identifier, "askedAt": files.to_swift(now), "state": "unknown", "checks": 0})
        self._save(change)
        try:
            ask(identifier)
        except NotSent:
            def undo(record):
                for r in record["requests"]:
                    if _is(r, identifier, team):
                        r["state"] = "notSent"
            self._save(undo)
            raise
        return False

    def check_requests(self, portal, now):
        """Looks for every open request of the team, and sends nothing. What was found."""
        taken = files.to_swift(portal.taken)
        fresh = [r["identifier"] for r in self.open(portal.team) if taken > r.get("checkedAt", r["askedAt"])]
        if not fresh or not portal.is_current(portal.team, now):
            raise PortalUnusable()
        found = [i for i in fresh if portal.has(i)]

        def change(record):
            self._settle(record, found, portal)
            for r in record["requests"]:
                if r["state"] == "unknown" and any(_is(r, i, portal.team) for i in fresh):
                    r["checks"] += 1
                    r["checkedAt"] = taken
        self._save(change)
        return found

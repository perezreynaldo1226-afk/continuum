"""What Continuum's first launch can show about an installation, and what it can't. See ../../FIRST_LAUNCH.md.

An offline contract for a first installation. Nothing uses it, and it opens nothing: whatever it finds, SIGNER_CAN_BE_PROVEN
stays off, and an installation that was asked for stays unsettled. The app's side is phase4/FirstLaunch.swift."""

import base64
import hashlib
import json
import os
import re
import uuid

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import ed25519

from . import Stop, apple, files, phone, trust

CONTEXT = b"Continuum first launch challenge v1\n"
MOST = 64 * 1024
OPEN_FOR = 30 * 60          # Seconds.

# There is no word for "proven".
UNRESOLVED = "unresolved"           # Something is missing.
CONTRADICTED = "contradicted"       # Something is different. That stays, whatever comes later.
CORROBORATED = "corroborated"       # All of it fits. Part of that is only the app's own word.

FROM_IOS = ("restarted", "ios", "app", "name", "team", "storage", "marker", "signer_name")
FROM_APP = ("app_release", "app_ios", "app_boot", "app_parts", "app_names", "app_teams", "app_certificates", "app_code", "app_storage", "app_permissions", "app_still_valid")
HEX = {"certificate": 64, "code": 40, "profile": 64}


def is_hex(value, length):
    return isinstance(value, str) and re.fullmatch("[0-9a-f]{%d}" % length, value) is not None


def now_seconds():
    return int(files.now())


class FirstLaunch:
    """The questions and answers of one attempt, each on disk before it is used. `path`: a file of Setup's own.

    It has one owner from the time it is opened until `close`: a second one can't be opened meanwhile, in this program or another. The file is only
    read while the lock is held, and nothing is done after `close`, so nobody acts or writes on an older state."""

    def __init__(self, path):
        self.path, self.record = path, None
        self.lock = files.Lock(path + ".lock")
        try:
            self._load()
        except BaseException:
            self.close()
            raise

    def close(self):
        self.lock.close()

    def _load(self):
        path = self.path
        try:
            data = files.read(path)
            self.record = files.loads(data) if data is not None else None
            r = self.record
            if data is not None and (r["schema"] != 1 or not uuid.UUID(r["attempt"]) or len(files.b64(r["key"])) != 32 or
                                     r["verdict"] not in (None, UNRESOLVED, CONTRADICTED, CORROBORATED) or
                                     not (r["intent"] is None or isinstance(r["intent"], dict)) or not (r["open"] is None or (
                                         len(files.b64(r["open"]["nonce"])) == 32 and trust.integer(r["open"]["until"]) and is_hex(r["open"]["digest"], 64) and
                                         files.b64(r["open"]["file"])))):
                raise ValueError("damaged")
        except (OSError, ValueError, KeyError, TypeError):
            raise Stop("The record of the first launch is damaged. Nothing was changed.") from None

    def _owned(self):
        if self.lock.fd is None:
            raise Stop("This record is not open any more. Nothing was changed.")

    def _save(self, **changes):
        self._owned()
        record = dict(self.record or {}, **changes)
        files.write(self.path, json.dumps(record).encode())
        self.record = record

    def _key(self):
        return ed25519.Ed25519PrivateKey.from_private_bytes(files.b64(self.record["key"]))

    def _public(self):
        public = self._key().public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)
        return {"attempt": self.record["attempt"], "key": base64.b64encode(public).decode()}

    def prepare(self, attempt):
        """What goes into the app's signed Info.plist: the attempt, and the public half of a key that is made for it alone. The other
        half never leaves this file."""
        self._owned()
        if attempt["kind"] != "install" or attempt["dispatched"]:
            raise Stop("This is only for a first installation that was not asked for yet.")
        if self.record is None:
            key = ed25519.Ed25519PrivateKey.generate().private_bytes(serialization.Encoding.Raw, serialization.PrivateFormat.Raw, serialization.NoEncryption())
            self._save(schema=1, attempt=attempt["id"], key=base64.b64encode(key).decode(), intent=None, open=None, verdict=None, seen=None)
        elif self.record["attempt"] != attempt["id"]:
            raise Stop("The record of another first launch is still there.")
        elif self.record["intent"]:
            raise Stop("This installation was prepared already.")
        return self._public()

    def bind(self, attempt, artifact, marker, signer):
        """Everything that is expected, right before the iPhone is asked to install, and never changed after that. `artifact`: size and SHA-256 of the
        package that was checked. `marker`: all of what is in its Info.plist. `signer`: the name in the certificate."""
        self._owned()
        if self.record is None or self.record["intent"] or self.record["attempt"] != attempt["id"] or attempt["dispatched"]:
            raise Stop("The first launch can't be prepared now.")
        roles, parts = attempt["target"]["bundles"], {}
        for role, identifier in roles.items():
            q = attempt["profiles"][role]
            parts[role] = {"identifier": identifier, "code": sorted(attempt["code"][role]), "profile": q["digest"], "until": int(q["until"])}
        if "host" not in roles or not signer or not trust.integer(artifact[0]) or not is_hex(artifact[1], 64) or not is_hex(attempt["certificate"], 64) or \
                marker.get("firstLaunch") != self._public() or \
                not all(p["code"] and all(is_hex(c, HEX["code"]) for c in p["code"]) and is_hex(p["profile"], HEX["profile"]) for p in parts.values()):
            raise Stop("Not everything that is expected is known. Nothing was installed.")
        self._save(intent={"artifact": list(artifact), "marker": marker, "signer": signer, "udid": attempt["udid"], "os": attempt["os"], "build": attempt["build"],
                           "team": attempt["target"]["team"], "group": attempt["target"]["group"], "certificate": attempt["certificate"],
                           "release": {k: attempt["release"][k] for k in ("sequence", "digest")}, "parts": parts})

    def challenge(self, attempt):
        """The question for the app, as a file. The same one while it is open; after that a new one, and the old one counts no more. Asking again never
        touches the installation."""
        self._owned()
        r = self.record
        if r is None or not r["intent"] or r["attempt"] != attempt["id"] or not attempt["dispatched"]:
            raise Stop("Nothing was installed that could be asked.")
        if r["verdict"] in (CONTRADICTED, CORROBORATED):
            raise Stop("The first launch was looked at already.")
        now = now_seconds()
        if r["open"] and r["open"]["issued"] <= now < r["open"]["until"]:
            return files.b64(r["open"]["file"])
        nonce = base64.b64encode(os.urandom(32)).decode()
        payload = json.dumps({"schema": 1, "attempt": r["attempt"], "nonce": nonce, "identifier": r["intent"]["parts"]["host"]["identifier"],
                              "issued": now, "until": now + OPEN_FOR}, sort_keys=True).encode()
        file = json.dumps({"keyID": r["attempt"], "payload": base64.b64encode(payload).decode(),
                           "signature": base64.b64encode(self._key().sign(CONTEXT + payload)).decode()}).encode()
        self._save(open={"nonce": nonce, "issued": now, "until": now + OPEN_FOR, "digest": hashlib.sha256(payload).hexdigest(),
                         "file": base64.b64encode(file).decode()})
        return file

    def accept(self, attempt, data, reading):
        """(the verdict, {what: "fits" | "differs" | "missing"}). `data`: the app's file, or None. `reading`: a look at the iPhone after that file was read.
        A question is used up on disk before its answer is judged, so an answer counts once, also after a crash. The verdict is only for the user: it settles nothing and allows nothing."""
        self._owned()
        r = self.record
        if r is None or not r["intent"] or r["attempt"] != attempt["id"] or not attempt["dispatched"]:
            raise Stop("Nothing was installed that could be asked.")
        if r["verdict"] in (CONTRADICTED, CORROBORATED):
            return r["verdict"], dict(r["seen"])
        answer = self._answer(data)
        if reading.udid != r["intent"]["udid"]:
            raise Stop("This is another iPhone than the one this was started with.")
        if answer is not None:
            self._save(open=None)
        found = {**from_ios(r["intent"], attempt["boot"], reading), **from_app(r["intent"], answer, reading)}
        # What another program wrote, or an old file, says nothing against the app: `_answer` gave None for it.
        verdict = CONTRADICTED if "differs" in found.values() else UNRESOLVED if "missing" in found.values() else CORROBORATED
        self._save(verdict=verdict, seen=found)
        return verdict, dict(found)

    def _answer(self, data):
        """The answer to the question that is open, if this is one, whole and in the known form."""
        q = self.record["open"]
        if not data or len(data) > MOST or not q or not q["issued"] <= now_seconds() < q["until"]:
            return None
        try:
            a = files.loads(data)
            if set(a) != {"schema", "attempt", "nonce", "challenge", "identifier", "sequence", "release", "os", "build", "boot", "parts"} or a["schema"] != 1 or \
                    (a["attempt"], a["nonce"], a["challenge"]) != (self.record["attempt"], q["nonce"], q["digest"]) or not trust.integer(a["sequence"]) or \
                    not all(isinstance(a[k], str) for k in ("identifier", "release", "os", "build", "boot")) or not isinstance(a["parts"], dict):
                return None
            for p in a["parts"].values():
                if set(p) != {"identifier", "team", "certificate", "code", "groups", "profile", "until"} or not all(is_hex(p[k], n) for k, n in HEX.items()) or \
                        not trust.integer(p["until"]) or not isinstance(p["groups"], list) or not all(isinstance(g, str) for g in p["groups"]) or not all(isinstance(p[k], str) for k in ("identifier", "team")):
                    return None
        except (ValueError, TypeError, AttributeError, RecursionError):
            return None
        return a


def said(good):
    return "fits" if good else "differs"


def known(good):
    """For what can change by itself in the meantime: it can fit, but never speaks against the app."""
    return "fits" if good else "missing"


def from_ios(intent, boot, reading):
    """What iOS itself says, through a connection to the iPhone that the pairing proves. The app has no part in it."""
    host = intent["parts"]["host"]["identifier"]
    out = dict.fromkeys(FROM_IOS, "missing")
    out["restarted"] = known(reading.boot != boot)      # Until then the installer may still be working on it.
    out["ios"] = known((reading.os, reading.build) == (intent["os"], intent["build"]))
    app = next((a for a in reading.apps if a["CFBundleIdentifier"] == host), None)
    if app is None:
        return out
    if app.get("Path") and app.get("Container"):
        out["app"] = "fits"
    e = app.get("Entitlements")
    if isinstance(e, dict):
        for name, key, wanted in (("name", "application-identifier", "%s.%s" % (intent["team"], host)), ("team", "com.apple.developer.team-identifier", intent["team"])):
            if key in e:
                out[name] = said(e[key] == wanted)
        groups, places = e.get(apple.GROUPS), app.get("GroupContainers")
        if isinstance(groups, list) and isinstance(places, dict):
            out["storage"] = said(intent["group"] in groups and intent["group"] in places)
    if phone.MARKER in app:                 # From the Info.plist that was signed, with the key of this very attempt.
        out["marker"] = said(app[phone.MARKER] == intent["marker"])
    if app.get("SignerIdentity"):           # Every certificate of the same person has this name.
        out["signer_name"] = said(app["SignerIdentity"] == intent["signer"])
    return out


def from_app(intent, answer, reading):
    """What only the app says. Whoever can write into its Documents could have said all of it."""
    if answer is None:
        return dict.fromkeys(FROM_APP, "missing")
    wanted, parts = intent["parts"], answer["parts"]
    same = set(parts) == set(wanted) and answer["identifier"] == wanted["host"]["identifier"]
    every = lambda good: said(same and all(good(parts[r], w) for r, w in wanted.items()))
    return {"app_release": said({k: answer[a] for k, a in (("sequence", "sequence"), ("digest", "release"))} == intent["release"]),
            "app_ios": known((answer["os"], answer["build"]) == (reading.os, reading.build)), "app_boot": known(answer["boot"] == reading.boot),
            "app_parts": said(same), "app_names": every(lambda p, w: p["identifier"] == w["identifier"]), "app_teams": every(lambda p, w: p["team"] == intent["team"]),
            "app_certificates": every(lambda p, w: p["certificate"] == intent["certificate"]), "app_code": every(lambda p, w: p["code"] in w["code"]),
            "app_storage": every(lambda p, w: intent["group"] in p["groups"]),
            "app_permissions": every(lambda p, w: (p["profile"], p["until"]) == (w["profile"], w["until"])),
            "app_still_valid": known(all(w["until"] > files.now() for w in wanted.values()))}

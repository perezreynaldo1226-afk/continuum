"""python3 -m continuum_setup.probe

Runs in a-Shell and looks at the iPhone it is on, without changing it: whether it can be reached, which iOS it has, and whether it tells
enough about apps, extensions and permissions to prove an installation later. No Apple ID, no signing, no upload.

The report has only words from the lists below, numbers, and the iOS version and build. No names, identifiers or keys. It
stays on this device: nothing sends it. It asks an iPhone once: after that it only shows its report again. It uses the pairing that is there, and never makes or takes in another one."""

import hashlib
import json
import os
import pathlib
import plistlib
import re
import struct
import sys
import threading
import time

from baristore import ashell
from baristore.device import rppairing, services, session

from . import Stop, __main__ as program, apple, files, link, phone, trust

KEPT = "probe.json"         # From the first look, and only read: it can recognize a start of the iPhone.
# Of this look. The report of the first one stays as it is.
ONCE, REPORT = "look-2-started", "continuum-report-2.json"
# Seconds: for one check, for a stopped one to end, for closing, and for everything, both of those included.
EACH, GRACE, CLOSE, ALL = 45, 3, 5, 300
# The first look asked for "PluginKitPlugin" and got an empty list without an error, for a phone full of apps. "Lookup" with "Any",
# or with the names of what is wanted, is how pymobiledevice3 asks (services/installation_proxy.py, get_apps).
APP, EVERY = "User", "Any"
KINDS = ("User", "System", "Hidden", "Internal", "PluginKitPlugin")
# The parts that LiveContainer can have, and an extension of iOS itself that others have seen listed: if not even that one is told
# about, this question is no way to extensions.
PARTS = ("LiveProcess", "LaunchAppExtension", "ShareExtension", "LiveWidget")
CONTROL = "com.apple.stocks.widget"
MOST = 12                   # Apps signed by the user whose parts are asked for.

# What may be sent, byte for byte. One question for each connection.
HELLO = {"Label": "BariStore", "ProtocolVersion": "2", "Request": "RSDCheckin"}
BROWSE = [{"Command": "Browse", "ClientOptions": dict({"ApplicationType": APP}, **more)} for more in ({"ReturnAttributes": list(phone.ATTRIBUTES)}, {})]
LOOKUP = {"Command": "Lookup", "ClientOptions": {"ApplicationType": EVERY, "ReturnAttributes": ["CFBundleIdentifier", "ApplicationType", "Path"]}}
QUESTIONS = {services.INSTALL: BROWSE + [LOOKUP], services.MISAGENT: [{"MessageType": "CopyAll", "ProfileType": "Provisioning"}]}

# Settings of BariStore that would lead it elsewhere, or show its log.
FOREIGN = ("BARISTORE_DEVICE", "BARISTORE_ECHO")

# Fields that iOS may add by itself. Any other name is only counted.
# INFO_FIELDS are none of these: Xcode writes them into an app's own Info.plist, and their names only look like evidence.
SIGNER_FIELDS = ("SignerIdentity", "SignerOrganization")
CERTIFICATE_FIELDS = ("SignerCertificate", "SigningCertificate", "SignerCertificateHash", "SigningCertificateHash", "CertificateHash")
CODE_FIELDS = ("CDHash", "CodeDirectoryHash", "CodeSignatureHash", "UniqueCodeIdentifier")
OTHER_FIELDS = ("Entitlements", "TeamIdentifier", "ProfileValidated", "UPPValidated", "FreeProfileValidated", "SignatureExpirationDate",
                "SignatureVersion", "CodeInfoIdentifier")
INFO_FIELDS = ("DTXcode", "DTXcodeBuild", "CFBundleSignature", "ITSEncryptionExportComplianceCode")
KNOWN = SIGNER_FIELDS + CERTIFICATE_FIELDS + CODE_FIELDS + OTHER_FIELDS + INFO_FIELDS
TYPES = ((bool, "yes_or_no"), (int, "number"), (float, "number"), (str, "text"), (bytes, "data"), (list, "list"), (dict, "mapping"))
EVIDENCE = re.compile("hash|sign|cert|profile|team|code|valid", re.I)

# (check, service, operation)
CHECKS = (("pairing_file", "this_device", "read"), ("loopback", "loopback_vpn", "send_to_itself"),
          ("find_iphone", "remote_pairing", "find"), ("connect", "remote_pairing", "verify_pairing"),
          ("device_signature", "remote_pairing", "verify_device"),
          ("ios_version", "device_info", "read"), ("device_identity", "device_info", "read"), ("start_identity", "device_info", "read"),
          ("apps", "installation_proxy", "list_apps"), ("app_fields", "installation_proxy", "list_apps_with_all_fields"),
          ("every_kind", "installation_proxy", "look_up_every_kind"), ("parts", "installation_proxy", "look_up_parts_by_name"),
          ("profiles", "misagent", "list_profiles"), ("profiles_again", "misagent", "list_profiles"),
          ("counts", "report", "compare"), ("signer_name", "report", "compare"), ("signing_certificate", "report", "compare"),
          ("code_identity", "report", "compare"), ("signer_name_of_parts", "report", "compare"),
          ("signing_certificate_of_parts", "report", "compare"), ("code_identity_of_parts", "report", "compare"),
          ("parts_and_permissions", "report", "compare"))
STAGES = {"this_device": "prepare", "loopback_vpn": "connection", "remote_pairing": "connection", "device_info": "read", "installation_proxy": "read", "misagent": "read",
          "report": "compare"}
PASS, FAIL, UNAVAILABLE = "PASS", "FAIL", "UNAVAILABLE"
HELP = {
    "not_paired": "This iPhone isn't paired with this program, or no longer. Don't pair again by yourself. Send the report.",
    "wrong_device": "What answered did not prove that it is the paired iPhone. Don't run this again. Send the report.",
    "no_loopback_vpn": "Wi-Fi or the loopback VPN is off, or stopped. Send the report.",
    "no_answer": "The iPhone didn't answer. Send the report.",
    "timeout": "The iPhone took too long. Send the report.",
    "not_offered": "This iOS doesn't offer this, or Developer Mode is off. Send the report.",
    "refused": "The iPhone refused a question. Nothing was changed. Send the report.",
    "connection_lost": "The connection ended early. Keep a-Shell open and in front. Send the report.",
    "blocked": "This program stopped itself from sending something. Don't run it again. Send the report.",
    "incomplete": "A part of the iPhone's answer could not be read. Send the report.",
    "malformed": "The iPhone answered in a form that this program doesn't know. Send the report.",
    "unexpected": "Something unplanned happened. Send the report.",
}
ERRORS = tuple(HELP) + ("not_reached",)
# "empty": iOS said that there are none. "missing": it said nothing about it. "partial": some of it could not be read.
EVIDENCES = ("present", "missing", "empty", "partial", "different", "unsupported", "not_checked")
ANSWERS = ("ApplicationVerificationFailed", "APIInternalError", "APIEndpointError", "InvalidArgument", "Unsupported", "PermissionDenied")


class Blocked(Exception):
    pass


class NotOffered(Exception):
    pass


class Malformed(Exception):
    """An answer, but not in the form that is known. That is something else than an empty one."""


def check_probe():
    from . import PROBE
    if not PROBE:
        raise Stop("This is a test build. It can't look at an iPhone yet.")


def frame(question):
    body = plistlib.dumps(question, fmt=plistlib.FMT_XML)
    return struct.pack(">I", len(body)) + body


class Limit:
    """The time that one piece of work has, and the connections it opened. Once it is over they are closed, also one that
    opens only then."""

    def __init__(self, seconds):
        self.until, self.over, self.lock, self.open = time.monotonic() + seconds, False, threading.Lock(), []

    def left(self):
        left = self.until - time.monotonic()
        if self.over or left <= 0:
            raise TimeoutError()
        return left

    def hold(self, conn):
        with self.lock:
            late = self.over or time.monotonic() >= self.until
            if not late:
                self.open.append(conn)
        if late:
            conn.close()
            raise TimeoutError()
        return conn

    def cancel(self):
        """Over from now on. Closing may hang, too, so each connection is closed beside this: the threads that do it."""
        self.over = True
        with self.lock:
            held, self.open = self.open, []

        def close(conn):
            try:
                conn.close()
            except Exception:
                pass
        threads = [threading.Thread(target=close, args=(conn,), daemon=True) for conn in held]
        for t in threads:
            t.start()
        return threads


class Wire:
    """A connection to one service. It sends the greeting, then one of that service's questions, and nothing else, and
    nothing once its time is over."""

    PIECE = 16 << 10

    def __init__(self, conn, questions, limit):
        self._conn, self._next, self._limit = conn, [[frame(HELLO)], [frame(q) for q in questions]], limit

    def write_all(self, data, timeout=EACH):
        if not self._next or bytes(data) not in self._next[0]:
            self._next = []
            raise Blocked()
        left = self._limit.left()
        self._next.pop(0)
        self._conn.write_all(data, min(left, timeout))

    def read_exact(self, n, timeout=EACH):
        # In pieces: BariStore starts its time again whenever something came.
        out = bytearray()
        while True:
            left = self._limit.left()
            if len(out) == n:
                return bytes(out)
            out += self._conn.read_exact(min(n - len(out), self.PIECE), min(left, timeout))

    def close(self):
        self._conn.close()


class Look(session.Session):
    """A connection to this very phone that opens two services, and only to ask."""

    def __init__(self, record, where, limit):
        check_probe()
        if where[0] != session.LOOPBACK or session.override_endpoint():
            raise Blocked()
        limit.left()
        # Whether the phone proved who it is. A pairing file from elsewhere often has no key to check that with.
        self.proven, self.limit, self.named = bool(record.peer.public_key), limit, []
        try:
            super().__init__(record, where, self.proven)
        except BaseException:
            # BariStore closes it after the errors it knows.
            tunnel = getattr(self, "tunnel", None)
            if tunnel:
                tunnel.close()
            raise
        limit.hold(self)

    def connect(self, names):
        if names not in QUESTIONS:
            raise Blocked()
        if not any(n in self.services for n in names):
            raise NotOffered()
        limit = self.limit
        limit.left()
        return Wire(limit.hold(super().connect(names)), QUESTIONS[names] + (self.named if names == services.INSTALL else []), limit)

    def ask_for_parts(self, hosts):
        """The one question that is not fixed: by name, for the parts that these apps can have. Its form is fixed, it is made
        once, and the names come from this phone and go only to it."""
        if self.named or len(hosts) > MOST or not all(trust.is_identifier(h) for h in hosts):
            raise Blocked()
        names = ["%s.%s" % (h, p) for h in sorted(hosts) for p in PARTS]
        self.named = [{"Command": "Lookup", "ClientOptions": {"ApplicationType": EVERY, "BundleIDs": names + [CONTROL]}}]
        return names


def category(e):
    """(what kind of error, a code). Never its text: it could hold something private."""
    if isinstance(e, phone.Refused):
        return "refused", e.answer if e.answer in ANSWERS else None
    if isinstance(e, services.ServiceError):
        status = re.search(r"\(status (-?\d{1,10})\)$", str(e))
        return "refused", int(status.group(1)) if status else None
    if isinstance(e, OSError) and not isinstance(e, TimeoutError):
        return "connection_lost", e.errno if type(e.errno) is int else None
    if isinstance(e, session.OpenError) and isinstance(e.__context__, rppairing.Stranger):
        return "wrong_device", None
    for kind, name in ((Blocked, "blocked"), (NotOffered, "not_offered"), (Malformed, "malformed"), (TimeoutError, "timeout"), (session.NotPaired, "not_paired"),
                       (session.NoRoute, "no_loopback_vpn"), (session.OpenError, "no_answer"), (Stop, "no_answer")):
        if isinstance(e, kind):
            return name, None
    return ("connection_lost" if type(e).__name__ == "TcpError" else "unexpected"), None


def ended(threads):
    """Whether all of them end within `GRACE` seconds, taken together."""
    until = time.monotonic() + GRACE
    for t in threads:
        t.join(max(0, until - time.monotonic()))
    return not any(t.is_alive() for t in threads)


def bounded(limit, ask):
    """(what `ask` gives, whether it ended). When the time is over its connections are closed. That and the work itself get
    one moment to end, and are then left behind."""
    out = []

    def work():
        try:
            out.append((True, ask(limit)))
        except BaseException as e:
            out.append((False, e))
    t = threading.Thread(target=work, daemon=True)
    try:
        t.start()
        t.join(max(0, limit.until - time.monotonic()))
    except BaseException:
        ended(limit.cancel())   # Ctrl-C.
        raise
    if t.is_alive():
        return (False, TimeoutError()), ended(limit.cancel() + [t])
    return out[0], True


class Report:
    def __init__(self, tell):
        # The time for the last check to end and for closing is kept back.
        self.checks, self.tell, self.until = {}, tell, time.monotonic() + ALL - GRACE - 2 * CLOSE
        self.phone, self.stuck = None, False

    def close(self):
        """The connection to the phone, for good. Whatever still waits for it ends with an error."""
        found, self.phone = self.phone, None
        if found and not bounded(Limit(CLOSE), lambda limit: found.close())[1]:
            self.stuck = True

    def check(self, name, ask, enough=lambda found: True, local=False):
        """What `ask` found, or None. `enough` says whether that is good, or gives (status, evidence, error) if it is neither good nor nothing. An error in one of them does not stop the others. Only one that doesn't end when it is
        stopped does: then the phone isn't asked anything more."""
        if self.stuck and not local:
            return self.skip(name)
        start, found, error, code = time.monotonic(), None, None, None
        try:
            limit = Limit(min(EACH, self.until - start))
            limit.left()
            if self.phone:
                self.phone.limit = limit
            (well, found), over = bounded(limit, ask)
            if not over:
                self.stuck = True
                self.close()
            if not well:
                raise found
            good = enough(found)
            status, evidence, error = good if isinstance(good, tuple) else (PASS, "present", None) if good else (UNAVAILABLE, "missing", None)
        except Exception as e:
            found, (error, code) = None, category(e)
            status, evidence = (UNAVAILABLE, "unsupported") if error == "not_offered" else (FAIL, "not_checked")
        self.add(name, status, evidence, error, code, int((time.monotonic() - start) * 1000))
        return found

    def skip(self, *names):
        for name in names:
            self.add(name, UNAVAILABLE, "not_checked", "not_reached", None, 0)

    def add(self, name, status, evidence, error, code, elapsed):
        service, operation = next((s, o) for n, s, o in CHECKS if n == name)
        self.checks[name] = {"check": name, "service": service, "operation": operation, "stage": STAGES[service], "status": status,
                             "evidence": evidence, "error": error, "code": code, "ms": elapsed}
        self.tell("%-11s %s%s" % (status, name, " (%s)" % error if error else ""))

    def passed(self, *names):
        return all(self.checks[n]["status"] == PASS for n in names)


def text(value):
    return isinstance(value, str) and value != ""


def count(items, good):
    return sum(1 for i in items if good(i))


def describe(items):
    """How many of them iOS tells each thing about."""
    has = lambda key: lambda a: text(a.get(key))
    entitled = lambda key: lambda a: isinstance(a.get("Entitlements"), dict) and key in a["Entitlements"]
    return {"count": len(items), "path": count(items, has("Path")), "container": count(items, has("Container")),
            "group_containers": count(items, lambda a: isinstance(a.get("GroupContainers"), dict)), "signer": count(items, has("SignerIdentity")),
            "entitlements": count(items, lambda a: isinstance(a.get("Entitlements"), dict)), "name": count(items, entitled("application-identifier")),
            "team": count(items, entitled("com.apple.developer.team-identifier")), "groups": count(items, entitled(apple.GROUPS))}


def kind(value):
    """What sort of thing it is, and nothing about what it says."""
    return next((name for t, name in TYPES if isinstance(value, t)), "other")


def fields(items, own):
    """How many of them iOS tells each known thing about: of all, and of those that a personal or paid Apple ID signed (`own`:
    their identifiers, only used here). Unknown names are never shown, as an app could have made them up, but counted."""
    signed = [a for a in items if a["CFBundleIdentifier"] in own]
    names = lambda some, join: join(*(set(a) for a in some)) if some else set()
    unknown = lambda some, join: count(names(some, join) - set(KNOWN), EVIDENCE.search)
    return {"count": len(items), "developer_signed": len(signed),
            "known": [{"field": k, "all": count(items, lambda a: k in a), "developer_signed": count(signed, lambda a: k in a),
                       "types": sorted({kind(a[k]) for a in items if k in a})}
                      for k in KNOWN if any(k in a for a in items)],
            "unknown_that_could_matter": {
                "on_every_one": unknown(items, set.intersection), "on_any": unknown(items, set.union),
                "on_every_developer_signed": unknown(signed, set.intersection), "on_any_developer_signed": unknown(signed, set.union)}}


def on_every(f, name):
    """Whether iOS tells this about every one of them, and there is at least one."""
    return f["count"] > 0 and any(k["field"] == name and k["all"] == f["count"] for k in f["known"])


def looked_up(session, question):
    """{identifier: what iOS says about it}."""
    s = services.ServiceConn.open(session, services.INSTALL)
    try:
        s.send(question)
        reply = s.recv()
    finally:
        s.close()
    if "Error" in reply:
        raise phone.Refused(reply["Error"])
    found = reply.get("LookupResult")
    if not isinstance(found, dict) or not all(text(i) and isinstance(a, dict) for i, a in found.items()):
        raise Malformed()
    return found


def every_kind(found, apps):
    """What an answer to `LOOKUP` has: how many of each kind, and how many lie inside an app."""
    kinds = [a.get("ApplicationType") for a in found.values()]
    roots = [a["Path"] + "/" for a in apps if text(a.get("Path"))]
    return {"count": len(found), "kinds": [{"kind": k, "count": kinds.count(k)} for k in KINDS if k in kinds],
            "other_kinds": count(kinds, lambda k: k not in KINDS), "inside_an_app": count(found.values(), lambda a: any(str(a.get("Path")).startswith(r) for r in roots))}


def named_parts(found, names, apps):
    """What iOS says about each part that was asked for by name, with everything it has about it."""
    parts = [dict(a, CFBundleIdentifier=i) for i, a in found.items() if i in names]
    host = {a["CFBundleIdentifier"]: a for a in apps}
    of = lambda p: host[p["CFBundleIdentifier"].rsplit(".", 1)[0]]
    return {"asked": len(names), "control_was_told": CONTROL in found, "not_asked_for": count(found, lambda i: i not in names and i != CONTROL),
            "inside_their_app": count(parts, lambda p: p in inside(of(p), parts)),
            "same_signer": count(parts, lambda p: text(p.get("SignerIdentity")) and p["SignerIdentity"] == of(p).get("SignerIdentity")),
            "told": describe(parts), "fields": fields(parts, {p["CFBundleIdentifier"] for p in parts})}, parts


class Answer:
    """The iPhone's list of permissions, as it came: BariStore's reader leaves out what it doesn't know without saying so."""

    def __init__(self, session):
        s = services.ServiceConn.open(session, services.MISAGENT)
        try:
            reply = s.request(QUESTIONS[services.MISAGENT][0])
        finally:
            s.close()
        if not isinstance(reply, dict) or type(reply.get("Status")) is not int:
            raise Malformed()
        if reply["Status"] != 0:
            raise services.ServiceError("(status %d)" % reply["Status"])
        self.form = kind(reply["Payload"]) if "Payload" in reply else "missing"
        items = reply["Payload"] if self.form == "list" else []
        self.kinds, self.found = [kind(i) for i in items], [i for i in items if isinstance(i, bytes)]
        self.profiles = read_profiles(self.found)

    def state(self):
        """Good only if it is a list with something in it, and every single entry could be read."""
        if self.form != "list":
            return FAIL, "not_checked", "malformed"
        if not self.kinds:
            return UNAVAILABLE, "empty", None
        if len(self.profiles) != len(self.kinds):
            return UNAVAILABLE, "partial", "incomplete"
        return PASS, "present", None

    def same(self, other):
        """Whether this is the same answer as another one, and both are good. In any order, but each as often."""
        if self.state()[0] != PASS or other is None:
            return self.state() if self.state()[0] != PASS else (UNAVAILABLE, "not_checked", None)
        return other.state() if other.state()[0] != PASS else (PASS, "present", None) if sorted(self.found) == sorted(other.found) else (UNAVAILABLE, "different", None)


def read_profiles(found):
    out = []
    for data in found:
        try:
            out.append(apple.read_profile(data))
        except Exception:
            continue
    return out


def is_own(a):
    return isinstance(a.get("Entitlements"), dict) and a["Entitlements"].get("get-task-allow") is True


def inside(a, extensions):
    return [e for e in extensions if text(a.get("Path")) and str(e.get("Path")).startswith(a["Path"] + "/")]


def own_apps(apps, extensions, profiles):
    """What Continuum Setup needs, tried on the apps that a personal or paid Apple ID signed."""
    own = [a for a in apps if is_own(a)]
    names = lambda a: [q for q in profiles if (q["team"] + "." + q["identifier"]) == a["Entitlements"].get("application-identifier")]
    parts = lambda a: inside(a, extensions)
    return {"count": len(own), "with_profile": count(own, names),
            "signer_is_in_profile": count(own, lambda a: any(a.get("SignerIdentity") in q["certificates"].values() for q in names(a))),
            "signer_is_one_certificate": count(own, lambda a: any(list(q["certificates"].values()).count(a.get("SignerIdentity")) == 1 for q in names(a))),
            "with_extensions": count(own, parts),
            "extensions_have_same_signer": count(own, lambda a: parts(a) and all(e.get("SignerIdentity") == a.get("SignerIdentity") for e in parts(a)))}


def find(limit):
    """Where this phone's pairing service answers. Only the usual port and the ones iOS names are tried: BariStore's search of
    all ports can't be stopped."""
    tried = []
    for ports in (lambda: [session.PAIRING_PORT], session.advertised_ports):
        for port in ports():
            if port in tried:
                continue
            tried.append(port)
            limit.left()
            answer = session.knock(session.LOOPBACK, port, min(5, limit.left()))
            if answer == session.ANSWERED:
                return session.LOOPBACK, port
            if answer == session.SILENT and port == session.PAIRING_PORT:
                raise session.NoRoute("")
    raise session.OpenError("")


def loops(limit):
    """Whether what is sent to the VPN's address comes back to this program. Then that address is this phone, and no other."""
    for _ in range(5):
        limit.left()
        if session.looped(1):
            return True
    raise session.NoRoute("")


def connect(r, once):
    """Whether there is a connection, in `r.phone`. `once()`: right before the iPhone is contacted for the first time."""
    after = lambda name: [n for n, _, _ in CHECKS][[n for n, _, _ in CHECKS].index(name) + 1:]

    def paired(limit):
        try:
            return link.record()
        except Stop:
            raise session.NotPaired() from None
    record = r.check("pairing_file", paired, local=True)
    where = None
    for name, ask in (("pairing_file", None), ("loopback", loops), ("find_iphone", find), ("connect", lambda limit: Look(record, where, limit))):
        found = r.check(name, ask) if ask else record
        if found is None:
            r.skip(*after(name))
            return False
        if name == "loopback":
            once()              # From here on the iPhone is asked.
        if name == "find_iphone":
            where = found
    r.phone = found
    r.check("device_signature", lambda limit: r.phone.proven, bool, local=True)
    return True


def look(r, salt, last=None):
    """The parts of the report. Changes nothing."""
    phone_, own = r.phone, set()
    p, out = phone_.properties, {"os": None, "build": None}

    def version(limit):
        if re.fullmatch(r"\d{1,2}(\.\d{1,2}){1,2}", str(p.get("OSVersion"))) and re.fullmatch(r"\d{2}[A-Z]\d{1,5}[a-z]?", str(p.get("BuildVersion"))):
            return {"os": p["OSVersion"], "build": p["BuildVersion"]}
        return {}
    # What a check finds is only used if it ended in time, so none of them writes into the report itself.
    out.update(r.check("ios_version", version, bool, local=True) or {})
    r.check("device_identity", lambda limit: text(p.get("UniqueDeviceID")), bool, local=True)
    r.check("start_identity", lambda limit: text(p.get("BootSessionUUID")), bool, local=True)
    # Only to see whether it is another start than the one of the first look.
    start = hashlib.sha256((salt + p["BootSessionUUID"]).encode()).hexdigest() if r.passed("start_identity") else None
    out["same_start_as_before"] = start == last if start and last else None

    apps = r.check("apps", lambda limit: phone.listed(phone_, APP), bool)
    own = {a["CFBundleIdentifier"] for a in apps or [] if is_own(a)}
    some = lambda f: f["count"] > 0
    all_apps = r.check("app_fields", lambda limit: fields(phone.listed(phone_, APP, None), own), some)
    every = r.check("every_kind", lambda limit: every_kind(looked_up(phone_, LOOKUP), apps or []), lambda f: f["inside_an_app"] > 0)

    def ask_parts(limit):
        names = phone_.ask_for_parts(own)
        return named_parts(looked_up(phone_, phone_.named[0]), set(names), apps or [])
    told, parts = r.check("parts", ask_parts, lambda f: bool(f[1])) or (None, None)
    listed = r.check("profiles", lambda limit: Answer(phone_), Answer.state)
    again = r.check("profiles_again", lambda limit: Answer(phone_), lambda more: more.same(listed))
    r.close()                   # Nothing more is asked.

    def counts(limit):
        profiles = listed.profiles if listed else []
        return {
            "apps": describe(apps) if apps is not None else None, "app_fields": all_apps, "every_kind": every, "parts": told,
            "profiles": None if listed is None else {
                "answer": listed.form, "entries": [{"kind": k, "count": listed.kinds.count(k)} for k in sorted(set(listed.kinds))],
                "count": len(listed.found), "left_out": len(listed.kinds) - len(listed.found), "unreadable": len(listed.found) - len(profiles), "repeated": len(listed.found) - len(set(listed.found)),
                "expired": count(profiles, lambda q: q["until"] <= files.now()),
                "again": None if again is None else {"answer": again.form, "count": len(again.found), "left_out": len(again.kinds) - len(again.found),
                                                     "unreadable": len(again.found) - len(again.profiles)}},
            "own_apps": own_apps(apps, parts or [], profiles) if apps is not None else None}
    out["counts"] = r.check("counts", counts, local=True)

    # Of every app, and of every part that iOS told about.
    for of, where in (("", all_apps), ("_of_parts", told and told["fields"])):
        for name, wanted in (("signer_name", SIGNER_FIELDS), ("signing_certificate", CERTIFICATE_FIELDS), ("code_identity", CODE_FIELDS)):
            if where is None:
                r.skip(name + of)
            else:
                r.check(name + of, lambda limit: any(on_every(where, n) for n in wanted), bool, local=True)
    if told is None or listed is None or out["counts"] is None:
        r.skip("parts_and_permissions")
    else:
        mine, t = out["counts"]["own_apps"], told["told"]
        r.check("parts_and_permissions", lambda limit: r.passed("profiles") and mine["count"] > 0 and mine["with_profile"] == mine["count"] and mine["with_extensions"] > 0 and
                told["inside_their_app"] == told["same_signer"] == t["count"] and
                len({t[k] for k in ("count", "path", "signer", "entitlements", "name", "team")}) == 1, bool, local=True)
    return out


def capabilities(r):
    """What a later installation could rely on. That a field is there is not yet a proof: it has to be reviewed."""
    return {"can_be_reached": r.passed("connect"), "proved_its_identity": r.passed("device_signature"), "tells_version_and_build": r.passed("ios_version"),
            "tells_device_and_start": r.passed("device_identity", "start_identity"), "lists_apps": r.passed("apps"), "tells_parts_by_name": r.passed("parts"),
            "tells_parts_and_permissions": r.passed("parts_and_permissions"), "lists_the_same_profiles_twice": r.passed("profiles", "profiles_again"),
            "tells_signer_name": r.passed("signer_name"), "may_prove_certificate": r.passed("signing_certificate"),
            "may_prove_code": r.passed("code_identity"),
            "may_prove_certificate_of_parts": r.passed("signing_certificate_of_parts"), "may_prove_code_of_parts": r.passed("code_identity_of_parts")}


def revision():
    """(the commit that `materialize.py` was run from, the SHA-256 of this very program)."""
    here, all_ = pathlib.Path(__file__).resolve().parent, hashlib.sha256()
    for f in sorted(here.glob("*.py")):
        all_.update(f.name.encode() + b"\0" + hashlib.sha256(f.read_bytes()).digest())
    said = here / "REVISION"
    said = said.read_text().strip() if said.is_file() else ""
    return said if re.fullmatch("[0-9a-f]{40}", said) else None, all_.hexdigest()


WORDS = {w for c in CHECKS for w in c} | set(STAGES.values()) | {PASS, FAIL, UNAVAILABLE, "here"} | set(ERRORS) | set(EVIDENCES) | set(ANSWERS) | set(KNOWN) | set(KINDS) | {name for _, name in TYPES} | {"other", "missing"}
# Every name in the report, also inside its parts.
KEYS = set("""schema revision program way os build same_start_as_before counts checks capabilities overall totals status count
    check service operation stage evidence error code ms
    can_be_reached proved_its_identity tells_version_and_build tells_device_and_start lists_apps tells_parts_by_name tells_parts_and_permissions
    lists_the_same_profiles_twice tells_signer_name may_prove_certificate may_prove_code may_prove_certificate_of_parts
    may_prove_code_of_parts
    apps app_fields every_kind parts profiles own_apps
    kinds kind other_kinds inside_an_app asked control_was_told not_asked_for inside_their_app same_signer told fields types
    answer entries left_out
    path container group_containers signer entitlements name team groups
    developer_signed known field all unknown_that_could_matter on_every_one on_any on_every_developer_signed on_any_developer_signed
    unreadable repeated expired again
    with_profile signer_is_in_profile signer_is_one_certificate with_extensions extensions_have_same_signer""".split())
SHAPES = {"os": r"[\d.]{3,8}", "build": r"\d{2}[A-Z]\d{1,5}[a-z]?", "revision": "[0-9a-f]{40}", "program": "[0-9a-f]{64}"}


def only_words(value, key=None):
    """The last look before anything is shown or kept: every name and text has to be one of ours."""
    if isinstance(value, dict) and all(isinstance(k, str) and k in KEYS for k in value):
        for k, v in value.items():
            only_words(v, k)
    elif isinstance(value, list):
        for v in value:
            only_words(v)
    elif not (value is None or type(value) in (bool, int) or
              isinstance(value, str) and (re.fullmatch(SHAPES[key], value) if key in SHAPES else value in WORDS)):
        raise Stop("The report had something in it that doesn't belong there. It was not kept.")


def before(path):
    """(the salt, the mark of the start) of the first look."""
    try:
        d = files.loads(files.read(path))
        if text(d["salt"]) and (d["start"] is None or text(d["start"])):
            return d["salt"], d["start"]
    except (ValueError, KeyError, TypeError):
        pass
    return os.urandom(16).hex(), None


def folder():
    """Not the one of Continuum Setup: nothing from here is ever used there."""
    return os.path.join(os.path.dirname(program.folder()), ".continuum-diagnostic")


def main(arguments=None):
    words = sys.argv[1:] if arguments is None else arguments
    command = words[0] if words else "here"
    check_probe()
    if command == "pair":
        raise Stop("This look makes no pairing and takes none in. The one that is there stays. Nothing was changed.")
    if command != "here" or len(words) > 1:
        raise Stop(__doc__.split("\n")[0])
    if os.environ.get("BARISTORE_DEVICE"):
        raise Stop("BARISTORE_DEVICE is set, which leads to another device. Nothing was asked.")
    for name in FOREIGN:
        os.environ.pop(name, None)
    os.umask(0o077)
    home = folder()
    os.makedirs(home, mode=0o700, exist_ok=True)
    os.environ["BARISTORE_HOME"] = os.path.join(home, "tools")
    once, path = os.path.join(home, ONCE), os.path.join(home, REPORT)
    if os.path.lexists(once):
        return again(path)
    program.say("Looking. The iPhone is asked for at most five minutes, and only this once. Keep a-Shell open and in front.")
    (salt, last), r = before(os.path.join(home, KEPT)), Report(program.say)
    commit, digest = revision()
    report = {"schema": 3, "revision": commit, "program": digest, "way": command, "os": None, "build": None, "same_start_as_before": None, "counts": None}
    ours = []                   # Whether this very run is the one look. Another one may begin at the same time.
    try:
        if connect(r, lambda: ours.append(begin(once))):
            report.update(look(r, salt, last))
    finally:
        r.close()
    states = [c["status"] for c in r.checks.values()]
    report.update(checks=[r.checks[n] for n, _, _ in CHECKS], capabilities=capabilities(r),
                  overall=FAIL if FAIL in states else UNAVAILABLE if UNAVAILABLE in states else PASS,
                  totals=[{"status": s, "count": states.count(s)} for s in (PASS, FAIL, UNAVAILABLE)])
    only_words(report)
    if ours:
        files.write(path, json.dumps(report, indent=1).encode())
    for error in sorted({c["error"] for c in r.checks.values()} & set(HELP)):
        program.say(HELP[error])
    if r.stuck:
        program.say("Something still waits for the iPhone. Close a-Shell in the app switcher after you copied the report.")
    if not ours:
        program.say("The iPhone was not contacted, so this doesn't count as the one look. This report is not kept.")
    show(report)


def begin(path):
    """On disk before the iPhone is contacted. Whatever happens after that, there is no second look."""
    try:
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)
        fd = os.open(os.path.dirname(path), os.O_RDONLY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)
    except OSError:
        raise Stop("It could not be written down that the look begins. The iPhone was not asked.") from None


def again(path):
    """Shows what the one look found. The iPhone is not contacted."""
    try:
        report = files.loads(files.read(path) or b"")
    except ValueError:
        raise Stop("The look was started before and did not finish. It is not started again. Send this line.") from None
    only_words(report)
    program.say("The look was made already. The iPhone is not asked again. This is its report.")
    show(report)


def show(report):
    program.say("Copy everything from here to the end and send it:")
    program.say(json.dumps(report, indent=1))
    program.say("Overall: %s. The iPhone was only asked, not changed." % report["overall"])


if __name__ == "__main__":
    try:
        main()
    except (Stop, KeyboardInterrupt, EOFError) as e:
        sys.exit(str(e) or "Stopped.")
    except Exception as e:
        sys.exit("Something went wrong (%s). Send this line." % type(e).__name__)

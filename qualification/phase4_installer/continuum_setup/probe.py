"""python3 -m continuum_setup.probe [here | pair [FILE]]

Runs in a-Shell and looks at the iPhone it is on, without changing it: whether it can be reached, which iOS it has, and whether it tells
enough about apps, extensions and permissions to prove an installation later. No Apple ID, no signing, no upload.

The report has only words from the lists below, numbers, and the iOS version and build. No names, identifiers or keys. It
stays on this device: nothing sends it."""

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

from . import Stop, __main__ as program, apple, files, link, phone

KEPT, REPORT = "probe.json", "continuum-report.json"        # The first one stays private: it can recognize a start.
# Seconds: for one check, for a stopped one to end, for closing, and for everything, both of those included.
EACH, GRACE, CLOSE, ALL = 45, 3, 5, 300
APP, EXTENSION = "User", "PluginKitPlugin"

# What may be sent, byte for byte. One question for each connection.
HELLO = {"Label": "BariStore", "ProtocolVersion": "2", "Request": "RSDCheckin"}
BROWSE = [{"Command": "Browse", "ClientOptions": dict({"ApplicationType": kind}, **more)}
          for kind in (APP, EXTENSION) for more in ({"ReturnAttributes": list(phone.ATTRIBUTES)}, {})]
QUESTIONS = {services.INSTALL: BROWSE, services.MISAGENT: [{"MessageType": "CopyAll", "ProfileType": "Provisioning"}]}

# Settings of BariStore that would lead it elsewhere, or show its log.
FOREIGN = ("BARISTORE_DEVICE", "BARISTORE_ECHO")

# Fields that iOS may add by itself. Any other name is only counted.
SIGNER_FIELDS = ("SignerIdentity", "SignerOrganization")
CERTIFICATE_FIELDS = ("SignerCertificate", "SigningCertificate", "SignerCertificateHash", "SigningCertificateHash", "CertificateHash")
CODE_FIELDS = ("CDHash", "CodeDirectoryHash", "CodeSignatureHash", "UniqueCodeIdentifier")
OTHER_FIELDS = ("Entitlements", "TeamIdentifier", "ProfileValidated", "UPPValidated", "FreeProfileValidated", "SignatureExpirationDate",
                "SignatureVersion", "CodeInfoIdentifier")
KNOWN = SIGNER_FIELDS + CERTIFICATE_FIELDS + CODE_FIELDS + OTHER_FIELDS
EVIDENCE = re.compile("hash|sign|cert|profile|team|code|valid", re.I)

# (check, service, operation)
CHECKS = (("pairing_file", "this_device", "read"), ("loopback", "loopback_vpn", "send_to_itself"),
          ("find_iphone", "remote_pairing", "find"), ("connect", "remote_pairing", "verify_pairing"),
          ("device_signature", "remote_pairing", "verify_device"),
          ("ios_version", "device_info", "read"), ("device_identity", "device_info", "read"), ("start_identity", "device_info", "read"),
          ("apps", "installation_proxy", "list_apps"), ("extensions", "installation_proxy", "list_extensions"),
          ("app_fields", "installation_proxy", "list_apps_with_all_fields"),
          ("extension_fields", "installation_proxy", "list_extensions_with_all_fields"),
          ("profiles", "misagent", "list_profiles"), ("profiles_again", "misagent", "list_profiles"),
          ("counts", "report", "compare"), ("signer_name", "report", "compare"), ("signer_name_developer_signed", "report", "compare"),
          ("signing_certificate", "report", "compare"), ("signing_certificate_developer_signed", "report", "compare"),
          ("code_identity", "report", "compare"), ("code_identity_developer_signed", "report", "compare"),
          ("parts_and_permissions", "report", "compare"))
STAGES = {"this_device": "prepare", "loopback_vpn": "connection", "remote_pairing": "connection", "device_info": "read", "installation_proxy": "read", "misagent": "read",
          "report": "compare"}
PASS, FAIL, UNAVAILABLE = "PASS", "FAIL", "UNAVAILABLE"
HELP = {
    "not_paired": "This iPhone isn't paired with this program, or no longer. Don't pair again by yourself. Send the report.",
    "wrong_device": "What answered did not prove that it is the paired iPhone. Don't run this again. Send the report.",
    "no_loopback_vpn": "Turn Wi-Fi and the loopback VPN on. Then run this once more.",
    "no_answer": "Unlock the iPhone, and check that Developer Mode, Wi-Fi and the loopback VPN are on. Then run this once more.",
    "timeout": "The iPhone took too long. Send the report.",
    "not_offered": "This iOS doesn't offer this, or Developer Mode is off. Send the report.",
    "refused": "The iPhone refused a question. Nothing was changed. Send the report.",
    "connection_lost": "The connection ended early. Keep a-Shell open and in front. Send the report.",
    "blocked": "This program stopped itself from sending something. Don't run it again. Send the report.",
    "unexpected": "Something unplanned happened. Send the report.",
}
ERRORS = tuple(HELP) + ("not_reached",)
EVIDENCES = ("present", "missing", "unsupported", "not_checked")
ANSWERS = ("ApplicationVerificationFailed", "APIInternalError", "APIEndpointError", "InvalidArgument", "Unsupported", "PermissionDenied")


class Blocked(Exception):
    pass


class NotOffered(Exception):
    pass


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
        self.proven, self.limit = bool(record.peer.public_key), limit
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
        return Wire(limit.hold(super().connect(names)), QUESTIONS[names], limit)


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
    for kind, name in ((Blocked, "blocked"), (NotOffered, "not_offered"), (TimeoutError, "timeout"), (session.NotPaired, "not_paired"),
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
        """What `ask` found, or None. An error in one of them does not stop the others. Only one that doesn't end when it is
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
            status, evidence = (PASS, "present") if good else (UNAVAILABLE, "missing")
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


def fields(items, own):
    """How many of them iOS tells each known thing about: of all, and of those that a personal or paid Apple ID signed (`own`:
    their identifiers, only used here). Unknown names are never shown, as an app could have made them up, but counted."""
    signed = [a for a in items if a["CFBundleIdentifier"] in own]
    names = lambda some, join: join(*(set(a) for a in some)) if some else set()
    unknown = lambda some, join: count(names(some, join) - set(KNOWN), EVIDENCE.search)
    return {"count": len(items), "developer_signed": len(signed),
            "known": [{"field": k, "all": count(items, lambda a: k in a), "developer_signed": count(signed, lambda a: k in a)}
                      for k in KNOWN if any(k in a for a in items)],
            "unknown_that_could_matter": {
                "on_every_one": unknown(items, set.intersection), "on_any": unknown(items, set.union),
                "on_every_developer_signed": unknown(signed, set.intersection), "on_any_developer_signed": unknown(signed, set.union)}}


def on_every(f, name, whose):
    """Whether iOS tells this about every one of them, and there is at least one. `whose`: "count" for all of them."""
    total = f[whose]
    return total > 0 and any(k["field"] == name and k["all" if whose == "count" else whose] == total for k in f["known"])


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


def connect(r):
    """Whether there is a connection, in `r.phone`."""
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
        if name == "find_iphone":
            where = found
    r.phone = found
    r.check("device_signature", lambda limit: r.phone.proven, bool, local=True)
    return True


def look(r, salt, last=None):
    """(the parts of the report, the private mark of this start). Changes nothing."""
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
    # Only to see whether it changes with a restart, and stays the same without one.
    start = hashlib.sha256((salt + p["BootSessionUUID"]).encode()).hexdigest() if r.passed("start_identity") else None
    out["same_start_as_before"] = start == last if start and last else None

    apps = r.check("apps", lambda limit: phone.listed(phone_, APP), bool)
    extensions = r.check("extensions", lambda limit: phone.listed(phone_, EXTENSION), bool)
    own = {a["CFBundleIdentifier"] for a in apps or [] if is_own(a)}
    parts = {e["CFBundleIdentifier"] for a in apps or [] if is_own(a) for e in inside(a, extensions or [])}
    some = lambda f: f["count"] > 0
    all_apps = r.check("app_fields", lambda limit: fields(phone.listed(phone_, APP, None), own), some)
    all_extensions = r.check("extension_fields", lambda limit: fields(phone.listed(phone_, EXTENSION, None), parts), some)
    found = r.check("profiles", lambda limit: services.installed_profiles(phone_), bool)
    again = r.check("profiles_again", lambda limit: services.installed_profiles(phone_), lambda more: bool(found) and set(found) == set(more))
    r.close()                   # Nothing more is asked.

    def counts(limit):
        profiles = read_profiles(found or [])
        return {
            "apps": describe(apps) if apps is not None else None, "extensions": describe(extensions) if extensions is not None else None,
            "app_fields": all_apps, "extension_fields": all_extensions,
            "profiles": None if found is None else {
                "count": len(found), "readable": len(profiles), "expired": count(profiles, lambda q: q["until"] <= files.now()),
                "same_twice": None if again is None else len(set(found) & set(again))},
            "own_apps": own_apps(apps, extensions or [], profiles) if apps is not None else None}
    out["counts"] = r.check("counts", counts, local=True)

    for name, wanted in (("signer_name", SIGNER_FIELDS), ("signing_certificate", CERTIFICATE_FIELDS), ("code_identity", CODE_FIELDS)):
        # Of every app and every extension, or at least of every one that a personal or paid Apple ID signed.
        for check, whose in ((name, "count"), (name + "_developer_signed", "developer_signed")):
            if all_apps is None or all_extensions is None:
                r.skip(check)
            else:
                r.check(check, lambda limit: any(on_every(all_apps, n, whose) and on_every(all_extensions, n, whose) for n in wanted), bool, local=True)
    if apps is None or extensions is None or found is None or out["counts"] is None:
        r.skip("parts_and_permissions")
    else:
        mine, every = out["counts"]["own_apps"], out["counts"]["extensions"]
        r.check("parts_and_permissions", lambda limit: mine["count"] > 0 and mine["with_profile"] == mine["count"] and mine["with_extensions"] > 0 and
                len({every[k] for k in ("count", "path", "signer", "entitlements", "name", "team")}) == 1, bool, local=True)
    return out, start


def capabilities(r):
    """What a later installation could rely on. That a field is there is not yet a proof: it has to be reviewed."""
    return {"can_be_reached": r.passed("connect"), "proved_its_identity": r.passed("device_signature"), "tells_version_and_build": r.passed("ios_version"),
            "tells_device_and_start": r.passed("device_identity", "start_identity"), "lists_apps_and_extensions": r.passed("apps", "extensions"),
            "tells_parts_and_permissions": r.passed("parts_and_permissions"), "lists_the_same_profiles_twice": r.passed("profiles", "profiles_again"),
            "tells_signer_name": r.passed("signer_name"), "may_prove_certificate": r.passed("signing_certificate"),
            "may_prove_code": r.passed("code_identity"),
            "may_prove_certificate_developer_signed": r.passed("signing_certificate_developer_signed"),
            "may_prove_code_developer_signed": r.passed("code_identity_developer_signed")}


def revision():
    """(the commit that `materialize.py` was run from, the SHA-256 of this very program)."""
    here, all_ = pathlib.Path(__file__).resolve().parent, hashlib.sha256()
    for f in sorted(here.glob("*.py")):
        all_.update(f.name.encode() + b"\0" + hashlib.sha256(f.read_bytes()).digest())
    said = here / "REVISION"
    said = said.read_text().strip() if said.is_file() else ""
    return said if re.fullmatch("[0-9a-f]{40}", said) else None, all_.hexdigest()


WORDS = {w for c in CHECKS for w in c} | set(STAGES.values()) | {PASS, FAIL, UNAVAILABLE, "here"} | set(ERRORS) | set(EVIDENCES) | set(ANSWERS) | set(KNOWN)
# Every name in the report, also inside its parts.
KEYS = set("""schema revision program way os build same_start_as_before counts checks capabilities overall totals status count
    check service operation stage evidence error code ms
    can_be_reached proved_its_identity tells_version_and_build tells_device_and_start lists_apps_and_extensions tells_parts_and_permissions
    lists_the_same_profiles_twice tells_signer_name may_prove_certificate may_prove_code may_prove_certificate_developer_signed
    may_prove_code_developer_signed
    apps extensions app_fields extension_fields profiles own_apps
    path container group_containers signer entitlements name team groups
    developer_signed known field all unknown_that_could_matter on_every_one on_any on_every_developer_signed on_any_developer_signed
    readable expired same_twice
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


def pair(name):
    if name:
        print("This copies the pairing file, which is a secret key for your iPhone, into this program's own folder. Nothing on the iPhone changes.")
    else:
        print("Pairing is not only a look. It changes something that stays: your iPhone will remember this program until you remove it in "
              "Settings, and this program keeps a secret key for it in its own folder.")
    if not program.yes("Use this pairing file?" if name else "Pair now?"):
        raise Stop("Nothing was changed.")
    if name:
        link.pair_with_file(program.read(name))
        program.say("The pairing file can be read, and was copied. Whether your iPhone accepts it shows in the look.")
    else:
        link.pair(program.say, ashell.ios_version())
    program.say("Next: python3 -m continuum_setup.probe")


def before(path):
    """(the salt, the mark of the start) of the last look."""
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
    if command not in ("here", "pair") or len(words) > (2 if command == "pair" else 1):
        raise Stop(__doc__.split("\n")[0])
    check_probe()
    if os.environ.get("BARISTORE_DEVICE"):
        raise Stop("BARISTORE_DEVICE is set, which leads to another device. Nothing was asked.")
    for name in FOREIGN:
        os.environ.pop(name, None)
    os.umask(0o077)
    home = folder()
    os.makedirs(home, mode=0o700, exist_ok=True)
    os.environ["BARISTORE_HOME"] = os.path.join(home, "tools")
    if command == "pair":
        return pair(words[1] if len(words) == 2 else None)
    program.say("Looking. The iPhone is asked for at most five minutes. Keep a-Shell open and in front.")
    kept = os.path.join(home, KEPT)
    (salt, last), r = before(kept), Report(program.say)
    commit, digest = revision()
    report = {"schema": 2, "revision": commit, "program": digest, "way": command, "os": None, "build": None, "same_start_as_before": None, "counts": None}
    start = None
    try:
        if connect(r):
            told, start = look(r, salt, last)
            report.update(told)
    finally:
        r.close()
    states = [c["status"] for c in r.checks.values()]
    report.update(checks=[r.checks[n] for n, _, _ in CHECKS], capabilities=capabilities(r),
                  overall=FAIL if FAIL in states else UNAVAILABLE if UNAVAILABLE in states else PASS,
                  totals=[{"status": s, "count": states.count(s)} for s in (PASS, FAIL, UNAVAILABLE)])
    only_words(report)
    if start:
        files.write(kept, json.dumps({"salt": salt, "start": start}).encode())
    shown = json.dumps(report, indent=1)
    files.write(os.path.join(home, REPORT), shown.encode())
    for error in sorted({c["error"] for c in r.checks.values()} & set(HELP)):
        program.say(HELP[error])
    if r.stuck:
        program.say("Something still waits for the iPhone. Close a-Shell in the app switcher after you copied the report. Don't run this again.")
    program.say("Copy everything from here to the end and send it:")
    program.say(shown)
    program.say("Overall: %s. The iPhone was only asked, not changed." % report["overall"])


if __name__ == "__main__":
    try:
        main()
    except (Stop, KeyboardInterrupt, EOFError) as e:
        sys.exit(str(e) or "Stopped.")
    except Exception as e:
        sys.exit("Something went wrong (%s). Send this line." % type(e).__name__)

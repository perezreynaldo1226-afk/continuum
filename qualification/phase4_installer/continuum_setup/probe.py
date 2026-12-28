"""python3 -m continuum_setup.probe [here | wifi | pair [FILE]]

Looks at a paired iPhone and changes nothing on it: whether it can be reached, which iOS it has, and whether it tells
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
from baristore.device import services, session

from . import Stop, __main__ as program, apple, files, link, phone

KEPT, REPORT = "probe.json", "continuum-report.json"        # The first one stays private: it can recognize a start.
FIND, EACH, ALL = 90, 45, 300       # Seconds for finding the phone, for one check, and for everything.
APP, EXTENSION = "User", "PluginKitPlugin"

# What may be sent, byte for byte. One question for each connection.
HELLO = {"Label": "BariStore", "ProtocolVersion": "2", "Request": "RSDCheckin"}
BROWSE = [{"Command": "Browse", "ClientOptions": dict({"ApplicationType": kind}, **more)}
          for kind in (APP, EXTENSION) for more in ({"ReturnAttributes": list(phone.ATTRIBUTES)}, {})]
QUESTIONS = {services.INSTALL: BROWSE, services.MISAGENT: [{"MessageType": "CopyAll", "ProfileType": "Provisioning"}]}

# Fields that iOS may add by itself. Any other name is only counted.
SIGNER_FIELDS = ("SignerIdentity", "SignerOrganization")
CERTIFICATE_FIELDS = ("SignerCertificate", "SigningCertificate", "SignerCertificateHash", "SigningCertificateHash", "CertificateHash")
CODE_FIELDS = ("CDHash", "CodeDirectoryHash", "CodeSignatureHash", "UniqueCodeIdentifier")
OTHER_FIELDS = ("Entitlements", "TeamIdentifier", "ProfileValidated", "UPPValidated", "FreeProfileValidated", "SignatureExpirationDate",
                "SignatureVersion", "CodeInfoIdentifier")
KNOWN = SIGNER_FIELDS + CERTIFICATE_FIELDS + CODE_FIELDS + OTHER_FIELDS
EVIDENCE = re.compile("hash|sign|cert|profile|team|code|valid", re.I)

# (check, service, operation)
CHECKS = (("pairing_file", "this_device", "read"), ("find_iphone", "remote_pairing", "find"), ("connect", "remote_pairing", "verify_pairing"),
          ("ios_version", "device_info", "read"), ("device_identity", "device_info", "read"), ("start_identity", "device_info", "read"),
          ("apps", "installation_proxy", "list_apps"), ("extensions", "installation_proxy", "list_extensions"),
          ("app_fields", "installation_proxy", "list_apps_with_all_fields"),
          ("extension_fields", "installation_proxy", "list_extensions_with_all_fields"),
          ("profiles", "misagent", "list_profiles"), ("profiles_again", "misagent", "list_profiles"),
          ("signer_name", "report", "compare"), ("signing_certificate", "report", "compare"), ("code_identity", "report", "compare"),
          ("parts_and_permissions", "report", "compare"))
STAGES = {"this_device": "prepare", "remote_pairing": "connection", "device_info": "read", "installation_proxy": "read", "misagent": "read",
          "report": "compare"}
PASS, FAIL, UNAVAILABLE = "PASS", "FAIL", "UNAVAILABLE"
HELP = {
    "not_paired": "This iPhone isn't paired with this program, or no longer. Don't pair again by yourself. Send the report.",
    "no_loopback_vpn": "Turn the loopback VPN on, and Airplane Mode off. Then run this once more.",
    "no_answer": "Unlock the iPhone, check that Developer Mode and the loopback VPN are on. Then run this once more.",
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


class Wire:
    """A connection to one service. It sends the greeting, then one of that service's questions, and nothing else."""

    def __init__(self, conn, questions):
        self._conn, self._next, self._until = conn, [[frame(HELLO)], [frame(q) for q in questions]], time.monotonic() + EACH

    def write_all(self, data, timeout=EACH):
        if not self._next or bytes(data) not in self._next[0]:
            self._next = []
            raise Blocked()
        self._next.pop(0)
        self._conn.write_all(data)

    def read_exact(self, n, timeout=EACH):
        left = self._until - time.monotonic()
        if left <= 0:
            raise TimeoutError()
        return self._conn.read_exact(n, min(left, timeout))

    def close(self):
        self._conn.close()


class Look(session.Session):
    """A connection to the phone that opens two services, and only to ask."""

    def __init__(self, record, where, identified):
        check_probe()
        super().__init__(record, where, identified)

    def connect(self, names):
        if names not in QUESTIONS:
            raise Blocked()
        if not any(n in self.services for n in names):
            raise NotOffered()
        return Wire(super().connect(names), QUESTIONS[names])


def category(e):
    """(what kind of error, a code). Never its text: it could hold something private."""
    if isinstance(e, phone.Refused):
        return "refused", e.answer if e.answer in ANSWERS else None
    if isinstance(e, services.ServiceError):
        status = re.search(r"\(status (-?\d{1,10})\)$", str(e))
        return "refused", int(status.group(1)) if status else None
    if isinstance(e, OSError) and not isinstance(e, TimeoutError):
        return "connection_lost", e.errno if type(e.errno) is int else None
    for kind, name in ((Blocked, "blocked"), (NotOffered, "not_offered"), (TimeoutError, "timeout"), (session.NotPaired, "not_paired"),
                       (session.NoRoute, "no_loopback_vpn"), (session.OpenError, "no_answer"), (Stop, "no_answer")):
        if isinstance(e, kind):
            return name, None
    return ("connection_lost" if type(e).__name__ == "TcpError" else "unexpected"), None


def bounded(seconds, ask):
    """What `ask` gives, or TimeoutError. It may go on by itself, but what it finds then is not used."""
    out = []

    def work():
        try:
            out.append((True, ask()))
        except BaseException as e:
            out.append((False, e))
    t = threading.Thread(target=work, daemon=True)
    t.start()
    t.join(max(0, seconds))
    if not out:
        raise TimeoutError()
    good, value = out[0]
    if not good:
        raise value
    return value


class Report:
    def __init__(self, tell):
        self.checks, self.tell, self.until = {}, tell, time.monotonic() + ALL

    def check(self, name, ask, enough=lambda found: True, seconds=EACH):
        """What `ask` found, or None. An error in one of them does not stop the others."""
        start, found, error, code = time.monotonic(), None, None, None
        try:
            left = self.until - start
            if left <= 0:
                raise TimeoutError()
            found = bounded(min(seconds, left), ask)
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


def fields(items):
    """What iOS tells about every one of them. An unknown name is never shown: an app could have made it up."""
    common = set.intersection(*(set(a) for a in items)) if items else set()
    return {"on_every_one": len(common), "known": [k for k in KNOWN if k in common],
            "unknown_that_could_matter": count(common - set(KNOWN), EVIDENCE.search)}


def read_profiles(found):
    out = []
    for data in found:
        try:
            out.append(apple.read_profile(data))
        except Exception:
            continue
    return out


def own_apps(apps, extensions, profiles):
    """What Continuum Setup needs, tried on the apps that a personal or paid Apple ID signed."""
    own = [a for a in apps if isinstance(a.get("Entitlements"), dict) and a["Entitlements"].get("get-task-allow") is True]
    names = lambda a: [q for q in profiles if (q["team"] + "." + q["identifier"]) == a["Entitlements"].get("application-identifier")]
    inside = lambda a: [e for e in extensions if text(a.get("Path")) and str(e.get("Path")).startswith(a["Path"] + "/")]
    return {"count": len(own), "with_profile": count(own, names),
            "signer_is_in_profile": count(own, lambda a: any(a.get("SignerIdentity") in q["certificates"].values() for q in names(a))),
            "signer_is_one_certificate": count(own, lambda a: any(list(q["certificates"].values()).count(a.get("SignerIdentity")) == 1 for q in names(a))),
            "with_extensions": count(own, inside),
            "extensions_have_same_signer": count(own, lambda a: inside(a) and all(e.get("SignerIdentity") == a.get("SignerIdentity") for e in inside(a)))}


def connect(r, way, status):
    """The connection, or None. Finding the phone and proving the pairing are two checks."""
    def paired():
        try:
            return link.record() is not None
        except Stop:
            raise session.NotPaired() from None
    if r.check("pairing_file", paired, bool) is None:
        return r.skip(*[n for n, _, _ in CHECKS[1:]])
    got, late = [], []

    def note(record, where, identified):
        if late:
            raise TimeoutError()
        got.append((record, where, identified))
        if way == "here":
            return None
        return Look(record, where, identified)
    # On Wi-Fi more than one phone may answer, so there the pairing is proven while looking.
    found = r.check("find_iphone", lambda: (link.here if way == "here" else link.on_wifi)(status, note) or True, seconds=FIND)
    late.append(True)
    if found is None:
        return r.skip(*[n for n, _, _ in CHECKS[2:]])
    found = r.check("connect", lambda: Look(*got[-1]) if way == "here" else found)
    if found is None:
        r.skip(*[n for n, _, _ in CHECKS[3:]])
    return found


def look(r, session, salt, last=None):
    """(the parts of the report, the private mark of this start). Changes nothing."""
    p, out = session.properties, {"os": None, "build": None}

    def version():
        if re.fullmatch(r"\d{1,2}(\.\d{1,2}){1,2}", str(p.get("OSVersion"))) and re.fullmatch(r"\d{2}[A-Z]\d{1,5}[a-z]?", str(p.get("BuildVersion"))):
            out.update(os=p["OSVersion"], build=p["BuildVersion"])
        return out["build"]
    r.check("ios_version", version, bool)
    r.check("device_identity", lambda: text(p.get("UniqueDeviceID")), bool)
    r.check("start_identity", lambda: text(p.get("BootSessionUUID")), bool)
    # Only to see whether it changes with a restart, and stays the same without one.
    start = hashlib.sha256((salt + p["BootSessionUUID"]).encode()).hexdigest() if r.passed("start_identity") else None
    out["same_start_as_before"] = start == last if start and last else None

    apps = r.check("apps", lambda: phone.listed(session, APP), bool)
    extensions = r.check("extensions", lambda: phone.listed(session, EXTENSION), bool)
    all_apps = r.check("app_fields", lambda: fields(phone.listed(session, APP, None)), lambda f: f["on_every_one"] > 0)
    all_extensions = r.check("extension_fields", lambda: fields(phone.listed(session, EXTENSION, None)), lambda f: f["on_every_one"] > 0)
    found = r.check("profiles", lambda: services.installed_profiles(session), bool)
    again = r.check("profiles_again", lambda: services.installed_profiles(session), lambda more: bool(found) and set(found) == set(more))
    profiles = read_profiles(found or [])
    out["counts"] = {
        "apps": describe(apps) if apps is not None else None, "extensions": describe(extensions) if extensions is not None else None,
        "app_fields": all_apps, "extension_fields": all_extensions,
        "profiles": None if found is None else {"count": len(found), "readable": len(profiles), "expired": count(profiles, lambda q: q["until"] <= files.now()),
                                                "same_twice": None if again is None else len(set(found) & set(again))},
        "own_apps": own_apps(apps, extensions or [], profiles) if apps is not None else None}

    def in_both(names):
        return lambda: any(n in all_apps["known"] and n in all_extensions["known"] for n in names)
    for name, wanted in (("signer_name", SIGNER_FIELDS), ("signing_certificate", CERTIFICATE_FIELDS), ("code_identity", CODE_FIELDS)):
        if all_apps is None or all_extensions is None:
            r.skip(name)
        else:
            r.check(name, in_both(wanted), bool)
    if apps is None or extensions is None or found is None:
        r.skip("parts_and_permissions")
    else:
        own, parts = out["counts"]["own_apps"], out["counts"]["extensions"]
        r.check("parts_and_permissions", lambda: own["count"] > 0 and own["with_profile"] == own["count"] and own["with_extensions"] > 0 and
                len({parts[k] for k in ("count", "path", "signer", "entitlements", "name", "team")}) == 1, bool)
    return out, start


def capabilities(r):
    """What a later installation could rely on. That a field is there is not yet a proof: it has to be reviewed."""
    return {"can_be_reached": r.passed("connect"), "tells_version_and_build": r.passed("ios_version"),
            "tells_device_and_start": r.passed("device_identity", "start_identity"), "lists_apps_and_extensions": r.passed("apps", "extensions"),
            "tells_parts_and_permissions": r.passed("parts_and_permissions"), "lists_the_same_profiles_twice": r.passed("profiles", "profiles_again"),
            "tells_signer_name": r.passed("signer_name"), "may_prove_certificate": r.passed("signing_certificate"),
            "may_prove_code": r.passed("code_identity")}


def revision():
    """(the commit that `materialize.py` was run from, the SHA-256 of this very program)."""
    here, all_ = pathlib.Path(__file__).resolve().parent, hashlib.sha256()
    for f in sorted(here.glob("*.py")):
        all_.update(f.name.encode() + b"\0" + hashlib.sha256(f.read_bytes()).digest())
    said = here / "REVISION"
    said = said.read_text().strip() if said.is_file() else ""
    return said if re.fullmatch("[0-9a-f]{40}", said) else None, all_.hexdigest()


WORDS = {w for c in CHECKS for w in c} | set(STAGES.values()) | {PASS, FAIL, UNAVAILABLE, "here", "wifi"} | set(ERRORS) | set(EVIDENCES) | set(ANSWERS) | set(KNOWN)
SHAPES = {"os": r"[\d.]{3,8}", "build": r"\d{2}[A-Z]\d{1,5}[a-z]?", "revision": "[0-9a-f]{40}", "program": "[0-9a-f]{64}"}


def only_words(value, key=None):
    """The last look before anything is shown or kept: every text has to be one of ours."""
    if isinstance(value, dict):
        for k, v in value.items():
            only_words(v, k)
    elif isinstance(value, list):
        for v in value:
            only_words(v)
    elif not (value is None or type(value) in (bool, int) or
              isinstance(value, str) and (re.fullmatch(SHAPES[key], value) if key in SHAPES else value in WORDS)):
        raise Stop("The report had something in it that doesn't belong there. It was not kept.")


def pair(name):
    print("Pairing is not only a look: your iPhone will remember this device until you remove it in Settings, and this program keeps a secret "
          "key for it in its folder.")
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


def main(arguments=None):
    words = sys.argv[1:] if arguments is None else arguments
    command = words[0] if words else "here" if ashell.is_ashell() else "wifi"
    if command not in ("here", "wifi", "pair") or len(words) > (2 if command == "pair" else 1):
        raise Stop(__doc__.split("\n")[0])
    check_probe()
    os.umask(0o077)
    home = program.folder()
    os.makedirs(home, mode=0o700, exist_ok=True)
    os.environ["BARISTORE_HOME"] = os.path.join(home, "tools")
    if command == "pair":
        return pair(words[1] if len(words) == 2 else None)
    program.say("Looking. This takes up to five minutes. Keep a-Shell open and in front.")
    kept = os.path.join(home, KEPT)
    (salt, last), r = before(kept), Report(program.say)
    commit, digest = revision()
    report = {"schema": 2, "revision": commit, "program": digest, "way": command, "os": None, "build": None, "same_start_as_before": None, "counts": None}
    found, start = connect(r, command, lambda *_: None), None
    if found is not None:
        try:
            told, start = look(r, found, salt, last)
            report.update(told)
        finally:
            try:
                bounded(5, found.close)
            except Exception:
                pass            # Everything was read already.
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

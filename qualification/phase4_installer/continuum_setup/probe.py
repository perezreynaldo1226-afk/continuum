"""python3 -m continuum_setup.probe [here | wifi | pair [FILE]]

Looks at a paired iPhone and changes nothing on it: which iOS it has, and whether it tells enough about apps, extensions
and permissions to prove an installation later. No Apple ID, no signing, no upload.

The report has only yes, no and numbers. No names, identifiers or keys."""

import hashlib
import json
import os
import re
import sys

from baristore import ashell
from baristore.device import services, session

from . import Stop, __main__ as program, apple, files, link, phone

REPORT = "probe.json"
EVIDENCE = re.compile("hash|sign|cert|profile|team|code|valid", re.I)
READS = ({"Request": "RSDCheckin"}, {"Command": "Browse"}, {"MessageType": "CopyAll"})


def check_probe():
    from . import PROBE
    if not PROBE:
        raise Stop("This is a test build. It can't look at an iPhone yet.")


class Look(session.Session):
    """A connection that lets only these questions through, whoever asks."""

    def __init__(self, record, where, identified):
        check_probe()
        super().__init__(record, where, identified)


class Guard:
    """Around ServiceConn.send, for as long as the program looks."""

    def __enter__(self):
        self.kept = kept = services.ServiceConn.send

        def send(conn, value):
            if not any(all(value.get(k) == v for k, v in question.items()) for question in READS):
                raise Stop("This is not a question. Nothing was sent.")
            kept(conn, value)
        services.ServiceConn.send = send

    def __exit__(self, *_):
        services.ServiceConn.send = self.kept


def count(items, good):
    return sum(1 for i in items if good(i))


def describe(items):
    """How many of them iOS tells each thing about."""
    text = lambda key: lambda a: isinstance(a.get(key), str) and a[key] != ""
    entitled = lambda key: lambda a: isinstance(a.get("Entitlements"), dict) and key in a["Entitlements"]
    return {"count": len(items), "path": count(items, text("Path")), "container": count(items, text("Container")),
            "groupContainers": count(items, lambda a: isinstance(a.get("GroupContainers"), dict)), "signer": count(items, text("SignerIdentity")),
            "entitlements": count(items, lambda a: isinstance(a.get("Entitlements"), dict)), "name": count(items, entitled("application-identifier")),
            "team": count(items, entitled("com.apple.developer.team-identifier")), "groups": count(items, entitled(apple.GROUPS))}


def hints(items):
    """Names of what iOS adds to every one of them by itself, that could tell who signed it or which code it is."""
    common = set.intersection(*(set(a) for a in items)) if items else set()
    return {"everyOneHas": len(common), "couldProve": sorted(k for k in common if EVIDENCE.search(k) and not k.startswith(("CF", "UI", "NS", "LS", "DT")))}


def look(session, salt, last=None):
    """The report. Changes nothing. `last`: an earlier one, from before a restart."""
    p = session.properties
    said = lambda key: isinstance(p.get(key), str) and p[key] != ""
    out = {"schema": 1, "os": p.get("OSVersion") if said("OSVersion") else None, "build": p.get("BuildVersion") if said("BuildVersion") else None,
           "tellsDevice": said("UniqueDeviceID"), "tellsStart": said("BootSessionUUID"), "salt": salt}
    # Only to see whether it changes with a restart, and stays the same without one.
    out["start"] = hashlib.sha256((salt + p["BootSessionUUID"]).encode()).hexdigest() if said("BootSessionUUID") else None
    out["sameStartAsBefore"] = out["start"] == last["start"] if last and last.get("salt") == salt else None

    def part(name, ask):
        try:
            out[name] = ask()
        except Exception as e:
            out[name] = {"failed": type(e).__name__}        # No text: it could hold something private.
    apps, extensions, profiles = [], [], []
    part("apps", lambda: describe(apps.extend(phone.listed(session, "User")) or apps))
    part("extensions", lambda: describe(extensions.extend(phone.listed(session, "PluginKitPlugin")) or extensions))

    part("allAboutApps", lambda: hints(phone.listed(session, "User", None)))
    part("allAboutExtensions", lambda: hints(phone.listed(session, "PluginKitPlugin", None)))

    def permissions():
        found = services.installed_profiles(session)
        for data in found:
            try:
                profiles.append(apple.read_profile(data))
            except Exception:
                continue
        again = {hashlib.sha256(d).hexdigest() for d in services.installed_profiles(session)}
        return {"count": len(found), "readable": len(profiles), "expired": count(profiles, lambda q: q["until"] <= files.now()),
                "sameBytesTwice": all(q["digest"] in again for q in profiles)}
    part("profiles", permissions)
    # What Continuum Setup needs, tried on the apps that a personal or paid Apple ID signed.
    own = [a for a in apps if isinstance(a.get("Entitlements"), dict) and a["Entitlements"].get("get-task-allow") is True]
    names = lambda a: [q for q in profiles if (q["team"] + "." + q["identifier"]) == a["Entitlements"].get("application-identifier")]
    inside = lambda a: [e for e in extensions if a.get("Path") and str(e.get("Path")).startswith(str(a["Path"]) + "/")]
    out["ownApps"] = {
        "count": len(own), "withProfile": count(own, names),
        "signerIsInProfile": count(own, lambda a: any(a.get("SignerIdentity") in q["certificates"].values() for q in names(a))),
        "signerIsOneCertificate": count(own, lambda a: any(list(q["certificates"].values()).count(a.get("SignerIdentity")) == 1 for q in names(a))),
        "withExtensions": count(own, inside),
        "extensionsHaveSameSigner": count(own, lambda a: inside(a) and all(e.get("SignerIdentity") == a.get("SignerIdentity") for e in inside(a)))}
    return out


def pair(name):
    print("Pairing is not only a look: your iPhone will remember this device until you remove it in Settings, and this program keeps a secret "
          "key for it in its folder.")
    if not program.yes("Pair now?"):
        raise Stop("Nothing was changed.")
    if name:
        link.pair_with_file(program.read(name))
    else:
        link.pair(program.say, ashell.ios_version())
    program.say("Paired. Next: python3 -m continuum_setup.probe")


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
    path = os.path.join(home, REPORT)
    known = files.read(path)
    try:
        last = files.loads(known) if known else None
        salt = last["salt"] if last else os.urandom(16).hex()
    except (ValueError, KeyError, TypeError):
        last, salt = None, os.urandom(16).hex()
    with Guard():
        found = (link.here if command == "here" else link.on_wifi)(program.status, Look)
        try:
            report = look(found, salt, last)
        finally:
            found.close()
    report["way"] = command
    files.write(path, json.dumps(report).encode())
    program.say(json.dumps({k: v for k, v in report.items() if k not in ("salt", "start")}, indent=1))
    program.say("Nothing on the iPhone was changed. Restart it once and run this again, then send both reports.")


if __name__ == "__main__":
    try:
        main()
    except (Stop, KeyboardInterrupt, EOFError) as e:
        sys.exit(str(e) or "Stopped. Nothing was changed.")
    except Exception as e:
        sys.exit("Something went wrong (%s). Nothing was changed." % type(e).__name__)

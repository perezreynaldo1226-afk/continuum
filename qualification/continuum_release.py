"""python3 continuum_release.py keys | release IPA --sequence N [--role PATH=ROLE ...] [--out FOLDER]

The owner's release keys and the two signed files Continuum Setup checks before it installs (continuum_setup/trust.py):
keys.json, the publisher keys signed by the root key, and release.json, one package signed by a publisher key. The private
keys stay in ~/.continuum-release (CONTINUUM_RELEASE_HOME), mode 600, and are never printed. Nothing here signs an app,
talks to Apple or changes an iPhone. Needs the cryptography package.

keys     Once: a root key and a publisher key, kept as they are when they're there, and keys.json. Prints the line for
         trust.ROOT_KEYS: the root key's public half, the only part of it that goes anywhere.
release  release.json for one unsigned package: its size and SHA-256, its parts from its own Info.plist files, the
         pinned source commits (baseline.json), and the roles of its extensions (--role PlugIns/X.appex=widget)."""

import argparse
import base64
import datetime
import hashlib
import json
import os
import pathlib
import plistlib
import sys
import zipfile

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import ed25519

HOME = pathlib.Path(os.environ.get("CONTINUUM_RELEASE_HOME", pathlib.Path.home() / ".continuum-release"))
HERE = pathlib.Path(__file__).resolve().parent
KEYS_CONTEXT = b"Continuum publisher keys v1\n"          # As trust.py.
RELEASE_CONTEXT = b"Continuum release manifest v1\n"
ROLES = ("host", "launchApp", "liveProcess", "share", "widget")
APPLE_EPOCH = 978307200                                  # Swift's dates count from 2001.
ROOT_ID, PUBLISHER_ID, CHANNEL = "root-1", "publisher-1", "beta"
YEAR = 365 * 24 * 3600


class Stop(Exception):
    pass


def now():
    return datetime.datetime.now(datetime.timezone.utc).timestamp()


def swift(t):
    return t - APPLE_EPOCH


def key(name):
    """The private key `name`, made once."""
    path = HOME / ("%s.key" % name)
    if path.exists():
        return ed25519.Ed25519PrivateKey.from_private_bytes(path.read_bytes())
    os.umask(0o077)
    HOME.mkdir(mode=0o700, parents=True, exist_ok=True)
    k = ed25519.Ed25519PrivateKey.generate()
    raw = k.private_bytes(serialization.Encoding.Raw, serialization.PrivateFormat.Raw, serialization.NoEncryption())
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "wb") as f:
        f.write(raw)
    return k


def public(k):
    return k.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)


def signed(payload, context, k, key_id):
    data = json.dumps(payload, sort_keys=True, separators=(",", ":")).encode()
    return json.dumps({"keyID": key_id, "payload": base64.b64encode(data).decode(),
                       "signature": base64.b64encode(k.sign(context + data)).decode()}, indent=1).encode()


def keys(out):
    root, publisher = key("root"), key("publisher")
    t = now()
    listed = {"schema": 1, "epoch": 1, "releaseFloor": 0, "expiresAt": swift(t + YEAR),
              "keys": [{"id": PUBLISHER_ID, "publicKey": base64.b64encode(public(publisher)).decode(), "channels": [CHANNEL],
                        "validFrom": swift(t - 24 * 3600), "validUntil": swift(t + YEAR)}]}
    (out / "keys.json").write_bytes(signed(listed, KEYS_CONTEXT, root, ROOT_ID))
    return 'ROOT_KEYS = {"%s": base64.b64decode("%s")}' % (ROOT_ID, base64.b64encode(public(root)).decode())


def parts(ipa):
    """{path inside the app: Info.plist} of the app and each extension; never a framework."""
    with zipfile.ZipFile(ipa) as z:
        names = z.namelist()
        apps = sorted({n.split("/")[1] for n in names if n.startswith("Payload/") and n.split("/")[1].endswith(".app")})
        if len(apps) != 1:
            raise Stop("The package has %d apps; one is needed." % len(apps))
        top = "Payload/%s/" % apps[0]
        found = {}
        for n in names:
            if n.startswith(top) and n.endswith("/Info.plist"):
                inside = n[len(top):-len("/Info.plist")] if n != top + "Info.plist" else ""
                if inside == "" or (inside.count("/") == 1 and inside.split("/")[0] in ("PlugIns", "Extensions") and inside.endswith(".appex")):
                    found[inside] = plistlib.loads(z.read(n))
        return found


def release(ipa, sequence, roles, out):
    publisher = key("publisher")
    found = parts(ipa)
    main = found[""]
    unknown = sorted(set(found) - {""} - set(roles))
    if unknown:
        raise Stop("These parts have no role: %s. Give each one: --role %s=widget" % (", ".join(unknown), unknown[0]))
    bundles = [{"role": "host", "path": "", "identifier": main["CFBundleIdentifier"]}] + [
        {"role": roles[p], "path": p, "identifier": found[p]["CFBundleIdentifier"]} for p in sorted(set(found) - {""})]
    if any(b["role"] not in ROLES for b in bundles) or len({b["role"] for b in bundles}) != len(bundles):
        raise Stop("Each role is one of %s, once." % ", ".join(ROLES))
    data = pathlib.Path(ipa).read_bytes()
    base = json.loads((HERE / "baseline.json").read_text())["repositories"]
    m = {"schema": 1, "sequence": sequence, "channel": CHANNEL, "variant": "primary",
         "version": main["CFBundleShortVersionString"], "build": main["CFBundleVersion"], "minimumOS": main["MinimumOSVersion"],
         "artifact": {"size": len(data), "sha256": hashlib.sha256(data).hexdigest()},
         "sources": {r["repo"]: r["commit"] for r in base}, "bundles": bundles, "expiresAt": swift(now() + 90 * 24 * 3600)}
    (out / "release.json").write_bytes(signed(m, RELEASE_CONTEXT, publisher, PUBLISHER_ID))
    return m


def main(arguments=None):
    p = argparse.ArgumentParser(prog="continuum_release.py", description=__doc__.split("\n")[0])
    p.add_argument("command", choices=("keys", "release"))
    p.add_argument("ipa", nargs="?")
    p.add_argument("--sequence", type=int)
    p.add_argument("--role", action="append", default=[])
    p.add_argument("--out", default=".")
    a = p.parse_args(arguments)
    out = pathlib.Path(a.out)
    out.mkdir(parents=True, exist_ok=True)
    if a.command == "keys":
        print("keys.json is in %s. For continuum_setup/trust.py:\n%s" % (out, keys(out)))
        return
    if not a.ipa or not a.sequence or a.sequence < 1:
        raise Stop("release needs the package and --sequence 1 or more.")
    roles = dict(r.split("=", 1) for r in a.role)
    m = release(a.ipa, a.sequence, roles, out)
    print("release.json is in %s: Continuum %s (%s), %d bytes, %s, %d parts." % (
        out, m["version"], m["build"], m["artifact"]["size"], m["artifact"]["sha256"][:12], len(m["bundles"])))


if __name__ == "__main__":
    try:
        main()
    except Stop as e:
        sys.exit(str(e))

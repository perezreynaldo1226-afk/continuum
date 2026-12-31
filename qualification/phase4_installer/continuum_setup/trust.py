"""Whether a release may be installed. The same as phase4/UpdateKeys.swift and
UpdateRelease.swift: an offline root key signs the list of release keys, and
one of those signs the release."""

import hashlib
import re

from . import Stop, files

KEYS_CONTEXT = b"Continuum publisher keys v1\n"
RELEASE_CONTEXT = b"Continuum release manifest v1\n"
# The public halves of the owner's root keys. None exist yet, so nothing can be installed.
ROOT_KEYS = {"root-1": bytes.fromhex("b77c3888b342c57955bc3285fbbff813e87d77e19b376a4a4164c23bc1d6d8d3")}
CHANNEL = "beta"
ROLES = ("host", "launchApp", "liveProcess", "share", "widget")
MAX_PACKAGE = 1024 * 1024 * 1024


class Refused(Stop):
    pass


def refuse(what):
    raise Refused("This copy of Continuum can't be trusted (%s). Nothing was installed." % what)


def integer(value):
    return isinstance(value, int) and not isinstance(value, bool)


def text(value):
    return isinstance(value, str) and value != ""


def is_identifier(value):
    return isinstance(value, str) and len(value) <= 155 and re.fullmatch(r"[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+", value) is not None


def numbers(value):
    if not isinstance(value, str) or re.fullmatch(r"[0-9]{1,4}(\.[0-9]{1,4}){0,2}", value) is None:
        return None
    parts = [int(p) for p in value.split(".")]
    return tuple(parts + [0] * (3 - len(parts)))


def open_signed(data, most, context, key, valid):
    """The payload of a signed file. `valid(public key, signature, message)`."""
    if len(data) > most:
        refuse("too large")
    try:
        outer = files.loads(data)
        payload, signature, name = files.b64(outer["payload"]), files.b64(outer["signature"]), outer["keyID"]
    except (ValueError, KeyError, TypeError):
        refuse("damaged")
    public = key(name) if isinstance(name, str) else None
    if public is None:
        refuse("unknown key")
    if len(public) != 32 or not valid(public, signature, context + payload):
        refuse("wrong signature")
    try:
        inner = files.loads(payload)
    except ValueError:
        refuse("damaged")
    if not isinstance(inner, dict) or not integer(inner.get("schema")) or inner["schema"] != 1:
        refuse("unknown format")
    return payload, inner


class Keys:
    def __init__(self, listed, digest, data):
        self.epoch, self.floor, self.expires = listed["epoch"], listed["releaseFloor"], files.from_swift(listed["expiresAt"])
        self.keys = {}
        for k in listed["keys"]:
            self.keys[k["id"]] = (files.b64(k["publicKey"]), set(k["channels"]), files.from_swift(k["validFrom"]), files.from_swift(k["validUntil"]))
        if len(self.keys) != len(listed["keys"]) or len({k[0] for k in self.keys.values()}) != len(self.keys):
            raise ValueError("repeated key")
        # As the ledger keeps it.
        self.accepted = {"epoch": self.epoch, "digest": digest, "releaseFloor": self.floor, "file": data,
                         "publishers": sorted(hashlib.sha256(k[0]).hexdigest() for k in self.keys.values())}


def verify_keys(data, earlier, now, valid, roots=None):
    roots = ROOT_KEYS if roots is None else roots
    payload, listed = open_signed(data, 32 * 1024, KEYS_CONTEXT, roots.get, valid)
    try:
        keys = Keys(listed, hashlib.sha256(payload).hexdigest(), data)
        good = integer(keys.epoch) and keys.epoch > 0 and integer(keys.floor) and keys.floor >= 0 and len(keys.keys) <= 8 and all(
            text(i) and len(k[0]) == 32 and k[1] and all(isinstance(c, str) for c in k[1]) and k[2] < k[3] and k[0] not in roots.values()
            for i, k in keys.keys.items())
    except (ValueError, KeyError, TypeError):
        good = False
    if not good:
        refuse("damaged key list")
    if keys.expires <= now:
        refuse("old key list")
    if earlier and (keys.epoch < earlier["epoch"] or (keys.epoch == earlier["epoch"] and keys.accepted["digest"] != earlier["digest"])):
        refuse("older key list")
    return keys


class Release:
    def __init__(self, manifest, digest, publisher, data):
        self.manifest, self.data = manifest, data
        self.accepted = {"sequence": manifest["sequence"], "digest": digest, "publisher": publisher}
        self.bundles = sorted(manifest["bundles"], key=lambda b: b["role"])
        self.host = next(b for b in self.bundles if b["role"] == "host")

    def suffix(self, bundle):
        return bundle["identifier"][len(self.host["identifier"]):]


def _hex(value, count):
    return isinstance(value, str) and re.fullmatch("[0-9a-f]{%d}" % count, value) is not None


def _is_valid(m):
    if not (integer(m["sequence"]) and m["sequence"] > 0 and numbers(m["version"]) and numbers(m["build"]) and numbers(m["minimumOS"])):
        return False
    if not (integer(m["artifact"]["size"]) and 0 < m["artifact"]["size"] <= MAX_PACKAGE and _hex(m["artifact"]["sha256"], 64)):
        return False
    if not (isinstance(m["sources"], dict) and m["sources"] and all(_hex(v, 40) for v in m["sources"].values())):
        return False
    bundles = m["bundles"]
    if any(len({b[k].lower() for b in bundles}) != len(bundles) for k in ("role", "path", "identifier")):
        return False
    host = [b for b in bundles if b["role"] == "host"]
    if len(host) != 1 or host[0]["path"] != "" or any(b["role"] not in ROLES or not is_identifier(b["identifier"]) for b in bundles):
        return False
    for b in bundles:
        if b["role"] != "host" and not (b["identifier"].startswith(host[0]["identifier"] + ".") and
                                        re.fullmatch(r"(PlugIns|Extensions)/[^/\\:\x00-\x1f\x7f]+\.appex", b["path"])):
            return False
    # The other kind is a second copy, which this doesn't install.
    return m["variant"] == "primary" and any(b["role"] == "liveProcess" for b in bundles)


def verify_release(data, keys, now, os_version, valid, channel=CHANNEL):
    used = {}

    def key(name):
        found = keys.keys.get(name)
        if found is None:
            return None
        if channel not in found[1] or not found[2] <= now < found[3]:
            refuse("key not valid now")
        used["publisher"] = hashlib.sha256(found[0]).hexdigest()
        return found[0]
    if keys.expires <= now:
        refuse("old key list")
    payload, m = open_signed(data, 256 * 1024, RELEASE_CONTEXT, key, valid)
    try:
        good, expires = _is_valid(m), files.from_swift(m["expiresAt"])
    except (ValueError, KeyError, TypeError, AttributeError):
        good = False
    if not good:
        refuse("damaged release")
    if m["channel"] != channel or expires <= now or m["sequence"] < keys.floor:
        refuse("old release")
    current = numbers(os_version)
    if current is None or current < numbers(m["minimumOS"]):
        raise Refused("This version of Continuum needs iOS %s or newer." % m["minimumOS"])
    return Release(m, hashlib.sha256(payload).hexdigest(), used["publisher"], data)


def digest(path):
    """(size, SHA-256) of a file."""
    h, size = hashlib.sha256(), 0
    with open(path, "rb") as f:
        while piece := f.read(1 << 20):
            h.update(piece)
            size += len(piece)
    return size, h.hexdigest()


def check_package(path, release):
    wanted = release.manifest["artifact"]
    try:
        found = digest(path)
    except OSError:
        refuse("the download can't be read")
    if found != (wanted["size"], wanted["sha256"]):
        refuse("the download is not the signed one")

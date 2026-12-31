"""An Apple account and an iPhone that exist only here. Everything above BariStore's network calls is the real code."""

import base64
import datetime
import hashlib
import json
import os
import plistlib
import struct
import tempfile
import time
import types

import helpers      # BariStore's own: a program that does nothing, and its scratch folders.
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ed25519
from cryptography.x509.oid import NameOID

import continuum_setup
from baristore import http, state
from baristore.apple import portal
from baristore.device import services, session
from baristore.pairing import identity
from baristore import der
from baristore.sign import bundle, codesign
from continuum_setup import apple, files, phone, setup, trust

continuum_setup.LIVE = True         # For the pretend world only: every way out of it is replaced below.
BUILD = "24C100"
setup.REPAIR_IS_DESIGNED, setup.SIGNER_CAN_BE_PROVEN, setup.QUALIFIED = True, True, frozenset({("27.2", BUILD)})
BASE, TEAM, UDID = "com.example.continuum", "TEAM123456", "00008130-000A1B2C3D4E001E"
PARTS = {"host": ("", ""), "launchApp": ("PlugIns/LaunchApp.appex", ".LaunchApp"), "liveProcess": ("PlugIns/LiveProcess.appex", ".LiveProcess"),
         "share": ("PlugIns/Share.appex", ".Share")}
ISSUER = x509.load_der_x509_certificate(__import__("pkgutil").get_data("baristore", "certs/AppleWWDRCAG3.cer")).subject
DAY = 86400


class Lost(Exception):
    pass


class Clock:
    """Real time, that can be moved."""
    shift = 0


files.now = lambda: time.time() + Clock.shift

# Release files, as the owner would make them.

ROOT, RELEASE = ed25519.Ed25519PrivateKey.generate(), ed25519.Ed25519PrivateKey.generate()
raw = lambda key: key.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)
ROOTS = {"root": raw(ROOT)}


def signed(value, name, key, context):
    payload = value if isinstance(value, bytes) else json.dumps(value).encode()
    b64 = lambda b: base64.b64encode(b).decode()
    return json.dumps({"keyID": name, "payload": b64(payload), "signature": b64(key.sign(context + payload))}).encode()


def key_list(epoch=1, until=30, floor=0, **key):
    now = files.to_swift(files.now())
    k = dict({"id": "release", "publicKey": base64.b64encode(raw(RELEASE)).decode(), "channels": ["beta"], "validFrom": now - DAY,
              "validUntil": now + 30 * DAY}, **key)
    return signed({"schema": 1, "epoch": epoch, "expiresAt": now + until * DAY, "releaseFloor": floor, "keys": [k]}, "root", ROOT, trust.KEYS_CONTEXT)


def manifest(path, **changes):
    size, digest = trust.digest(path)
    return dict({"schema": 1, "channel": "beta", "sequence": 5, "version": "1.0", "build": "5", "variant": "primary", "minimumOS": "17.0",
                 "expiresAt": files.to_swift(files.now()) + 30 * DAY, "sources": {"continuum": "a" * 40}, "artifact": {"size": size, "sha256": digest},
                 "bundles": [{"role": r, "path": p, "identifier": BASE + s} for r, (p, s) in PARTS.items()]}, **changes)


def release(value):
    return signed(value, "release", RELEASE, trust.RELEASE_CONTEXT)


KEYCHAIN = [".com.kdt.livecontainer.shared", ".com.kdt.livecontainer.shared.1"]


def program(identifier, keychain, kept={}):
    """One as Xcode leaves it: it says which keychain groups it uses."""
    if not keychain:
        return helpers.macho(0x4000)
    if identifier not in kept:
        leaf = issue(helpers_key().public_key())
        who = codesign.Identity(leaf, [], helpers_key(), "AAAAAAAAAA", "x")
        target = codesign.Target(identifier, {"keychain-access-groups": ["AAAAAAAAAA" + g for g in KEYCHAIN]}, None, None)
        kept[identifier] = codesign._sign_in_memory(helpers.macho(0x4000), target, who)
    return kept[identifier]


def fat_program(*slices):
    out, body = struct.pack(">II", 0xCAFEBABE, len(slices)), b""
    for s in slices:
        body += bytes(-len(body) % 0x4000)
        out += struct.pack(">5I", *struct.unpack_from("<2I", s, 4), 0x4000 + len(body), len(s), 14)
        body += s
    return out.ljust(0x4000, b"\0") + body


def make_package(path, parts=PARTS, store=True, version="1.0", build="5", keychain=("host", "liveProcess"), more=(), fat=(), tasks=None):
    root, inside = "Payload/Continuum.app", list(more)

    def part(folder, name, identifier, kind):
        info = {"CFBundleIdentifier": identifier, "CFBundleExecutable": name, "CFBundlePackageType": kind, "CFBundleShortVersionString": version,
                "CFBundleVersion": build, "MinimumOSVersion": "17.0"}
        if kind == "APPL" and tasks is not None:
            info["BGTaskSchedulerPermittedIdentifiers"] = tasks
        inside.append((folder + "/Info.plist", plistlib.dumps(info), 0o644))
        code = program(identifier, name in keychain)
        if name in fat:
            code = fat_program(code, code[:8] + b"\x02" + code[9:])      # arm64e, too.
        inside.append((folder + "/" + name, code, 0o755))
    for role, (at, suffix) in parts.items():
        part(root + ("/" + at if at else ""), role, BASE + suffix, "APPL" if role == "host" else "XPC!")
    if store:
        part(root + "/Frameworks/SideStoreApp.framework", "SideStoreApp", "com.SideStore.SideStore", "FMWK")
    helpers.make_ipa(path, inside)


class NotWritten(portal.PortalError):
    """The connection failed before anything was written to it."""


class Account(portal.Portal):
    """Apple. `faults`: {endpoint: what happens instead}, "lost" does the work and says nothing."""
    ENDPOINTS = {"listTeams", "listDevices", "addDevice", "listAllDevelopmentCerts", "submitDevelopmentCSR", "listAppIds", "addAppId", "updateAppId",
                 "listApplicationGroups", "addApplicationGroup", "assignApplicationGroupToAppId", "downloadTeamProvisioningProfile",
                 "revokeDevelopmentCert"}         # Only where a test sets `revocable`.

    def __init__(self, team=TEAM):
        self.account = None
        self.gs = types.SimpleNamespace(http=apple.Client(fresh=True))
        self.team, self.free = team, True
        self.calls, self.faults = [], {}
        self.certs, self.devices, self.apps, self.groups, self.features = [], [], {}, {}, {}
        self.revocable = False
        self.days = 7

    def count(self, endpoint):
        return self.calls.count(endpoint)

    def call(self, endpoint, team=None, body=None, watch=False):
        assert endpoint in self.ENDPOINTS, "never asked for: " + endpoint
        assert team in (None, self.team), "another team"
        self.calls.append(endpoint)
        fault, written = self.faults.pop(endpoint, None), self.gs.http.written
        if not isinstance(fault, NotWritten):
            written[endpoint] = written.get(endpoint, 0) + 1
        if fault not in (None, "lost"):
            raise fault
        answer = getattr(self, endpoint)(body or {})
        if fault == "lost":
            raise portal.PortalError("no answer") from http.HttpError("it did not answer in time")
        return answer

    def listTeams(self, _):
        kind = "Xcode Free Provisioning Program" if self.free else "Apple Developer Program"
        return {"teams": [{"teamId": self.team, "name": "Someone", "type": "Individual", "memberships": [{"name": kind}]}]}

    def listDevices(self, _):
        return {"devices": [{"deviceNumber": d} for d in self.devices]}

    def addDevice(self, body):
        assert body["deviceNumber"] not in self.devices
        self.devices.append(body["deviceNumber"])
        return {}

    def listAllDevelopmentCerts(self, _):
        return {"certificates": [{"certContent": c, "machineId": m, "serialNumber": "%X" % x509.load_der_x509_certificate(c).serial_number}
                                 for c, m in self.certs]}

    def revokeDevelopmentCert(self, body):
        assert self.revocable, "revoked without a test that allows it"
        found = [n for n, (c, _) in enumerate(self.certs) if "%X" % x509.load_der_x509_certificate(c).serial_number == body["serialNumber"]]
        assert len(found) == 1 and set(body) == {"serialNumber"}
        del self.certs[found[0]]
        return {}

    def submitDevelopmentCSR(self, body):
        if len(self.certs) >= 2:
            raise portal.PortalError("full", portal.CERTS_FULL)
        self.certs.append((issue(x509.load_pem_x509_csr(body["csrContent"].encode()).public_key()), body["machineId"]))
        return {}

    def listAppIds(self, _):
        return {"appIds": [{"appIdId": "id-" + i, "identifier": i, "name": "x", "features": dict(self.features.get(i, {}))} for i in self.apps]}

    def addAppId(self, body):
        assert body["identifier"] not in self.apps, "asked twice"
        if self.free and len(self.apps) >= portal.FREE_APP_IDS:
            raise portal.PortalError("full", 37)
        self.apps[body["identifier"]] = set()
        return {"appId": {"appIdId": "id-" + body["identifier"], "identifier": body["identifier"], "name": "x", "features": {}}}

    def updateAppId(self, body):
        i = body["appIdId"][3:]
        self.features.setdefault(i, {}).update({k: v for k, v in body.items() if k != "appIdId"})
        return {}

    def listApplicationGroups(self, _):
        return {"applicationGroupList": [{"identifier": g, "applicationGroup": i} for g, i in self.groups.items()]}

    def addApplicationGroup(self, body):
        assert body["identifier"] not in self.groups
        self.groups[body["identifier"]] = "group-%d" % len(self.groups)
        return {}

    def assignApplicationGroupToAppId(self, body):
        # A list since BariStore 1.7.4 (as AltSign sends it): the App ID gets these groups, in place of those it had.
        assert isinstance(body["applicationGroups"], list)
        self.apps[body["appIdId"][3:]] = {g for g, i in self.groups.items() if i in body["applicationGroups"]}
        return {}

    def downloadTeamProvisioningProfile(self, body):
        i = body["appIdId"][3:]
        return {"provisioningProfile": {"encodedProfile": profile(self.team, i, [c for c, _ in self.certs], self.devices, sorted(self.apps[i]), self.days)}}


def issue(public, days=365, called="Test", serial=None):
    now = datetime.datetime.fromtimestamp(files.now(), datetime.timezone.utc)
    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "Apple Development: " + called)])
    signer = helpers_key()
    return x509.CertificateBuilder().subject_name(name).issuer_name(ISSUER).public_key(public).serial_number(x509.random_serial_number() if serial is None else serial).not_valid_before(
        now - datetime.timedelta(days=1)).not_valid_after(now + datetime.timedelta(days=days)).sign(signer, hashes.SHA256()).public_bytes(
        serialization.Encoding.DER)


def helpers_key(kept=[]):
    from cryptography.hazmat.primitives.asymmetric import rsa
    if not kept:
        kept.append(rsa.generate_private_key(65537, 2048))
    return kept[0]


def profile(team, identifier, certs, devices, groups, days):
    until = datetime.datetime.fromtimestamp(files.now() + days * DAY, datetime.timezone.utc).replace(tzinfo=None, microsecond=0)
    entitlements = {"application-identifier": team + "." + identifier, "com.apple.developer.team-identifier": team, "get-task-allow": True,
                    "keychain-access-groups": [team + ".*"], apple.GROUPS: list(groups)}
    return b"\x30signed" + plistlib.dumps({"TeamIdentifier": [team], "DeveloperCertificates": certs, "ProvisionedDevices": list(devices),
                                           "ExpirationDate": until, "Entitlements": entitlements}) + b"end"


def cdhash(code):
    """As iOS would: of the last slice, if there are more."""
    if code[:4] == b"\xca\xfe\xba\xbe":
        count = int.from_bytes(code[4:8], "big")
        at, size = (int.from_bytes(code[8 + (count - 1) * 20 + n:][:4], "big") for n in (8, 12))
        code = code[at:at + size]
    return hashlib.sha256(helpers.blob_at(code, codesign.SLOT_CODEDIRECTORY)).hexdigest()[:40]


class iPhone:
    """`faults`: {"upload" | "damage" | "open" | "lost" | "never" | "refuse": True}, each used once."""

    def __init__(self):
        self.boots, self.udid, self.os, self.build = 1, UDID, "27.2", BUILD
        self.extensions, self.sent, self.code = [], [], {}
        self.apps, self.profiles, self.files, self.installs, self.faults = {}, [], {}, 0, {}
        self.paths = 0
        self.staged = None
        self.wire, self.answers = [], {}        # {service: what it says instead}

    def properties(self):
        return {"BootSessionUUID": "boot-%d" % self.boots, "OSVersion": self.os, "BuildVersion": self.build, "UniqueDeviceID": self.udid,
                "ProductType": "iPhone16,2"}

    def restart(self):
        self.boots += 1

    def take(self, data):
        """A permission. "deaf": it never arrives. "mute": it does, and nobody hears of it."""
        self.sent.append(hashlib.sha256(data).hexdigest())
        if not self.fault("deaf"):
            self.profiles.append(data)
            if not self.fault("mute"):
                return
        raise services.ServiceError("the connection closed")

    def fault(self, name):
        return self.faults.pop(name, False)

    def add(self, path):
        ipa = bundle.Ipa(path)
        main = ipa.main_app()
        self.paths += 1
        at = "/private/%d/Continuum.app" % self.paths
        self.extensions = [e for e in self.extensions if not e["CFBundleIdentifier"].startswith(main.id)]
        with bundle.archive(path) as reader:
            for b in ipa.bundles():
                if b.kind == bundle.FRAMEWORK:
                    continue
                e = ipa.signed_entitlements(b.dir + "/" + b.executable, reader)
                leaf = plistlib.loads(ipa.files[b.dir + "/embedded.mobileprovision"].data[7:-3])["DeveloperCertificates"][-1]
                app = dict(b.info, CFBundleIdentifier=b.id, Entitlements=e, Path=at + b.dir[len(main.dir):], Container="/data/" + b.id,
                           SignerIdentity=der.name_value(der.cert_info(leaf).subject, "2.5.4.3"), GroupContainers={g: "/shared" for g in e.get(apple.GROUPS, [])})
                code = reader.read(b.dir + "/" + b.executable)
                self.code[b.id] = {"certificate": hashlib.sha256(leaf).hexdigest(), "cdhash": cdhash(code)}
                if b.dir == main.dir:
                    self.apps[b.id] = app
                else:
                    self.extensions.append(app)
        self.profiles += [ipa.files[b.dir + "/embedded.mobileprovision"].data for b in ipa.bundles() if b.kind != bundle.FRAMEWORK]


class Afc:
    def __init__(self, device, root):
        self.device, self.root = device, root

    def _path(self, path):
        return self.root + path

    def close(self):
        pass

    def mkdir(self, path):
        pass

    def read_dir(self, path):
        start = self._path(path) + "/"
        return sorted({p[len(start):].split("/")[0] for p in self.device.files if p.startswith(start)})

    def remove(self, path):
        del self.device.files[self._path(path)]

    def write_file(self, path, f, total, progress=lambda done, total: None, at=None):
        if path.startswith(services.STAGING) and self.device.fault("upload"):
            self.device.files[self._path(path)] = f.read(100)
            raise services.ServiceError("the connection closed")
        data = f.read()
        assert len(data) == total
        if path.startswith(services.STAGING) and self.device.fault("damage"):
            data = data[:-1] + b"?"
        self.device.files[self._path(path)] = data
        progress(total, total)

    def read_file(self, path, limit, at=0):
        return self.device.files[self._path(path)][at:at + limit]


class Conn:
    def __init__(self, device):
        self.device, self.answer = device, None

    def close(self):
        pass

    def send(self, request):
        d = self.device
        if request["Command"] == "Browse":
            kind = request["ClientOptions"]["ApplicationType"]
            self.answer = {"Status": "Complete", "CurrentList": {"User": list(d.apps.values()), "PluginKitPlugin": d.extensions}[kind]}
            self.answers = list(d.answers.get("Browse", []))     # What a test has the iPhone say instead, one answer after another.
            return
        if request["Command"] == "Lookup":
            o = request["ClientOptions"]
            assert o["ApplicationType"] == "Any" and set(o) == {"ApplicationType", "BundleIDs", "ReturnAttributes"}
            found = {a["CFBundleIdentifier"]: a for a in list(d.apps.values()) + d.extensions}
            self.answer = {"Status": "Complete", "LookupResult": {i: {k: v for k, v in a.items() if k in o["ReturnAttributes"]}
                                                                  for i, a in found.items() if i in o["BundleIDs"]}}
            return
        assert request["Command"] == "Install" and request["ClientOptions"] == {"PackageType": "Developer"}
        d.installs += 1
        if d.fault("never"):
            raise OSError("the connection closed")
        if d.fault("refuse"):
            self.answer = {"Error": "ApplicationVerificationFailed"}
            return
        path = os.path.join(helpers.scratch(), "on-phone.ipa")
        with open(path, "wb") as f:
            f.write(d.files[request["PackagePath"]])
        d.add(path)
        self.answer = {"Status": "Complete"}

    def recv(self, timeout=60):
        if getattr(self, "answers", None):
            return self.answers.pop(0)
        if "CurrentList" not in self.answer and "LookupResult" not in self.answer and self.device.fault("lost"):
            raise OSError("the connection closed")
        return self.answer

    def request(self, question):
        assert question == {"MessageType": "CopyAll", "ProfileType": "Provisioning"}
        return self.device.answers.get("CopyAll", {"Status": 0, "Payload": list(self.device.profiles)})


class Bytes:
    """A service of the phone, down to the bytes, for the look."""

    def __init__(self, device, name):
        self.device, self.name, self.out = device, name, b""
        device.wire.append((name, None))

    def write_all(self, data, timeout):
        d, q = self.device, plistlib.loads(data[4:])
        d.wire.append((self.name, q))
        if q.get("Request") == "RSDCheckin":
            answers = [{"Request": "RSDCheckin"}, {"Request": "StartService"}]
        elif q.get("Command") == "Browse":
            kind, wanted = q["ClientOptions"]["ApplicationType"], q["ClientOptions"].get("ReturnAttributes")
            found = {"User": list(d.apps.values()), "PluginKitPlugin": d.extensions}[kind]
            found = [{k: v for k, v in a.items() if wanted is None or k in wanted} for a in found]
            answers = [{"Status": "BrowsingApplications", "CurrentList": found}, {"Status": "Complete"}]
        elif q.get("Command") == "Lookup":
            options = q["ClientOptions"]
            assert options["ApplicationType"] == "Any"
            found = {a["CFBundleIdentifier"]: dict(a, ApplicationType=t) for t, some in (("User", d.apps.values()), ("PluginKitPlugin", d.extensions)) for a in some}
            found["com.apple.stocks.widget"] = {"ApplicationType": "PluginKitPlugin", "Path": "/Stocks.app/PlugIns/w.appex"}
            wanted, names = options.get("ReturnAttributes"), options.get("BundleIDs")
            answers = [{"Status": "Complete", "LookupResult": {i: {k: v for k, v in a.items() if wanted is None or k in wanted}
                                                               for i, a in found.items() if names is None or i in names}}]
        else:
            assert q == {"MessageType": "CopyAll", "ProfileType": "Provisioning"}
            answers = [{"Status": 0, "Payload": d.profiles}]
        for a in answers if "Request" in q else d.answers.get(q.get("Command"), d.answers.get(self.name, answers)):
            body = plistlib.dumps(a)
            self.out += struct.pack(">I", len(body)) + body

    def read_exact(self, n, timeout):
        if len(self.out) < n:
            raise TimeoutError()
        data, self.out = self.out[:n], self.out[n:]
        return data

    def close(self):
        pass


class Session:
    def __init__(self, device, where, identified=False):
        self.device, self.udid, self.properties = where, where.udid, where.properties()
        self.services = {n: n for names in (services.INSTALL, services.MISAGENT, services.AFC, services.HOUSE_ARREST) for n in names}

    def connect(self, names):
        return Bytes(self.device, names[0])

    def close(self):
        pass


def open_conn(s, names):
    left = s.device.faults.get("open")
    if left:                            # The n-th from now on.
        s.device.faults["open"] = left - 1
        if left == 1:
            raise services.ServiceError("no answer")
    return Conn(s.device)


session.Session = Session
REAL_OPEN, REAL_PROFILES = services.ServiceConn.open, services.installed_profiles
services.installed_profiles = lambda s: list(s.device.profiles) + [b"someone else's"]
services.install_profile = lambda s, data: s.device.take(data)
REAL_IDENTITIES = phone.code_identities
phone.code_identities = lambda s: dict(s.device.code)       # What no iPhone is known to tell.
services.Afc.open = lambda s: Afc(s.device, "")
services.app_container = lambda s, host, documents: Afc(s.device, "/" + host)
services.ServiceConn.open = open_conn


class World:
    def __init__(self):
        Clock.shift = 0
        self.home = tempfile.mkdtemp(prefix="continuum-")
        os.environ["BARISTORE_HOME"] = os.path.join(self.home, "tools")
        self.package = os.path.join(self.home, "Continuum.ipa")
        make_package(self.package)
        self.service, self.device = Account(), iPhone()
        self.account, self.manifest, self.keys = apple.Account(self.service), release(manifest(self.package)), key_list()
        self.record = identity.PairingRecord(identity.HostIdentity.generate(), identity.Peer(udid=UDID))
        self.setup = None
        self.start()

    def start(self):
        """As if the program was opened again."""
        if self.setup:
            self.setup.close()
        self.setup = setup.Setup(self.home, valid, roots=ROOTS)
        return self.setup

    @property
    def phone(self):
        return phone.Phone(self.record, self.device, True)

    @property
    def team(self):
        return self.account.team(lambda teams: teams[0])

    def plan(self, kind=setup.INSTALL, **more):
        return self.setup.plan(kind, setup.PHONE, self.keys, self.manifest, self.account, self.team, self.phone, **more)

    def begin(self, kind=setup.INSTALL, **more):
        attempt, asked = self.plan(kind, **more)
        self.setup.begin(attempt, [code for code, _ in asked])
        return [code for code, _ in asked]

    def run(self):
        """What the user is told, or the installed app."""
        self.start()
        try:
            return self.setup.run(self.account, self.team, self.phone, self.package)
        except continuum_setup.Stop as e:
            return "stop: " + str(e)

    def installed(self):
        self.begin()
        self.run()
        self.device.restart()
        host = self.run()
        self.setup.opened(True, self.phone)
        return host


def valid(public, signature, message):
    try:
        ed25519.Ed25519PublicKey.from_public_bytes(public).verify(signature, message)
        return True
    except Exception:
        return False

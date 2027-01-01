"""The phone, through a pairing that proves it is the right one. BariStore's
session and services do the talking."""

import hashlib
import io

from baristore.device import services, session

from . import Stop, apple, check_live, files, trust

MARKER = "ContinuumInstallation"
PREFIX = "continuum-setup-"


class NotAsked(Stop):
    """The phone was certainly not asked to install."""


def marker(release, team, group, identifiers, certificate):
    """Goes into the app's signed Info.plist. A later repair takes it as a hint, and compares all of it with what iOS says."""
    return {"schema": 1, "sequence": release["sequence"], "digest": release["digest"], "team": team, "group": group,
            "bundles": dict(identifiers), "certificate": certificate}


def allowed(app, team):
    """What iOS says that this app or extension may do, if it says so in full."""
    e = app.get("Entitlements")
    if not isinstance(e, dict) or e.get("application-identifier") != "%s.%s" % (team, app["CFBundleIdentifier"]) or \
            e.get("com.apple.developer.team-identifier") != team or not isinstance(e.get(apple.GROUPS), list):
        raise ValueError("not certain")
    return e


def code_identities(session):
    """{identifier: {"certificate": SHA-256 of the signer's, "cdhash": of the code}} as iOS itself checked them.

    No way to ask an iPhone for this is known. SignerIdentity is only a name, that every certificate of the same person has.
    So nothing is known here, and no copy counts as proven, until probe.py finds a way and it is reviewed."""
    return {}


class Copy:
    """A copy of Continuum. Its marker says what to look for. Each part, its team, signer, storage and permissions have to
    be what iOS itself says about them."""

    def __init__(self, app, reading):
        m = app.get(MARKER)
        self.host, self.path = app["CFBundleIdentifier"], app.get("Path") or ""
        try:
            self.team, self.group, self.bundles, self.certificate = m["team"], m["group"], dict(m["bundles"]), m["certificate"]
            self.sequence, self.digest = m["sequence"], m["digest"]
            good = (m["schema"] == 1 and trust.integer(self.sequence) and all(isinstance(v, str) and v for v in (
                self.team, self.group, self.certificate, self.digest)) and self.bundles["host"] == self.host and
                "liveProcess" in self.bundles and set(self.bundles) <= set(trust.ROLES) and
                all(trust.is_identifier(i) and (r == "host" or i.startswith(self.host + ".")) for r, i in self.bundles.items()))
            self.signer, code = app["SignerIdentity"], reading.code
            inside = [e for e in reading.extensions if self.path and str(e.get("Path")).startswith(self.path + "/")]
            parts = {e["CFBundleIdentifier"]: e for e in [app] + inside}
            # A first installation on an iPhone that lists no extension at all (iOS 27.3.1 lists none, however asked): the main app
            # alone, whose signature iOS checked at the installation seals its extensions; each of them still needs its profile below.
            unseen = self.weaker(reading, code, parts) and not inside and \
                not any(e.get("CFBundleIdentifier") in self.bundles.values() for e in reading.extensions)
            good = good and isinstance(self.signer, str) and self.signer != "" and len(parts) == len(inside) + 1 and \
                (set(parts) == set(self.bundles.values()) or unseen and set(parts) == {self.host}) and \
                all(p.get("SignerIdentity") == self.signer for p in parts.values()) and \
                (all(code[i]["certificate"] == self.certificate for i in parts) if not self.weaker(reading, code, parts) else True) and \
                bool(app["Container"]) and self.group in app["GroupContainers"]
            self.code = {} if self.weaker(reading, code, parts) else {r: code[i]["cdhash"] for r, i in self.bundles.items()} if good else {}
            self.entitlements = {r: allowed(parts[i], self.team) for r, i in self.bundles.items() if i in parts} if good else {}
            # No other app has this storage.
            good = good and all(self.group in e[apple.GROUPS] for e in self.entitlements.values()) and \
                set(reading.groups()[self.group]) == set(parts)
        except (KeyError, TypeError, ValueError):
            good = False
        if not good:
            raise ValueError("not a readable copy")
        known = [p for p in reading.profiles if p["team"] == self.team and self.certificate in p["certificates"] and
                 apple.has(p["devices"], reading.udid)]
        # Until when it opens: as long as every part has a profile.
        self.until = min(max([p["until"] for p in known if p["identifier"].lower() == i.lower()] or [0]) for i in self.bundles.values())
        # For a part iOS doesn't list: what its latest profile here allows.
        latest = {i: max((p for p in known if p["identifier"].lower() == i.lower()), key=lambda p: p["until"], default=None)
                  for i in self.bundles.values()}
        self.allowed_before = {r: latest[i]["entitlements"] for r, i in self.bundles.items() if latest[i] is not None}

    @staticmethod
    def weaker(reading, code, parts):
        """Only for setup.FIRST_INSTALL_EVIDENCE or RENEWAL_EVIDENCE, which set it on the reading: iOS said nothing of any part's code."""
        return getattr(reading, "evidence_only", False) is True and not any(i in code for i in parts)

    def same_identity(self, other):
        return (self.team, self.host, self.group, self.bundles) == (other["team"], other["bundles"]["host"], other["group"], other["bundles"])


def model_name(value):
    """"iPhone16,2", as the phone says it: Apple's kind of name only, nothing of the owner's. Else ""."""
    return value if isinstance(value, str) and value.isascii() and value.replace(",", "").isalnum() and len(value) <= 32 else ""


class Reading:
    """One whole look at the phone."""

    def __init__(self, udid, boot, os, build, apps, extensions, profiles, code):
        self.udid, self.boot, self.os, self.build = udid, boot, os, build
        self.apps, self.extensions, self.profiles, self.code = apps, extensions, profiles, code
        self.model = ""         # "iPhone16,2", as the phone says it: Apple's model name, nothing of the owner's.

    def has_profile(self, digest):
        return any(p["digest"] == digest for p in self.profiles)

    def app(self, identifier):
        return next((a for a in self.apps + self.extensions if a["CFBundleIdentifier"].lower() == identifier.lower()), None)

    def copies(self):
        """(the readable copies, the identifiers of those that are Continuum but can't be read)"""
        found, unclear = [], []
        for a in self.apps:
            if MARKER in a:
                try:
                    found.append(Copy(a, self))
                except ValueError:
                    unclear.append(a["CFBundleIdentifier"])
        return found, unclear

    def groups(self):
        """{app group: the apps and extensions that use it}"""
        out = {}
        for a in self.apps + self.extensions:
            e = a.get("Entitlements")
            for g in (e.get(apple.GROUPS) or []) if isinstance(e, dict) else []:
                out.setdefault(g, []).append(a["CFBundleIdentifier"])
        return out

    def signed_by_user(self):
        """The apps that count towards the three a free Apple ID may have on a phone."""
        return [a["CFBundleIdentifier"] for a in self.apps if isinstance(a.get("Entitlements"), dict) and
                a["Entitlements"].get("get-task-allow") is True]


ATTRIBUTES = ("CFBundleIdentifier", "Path", "Container", "GroupContainers", "SignerIdentity", "Entitlements", MARKER)


class Refused(Stop):
    """iOS answered with an error. `answer` is what it said."""

    def __init__(self, answer):
        super().__init__("The iPhone didn't list its apps. Nothing was changed.")
        self.answer = answer


def listed(session, kind, attributes=ATTRIBUTES):
    """The apps or extensions, as iOS describes them. Extensions are asked for by the name MobileInstallation has for them.
    Not proven on an iPhone: if it gives nothing, no copy counts as certain. Without `attributes` iOS gives all it has."""
    s = services.ServiceConn.open(session, services.INSTALL)
    try:
        s.send({"Command": "Browse", "ClientOptions": dict({"ApplicationType": kind}, **({"ReturnAttributes": list(attributes)} if attributes else {}))})
        out = []
        while True:
            reply = s.recv()
            if "Error" in reply:
                raise Refused(reply["Error"])
            out += [a for a in reply.get("CurrentList") or [] if isinstance(a, dict) and isinstance(a.get("CFBundleIdentifier"), str)]
            if reply.get("Status") == "Complete":
                return out
    finally:
        s.close()


class Phone:
    def __init__(self, record, where, identified):
        check_live()
        self.record, self.session = record, session.Session(record, where, identified)

    def close(self):
        self.session.close()

    def read(self):
        p = self.session.properties
        said = [p.get(k) for k in ("UniqueDeviceID", "BootSessionUUID", "OSVersion", "BuildVersion")]
        if not all(isinstance(v, str) and v for v in said):
            raise Stop("The phone doesn't say which start or iOS version this is, so an installation could not be checked afterwards.")
        apps, extensions = listed(self.session, "User"), listed(self.session, "PluginKitPlugin")
        profiles = []
        for data in services.installed_profiles(self.session):
            try:
                profiles.append(apple.read_profile(data))
            except Exception:       # Someone else's broken profile is no profile of ours.
                continue
        reading = Reading(*said, apps, extensions, profiles, code_identities(self.session))
        reading.model = model_name(p.get("ProductType"))
        return reading

    @staticmethod
    def remote(name):
        return "%s/%s%s.ipa" % (services.STAGING, PREFIX, name)

    def remove(self, names):
        """Takes away uploads that no installation can use any more. Only these: others may belong to someone else."""
        afc = services.Afc.open(self.session)
        try:
            there = afc.read_dir(services.STAGING)
            for name in names:
                if self.remote(name).rsplit("/", 1)[1] in there:
                    afc.remove(self.remote(name))
        finally:
            afc.close()

    def staged(self, names):
        """Those of `names` whose upload is still on the iPhone."""
        afc = services.Afc.open(self.session)
        try:
            there = afc.read_dir(services.STAGING)
        finally:
            afc.close()
        return [n for n in names if self.remote(n).rsplit("/", 1)[1] in there]

    def upload(self, path, name, checked, status):
        """Sends the package, and reads it back. `checked`: what trust.digest gave for the one that was checked.
        Can be done again at any time, under another name: nothing uses the file yet."""
        remote = self.remote(name)
        size, digest = checked
        afc = services.Afc.open(self.session)
        try:
            try:
                afc.mkdir(services.STAGING)
            except services.ServiceError:
                pass                # It is there already.
            with open(path, "rb") as f:
                afc.write_file(remote, f, size, lambda done, total: status("Sending", done * 100 // max(total, 1)))
            h, at = hashlib.sha256(), 0
            while piece := afc.read_file(remote, 8 << 20, at):
                h.update(piece)
                at += len(piece)
                status("Checking", at * 100 // max(size, 1))
        finally:
            afc.close()
        if (at, h.hexdigest()) != (size, digest):
            raise Stop("The phone received something else than what was sent. Nothing was installed. Try again.")
        return remote

    def install(self, remote, before):
        """Asks once. `before` runs right before the request leaves; whatever is raised after that proves nothing.
        Returns True or False as iOS answers, which has to be checked too."""
        try:
            s = services.ServiceConn.open(self.session, services.INSTALL)
        except Exception as e:
            raise NotAsked("The phone didn't answer. Nothing was installed. Try again.") from e
        try:
            before()
            s.send({"Command": "Install", "ClientOptions": {"PackageType": "Developer"}, "PackagePath": remote})
            while True:
                reply = s.recv(timeout=300)
                if "Error" in reply:
                    return False
                if reply.get("Status") == "Complete":
                    return True
        finally:
            s.close()

    def add_profile(self, data):
        """Lets an app that is signed already open for longer. Written down by the caller first: its answer can get lost."""
        services.install_profile(self.session, data)

    # Continuum takes the pairing in by itself, checks it, and keeps the old one if it is not good. So it only gets a new file
    # in its own Documents, where the user chooses it. None of its own files are touched.

    def give_pairing(self, host, names, new):
        """The name of a file that has it. `names`: those tried before. `new()`: another one. Nothing is ever written over."""
        xml = self.record.remote_only_xml()
        afc = services.app_container(self.session, host, True)
        try:
            there = afc.read_dir("/Documents")
            for name in names:
                if name in there and afc.read_file("/Documents/" + name, len(xml) + 1) == xml:
                    return name
            name = new()
            if name in there:
                raise Stop("A file with the name of the pairing file is there already. Nothing was changed. Run: continuum continue")
            afc.write_file("/Documents/" + name, io.BytesIO(xml), len(xml))
            if afc.read_file("/Documents/" + name, len(xml) + 1) != xml:
                raise Stop("The pairing file didn't arrive as it was sent. Run: continuum continue")
            return name
        finally:
            afc.close()

    def take_back_pairing(self, host, names):
        """Removes what was written, or the part of it that arrived. The names of files that have something else, and stay."""
        xml, other = self.record.remote_only_xml(), []
        afc = services.app_container(self.session, host, True)
        try:
            there = afc.read_dir("/Documents")
            for name in names:
                if name in there:
                    if xml.startswith(afc.read_file("/Documents/" + name, len(xml) + 1)):
                        afc.remove("/Documents/" + name)
                    else:
                        other.append(name)
        finally:
            afc.close()
        return other

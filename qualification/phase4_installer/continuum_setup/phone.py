"""The phone, through a pairing that proves it is the right one. BariStore's
session and services do the talking."""

import hashlib
import io
import plistlib

from baristore.device import services, session

from . import Stop, apple, check_live, files, trust

MARKER = "ContinuumInstallation"
PREFIX = "continuum-setup-"
INSIDE = "/Documents/SideStore/Documents/"
PREFERENCES = "/Documents/SideStore/Library/Preferences/com.SideStore.SideStore.plist"


class NotAsked(Stop):
    """The phone was certainly not asked to install."""


def marker(release, team, group, identifiers, certificate):
    """Goes into the app's signed Info.plist: what a later repair has to keep."""
    return {"schema": 1, "sequence": release["sequence"], "digest": release["digest"], "team": team, "group": group,
            "bundles": dict(identifiers), "certificate": certificate}


class Copy:
    """A copy of Continuum whose whole identity could be read from the phone."""

    def __init__(self, app, profiles):
        m = app.get(MARKER)
        entitlements = app.get("Entitlements")
        self.host, self.path = app["CFBundleIdentifier"], app.get("Path") or ""
        try:
            self.team, self.group, self.bundles, self.certificate = m["team"], m["group"], dict(m["bundles"]), m["certificate"]
            self.sequence, self.digest = m["sequence"], m["digest"]
            # What the app says has to be what iOS knows about it.
            good = (m["schema"] == 1 and trust.integer(self.sequence) and all(isinstance(v, str) and v for v in (
                self.team, self.group, self.certificate, self.digest)) and self.bundles["host"] == self.host and
                "liveProcess" in self.bundles and set(self.bundles) <= set(trust.ROLES) and
                all(trust.is_identifier(i) and (r == "host" or i.startswith(self.host + ".")) for r, i in self.bundles.items()) and
                entitlements["application-identifier"] == self.team + "." + self.host and
                self.group in entitlements[apple.GROUPS])
        except (KeyError, TypeError, ValueError):
            good = False
        if not good:
            raise ValueError("not a readable copy")
        known = [p for p in profiles if p["team"] == self.team and self.certificate in p["certificates"]]
        # Until when it opens: as long as every part has a profile.
        self.until = min(max([p["until"] for p in known if p["identifier"].lower() == i.lower()] or [0]) for i in self.bundles.values())

    def same_identity(self, other):
        return (self.team, self.host, self.group, self.bundles) == (other["team"], other["bundles"]["host"], other["group"], other["bundles"])


class Reading:
    """One whole look at the phone."""

    def __init__(self, taken, udid, boot, os, apps, profiles):
        self.taken, self.udid, self.boot, self.os, self.apps, self.profiles = taken, udid, boot, os, apps, profiles

    def app(self, identifier):
        return next((a for a in self.apps if a["CFBundleIdentifier"].lower() == identifier.lower()), None)

    def copies(self):
        """(the readable copies, the identifiers of those that are Continuum but can't be read)"""
        found, unclear = [], []
        for a in self.apps:
            if MARKER in a:
                try:
                    found.append(Copy(a, self.profiles))
                except ValueError:
                    unclear.append(a["CFBundleIdentifier"])
        return found, unclear

    def groups(self):
        """{app group: the apps that use it}"""
        out = {}
        for a in self.apps:
            e = a.get("Entitlements")
            for g in (e.get(apple.GROUPS) or []) if isinstance(e, dict) else []:
                out.setdefault(g, []).append(a["CFBundleIdentifier"])
        return out

    def signed_by_user(self):
        """The apps that count towards the three a free Apple ID may have on a phone."""
        return [a["CFBundleIdentifier"] for a in self.apps if isinstance(a.get("Entitlements"), dict) and
                a["Entitlements"].get("get-task-allow") is True]


class Phone:
    def __init__(self, record, where, identified):
        check_live()
        self.record, self.session = record, session.Session(record, where, identified)

    def close(self):
        self.session.close()

    def read(self):
        taken, p = files.now(), self.session.properties
        boot, os, udid = p.get("BootSessionUUID"), p.get("OSVersion"), self.session.udid
        if not all(isinstance(v, str) and v for v in (boot, os, udid)):
            raise Stop("The phone doesn't say which start or iOS version this is, so an installation could not be checked afterwards.")
        apps = [a for a in services.installed_apps(self.session, MARKER, "Entitlements") if isinstance(a.get("CFBundleIdentifier"), str)]
        profiles = []
        for data in services.installed_profiles(self.session):
            try:
                profiles.append(apple.read_profile(data))
            except Exception:       # Someone else's broken profile is no profile of ours.
                continue
        return Reading(taken, udid, boot, os, apps, profiles)

    def upload(self, path, name, status):
        """Sends the package, and reads it back. Can be done again at any time: nothing uses the file yet."""
        remote = "%s/%s%s.ipa" % (services.STAGING, PREFIX, name)
        size, digest = trust.digest(path)
        afc = services.Afc.open(self.session)
        try:
            try:
                afc.mkdir(services.STAGING)
            except services.ServiceError:
                pass                # It is there already.
            for old in afc.read_dir(services.STAGING):
                if old.startswith(PREFIX):
                    afc.remove(services.STAGING + "/" + old)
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
        """Lets an app that is signed already open for longer. Doing it twice changes nothing more."""
        services.install_profile(self.session, data)

    def give_pairing(self, host):
        """So that Continuum can renew itself without this program."""
        xml = self.record.remote_only_xml()
        afc = services.app_container(self.session, host, False)
        try:
            folder, name = PREFERENCES.rsplit("/", 1)
            for path in (INSIDE.rstrip("/"), folder):
                at = ""
                for part in path.strip("/").split("/"):
                    at += "/" + part
                    try:
                        afc.mkdir(at)
                    except services.ServiceError:
                        pass        # It is there already.
            settings = {}
            if name in afc.read_dir(folder):
                try:
                    settings = plistlib.loads(afc.read_file(PREFERENCES, 1 << 20))
                    if not isinstance(settings, dict):
                        raise ValueError("not settings")
                except Exception as e:
                    raise Stop("Continuum's settings can't be read, so they were left alone. Choose the pairing file in Continuum instead.") from e
            for file in ("ALTPairingFile.mobiledevicepairing", "PairingFile_RemoteRP.plist"):
                afc.write_file(INSIDE + file, io.BytesIO(xml), len(xml))
            settings.update(isPairingReset=False, activePairingProtocol="rppairing")
            data = plistlib.dumps(settings, fmt=plistlib.FMT_BINARY)
            afc.write_file(PREFERENCES, io.BytesIO(data), len(data))
        finally:
            afc.close()

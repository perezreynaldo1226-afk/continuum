"""The way from nothing, or from a copy that no longer opens, to Continuum.

Every step looks again before it changes something, and can be repeated after
an interruption. Only the request to install is never sent twice."""

import base64
import hashlib
import os
import types
import uuid

from . import Stop, files, journal as j, ledger as l, package, phone as p, trust, verify

# Off until it is decided how Continuum's own record of requests and this one can never both ask. A first installation has
# no other record to share with.
REPAIR_IS_DESIGNED = False
# Off until phone.code_identities can ask an iPhone: what can't be proven afterwards is not started, with or without a computer.
SIGNER_CAN_BE_PROVEN = False
# Off until the owner allows, for a first installation only (no copy of Continuum on the iPhone before), what iOS does say in
# place of each part's signer and code: Setup's own marker with the certificate it signed with, the same signer on every part,
# the release's digest, the app group, and the very profiles of this attempt listed by iOS (#77: listed_and_same). Repairs,
# renewals and an iPhone that has a copy keep SIGNER_CAN_BE_PROVEN.
FIRST_INSTALL_EVIDENCE = False
# Off until the owner allows (2026-12-31), for a renewal only, which adds new profiles and never re-signs or installs the app: the
# same evidence for the copy that is there. Repairs and updates keep SIGNER_CAN_BE_PROVEN and REPAIR_IS_DESIGNED.
RENEWAL_EVIDENCE = False
# Off until reviewed and qualified (owner approved the design 2026-12-31, #82): an update, a strictly newer release over the copy
# that is there, on the same evidence, with nothing asked of Apple but profiles: no certificate, device, group or App ID.
UPDATE_EVIDENCE = True
# (iOS version, build) on which installing without a computer was tried from start to end. No other one is accepted.
QUALIFIED = frozenset({("27.3.1", "24C101")})

INSTALL, RENEW, REPAIR, UPDATE = "install", "renew", "repair", "update"


def update_is_on():
    return UPDATE_EVIDENCE and not SIGNER_CAN_BE_PROVEN
PHONE, COMPUTER = "phone", "computer"
GROUP = "group.com.SideStore.SideStore."      # The one Continuum looks for (LCSharedUtils.m).
FREE_APPS = 3
DEVICE_NAME = "iPhone"                         # What Apple lists it as: no name of the owner's.
RESTART = "Restart your iPhone, then run: continuum continue"


class Setup:
    """`account`: apple.Account. `phone`: phone.Phone. `status(text, percent)`."""

    def __init__(self, folder, valid, status=lambda text, percent=None: None, roots=None):
        self.valid, self.status, self.roots = valid, status, roots
        self.ledger = l.Ledger(folder)          # First, like every other flow: it also is the lock.
        try:
            self.journal = j.Journal(folder)
            a = self.journal.attempt
            self.ledger.keep_plan(a["id"] if a else None)
            self.journal.clear_staged()
        except BaseException:
            self.ledger.close()
            raise

    def close(self):
        self.ledger.close()

    # Before anything changes.

    def verify(self, keys, manifest, os):
        found = trust.verify_keys(keys, self.ledger.keys, files.now(), self.valid, self.roots)
        release = trust.verify_release(manifest, found, files.now(), os, self.valid)
        self.ledger.check_not_older(release.accepted)
        return found, release

    def plan(self, kind, method, keys, manifest, account, team, phone, host=None):
        """(the attempt, [what the user has to agree to]). Changes nothing."""
        if self.journal.attempt is not None:
            raise Stop("Another installation is not finished yet. Run: continuum continue")
        from . import update_trial          # Here: it imports the program, which imports this.
        if update_trial.unfinished(self.journal.folder):
            raise Stop("The update trial isn't finished. Nothing else starts until it is done or ended: "
                       "python3 -m continuum_setup.update_trial look")
        if self.journal.unresolved():
            raise Stop("An earlier update was ended without being confirmed, and may still land. Nothing else starts until that is "
                       "reviewed and released: continuum release ID (%s)." % ", ".join(self.journal.unresolved()))
        if j.prerequisite_waits(self.journal.folder):
            raise Stop("The prerequisites have a request Apple hasn't confirmed, or a refusal that needs a review. Nothing was changed. "
                       "Run: prerequisites look")
        if kind != INSTALL and not REPAIR_IS_DESIGNED and not (kind == RENEW and RENEWAL_EVIDENCE and not SIGNER_CAN_BE_PROVEN) and \
                not (kind == UPDATE and UPDATE_EVIDENCE and not SIGNER_CAN_BE_PROVEN):
            raise Stop("Repairing is not available yet. Nothing was changed. Don't delete Continuum: your data is still in it.")
        if self.ledger.open(team.id):
            raise l.WrongStep()
        if any(q["flow"] != l.Ledger.FLOW for q in self.ledger.record["plans"]):
            raise Stop("An update of Continuum is not finished yet. Finish it first.")
        reading = phone.read()
        reading.evidence_only = not SIGNER_CAN_BE_PROVEN and (kind == RENEW and RENEWAL_EVIDENCE or kind == UPDATE and UPDATE_EVIDENCE)
        if not SIGNER_CAN_BE_PROVEN and not (FIRST_INSTALL_EVIDENCE and kind == INSTALL and reading.copies() == ([], [])) and \
                not reading.evidence_only:
            raise Stop("There is no way yet to prove who signed an app on an iPhone. So nothing can be installed or repaired.")
        if method == PHONE and (reading.os, reading.build) not in QUALIFIED:
            raise Stop("Installing without a computer was not tried on iOS %s (%s) yet. Use a computer." % (reading.os, reading.build))
        _, release = self.verify(keys, manifest, reading.os)
        copies, unclear = reading.copies()
        if unclear:
            raise Stop("A copy of Continuum is on this iPhone, but what belongs to it can't be proven. Nothing was changed. Don't delete it: "
                       "your data is still in it.")
        ask, before, certificate = [], None, None
        if kind == INSTALL:
            target = {"team": team.id, "group": GROUP + team.id,
                      "bundles": {b["role"]: "%s.%s%s" % (release.host["identifier"], team.id, release.suffix(b)) for b in release.bundles}}
            if copies:
                raise Stop("Continuum is on this iPhone already. If it doesn't open, run: continuum repair")
            self.check_is_new(reading, target)
            if target["group"] in reading.groups():
                raise Stop("Another app (%s) uses the storage that Continuum needs. Nothing was changed." % reading.groups()[target["group"]][0])
            if team.free and len(reading.signed_by_user()) >= FREE_APPS:
                raise Stop("A free Apple ID allows three such apps on an iPhone, and there are three already. Remove one first.")
        else:
            copy = self.find(copies, host)
            if copy.team != team.id:
                raise Stop("This copy belongs to another Apple ID. Sign in with that one. Nothing was changed.")
            if set(copy.bundles) != {b["role"] for b in release.bundles} or any(
                    copy.bundles[b["role"]] != copy.host + release.suffix(b) for b in release.bundles):
                raise Stop("This version of Continuum has other parts than the installed one. Get a matching version. Nothing was changed.")
            target = {"team": copy.team, "group": copy.group, "bundles": copy.bundles}
            before = {"path": copy.path, "until": copy.until, "certificate": copy.certificate, "digest": copy.digest, "signer": copy.signer,
                      "sequence": copy.sequence}
            if kind == UPDATE:
                # What it may access now, as iOS says it, and for a part iOS doesn't list what its profile here allowed; Apple's ids.
                before.update(entitlements=dict(copy.entitlements), allowed=dict(copy.allowed_before))
            if kind == RENEW:
                certificate = copy.certificate
                if certificate not in account.certificates(team):
                    raise Stop("The certificate of this copy doesn't work any more. Run: continuum repair --full")
                if not account.has_device(team, reading.udid) or account.known_group(team, copy.group) is None:
                    raise Stop("Apple doesn't know this iPhone or the storage of this copy any more. Run: continuum repair --full")
            elif kind == UPDATE:
                # Only what is there already: an update asks Apple for nothing but profiles.
                if len(copies) != 1:
                    raise Stop("More than one copy of Continuum is on this iPhone. An update needs exactly one. Nothing was changed.")
                if release.manifest["sequence"] <= copy.sequence:
                    raise Stop("This isn't newer than the installed version. Nothing was changed.")
                own = account.own_certificate(team)
                if own is None or own["fingerprint"] != copy.certificate:
                    raise Stop("The certificate this copy was signed with isn't usable here. An update never asks for another one. "
                               "Nothing was changed.")
                certificate = copy.certificate
                if not account.has_device(team, reading.udid) or account.known_group(team, copy.group) is None:
                    raise Stop("Apple doesn't know this iPhone or the storage of this copy any more. Nothing was changed.")
                _, listed = account.app_ids(team)
                if not all(i.lower() in listed for i in copy.bundles.values()):
                    raise Stop("App IDs of this copy ran out. Nothing was changed.")
                before["portal"] = {"apps": {i: listed[i.lower()].id for i in copy.bundles.values()},
                                    "group": account.known_group(team, copy.group)}
                ask.append(("data", "Continuum will be replaced by a newer version, over the copy you have. Apps and their data normally "
                                    "stay, but nobody can promise that, and this program can't check a backup."))
            else:
                if release.manifest["sequence"] < copy.sequence:
                    raise Stop("The installed version is newer than the downloaded one. Download it again first.")
                ask.append(("data", "Continuum will be installed over the copy you have. Your apps and their data normally stay, but nobody can "
                                    "promise that, and this program can't check a backup. You may have to sign in to apps again."))
        if kind not in (RENEW, UPDATE):
            own = account.own_certificate(team)
            if own is None:
                ask.append(("certificate", "Apple will be asked for one new signing certificate. This Apple ID has %d that still work. If "
                                           "Apple has no room for another, it says so, and nothing else happens: no certificate is "
                                           "ever revoked, and after an unclear answer the request isn't sent again." % len(account.certificates(team))))
            elif before and own["fingerprint"] != before["certificate"]:
                ask.append(("certificate", "Continuum will be signed with another certificate of the same Apple ID."))
            certificate = own["fingerprint"] if own else None
        if kind not in (RENEW, UPDATE) and not account.has_device(team, reading.udid):
            ask.append(("device", "Apple will be asked to register this iPhone (%s, iOS %s (%s), its number ending in %s) to this "
                                  "Apple ID. It can't be taken off again before the membership year ends." % (
                                      reading.model or DEVICE_NAME, reading.os, reading.build, reading.udid[-8:])))
        portal, _ = account.app_ids(team)
        missing = [i for i in target["bundles"].values() if not portal.has(i)]
        if missing and kind in (RENEW, UPDATE):
            raise Stop("App IDs of this copy ran out. Run: continuum repair --full")
        if len({i.lower() for i in missing} | {i for i in self.ledger.reserved(team.id) if not portal.has(i)}) > portal.remaining:
            raise l.NotEnough()
        ask += [("app-id:" + i, "Apple will be asked for the App ID %s." % i) for i in missing]
        if kind == UPDATE:
            # Each part by name, so that the owner sees before agreeing that nothing new is asked of Apple.
            parts = ", ".join("%s %s" % (role, target["bundles"][role]) for role in sorted(target["bundles"]))
            ask.append(("parts", "Its %d parts keep the App IDs they have at Apple: %s. No App ID is asked for, and %d stay left. "
                                 "Each part's profile is fetched again for its App ID, the storage %s and this iPhone, with the "
                                 "same certificate." % (len(target["bundles"]), parts, portal.remaining, target["group"])))
        if kind not in (RENEW, UPDATE):
            ask.append(("exclusive", "Until this is finished, nothing else may ask for App IDs with this Apple ID: no SideStore, AltStore, Xcode "
                                     "or Continuum, on any device. This program can't see what they have asked for."))
        ask.append(("method", "Doing this on the iPhone alone has not been proven on every iPhone and iOS version." if method == PHONE else
                    "This computer will be paired with your iPhone. You can remove it later in Settings."))
        return {"id": str(uuid.uuid4()).upper(), "kind": kind, "method": method, "release": release.accepted, "keys": base64.b64encode(keys).decode(),
                "manifest": base64.b64encode(manifest).decode(), "target": target, "udid": reading.udid, "os": reading.os, "build": reading.build, "certificate": certificate,
                "before": before, "register": missing, "agreed": sorted(code for code, _ in ask)}, ask

    @staticmethod
    def find(copies, host):
        found = [c for c in copies if host is None or c.host == host]
        if not found:
            raise Stop("No copy of Continuum that could be repaired was found on this iPhone.")
        if len(found) > 1:
            raise Stop("More than one copy was found. Name the one to repair: " + ", ".join(sorted(c.host for c in found)))
        return found[0]

    @staticmethod
    def check_is_new(reading, target):
        if any(reading.app(i) for i in target["bundles"].values()):
            raise Stop("Another app on this iPhone has the name that Continuum needs. Nothing was changed.")

    def begin(self, attempt, agreed):
        """`agreed`: the codes the user said yes to, each of them."""
        if sorted(agreed) != attempt["agreed"]:
            raise Stop("Nothing was changed.")
        if attempt["kind"] == UPDATE and not update_is_on():
            raise Stop("Updating is switched off. Nothing was changed.")
        keys, release = self.verify(files.b64(attempt["keys"]), files.b64(attempt["manifest"]), attempt["os"])
        if release.accepted != attempt["release"]:
            raise Stop("The download changed. Nothing was changed on your iPhone.")
        self.ledger.adopt(keys)
        self.ledger.begin(attempt["id"], release.accepted, attempt["target"]["team"], attempt["register"])
        self.journal.begin(attempt)

    def import_certificate(self, account, team, p12_data, password):
        """apple.Account.import_certificate, under this Setup's lock (the account ledger's), and not while an installation is open:
        the key may not change under it. Not offered by any command yet."""
        if self.journal.attempt is not None or self.journal.record["asked"] or self.ledger.open() or self.ledger.record["plans"] or \
                j.prerequisite_waits(self.journal.folder):
            raise Stop("An installation isn't finished. The signing key isn't changed now. Nothing was changed.")
        return account.import_certificate(team, p12_data, password)

    def cancel(self):
        """The names of pairing files that may be left in Continuum's folder."""
        a = self.journal.attempt
        self.journal.abandon()
        self.ledger.keep_plan(None)
        return a["pairings"]

    # Afterwards. `run` goes on from wherever it stopped.

    def check_nothing_waits(self):
        if self.journal.attempt or self.ledger.open() or self.journal.record["asked"] or self.journal.record["uploads"]:
            raise Stop("Something isn't finished yet, so the key and the pairing are still needed. Run: continuum continue, or: continuum check")

    def attempt(self):
        a = self.journal.attempt
        if a is None:
            raise Stop("Nothing is waiting to be continued.")
        return a

    def run(self, account, team, phone, path=None, previous=None):
        a = self.attempt()
        if a["phase"] in (j.INSTALLING, j.PRESENT, j.REVIEW):
            return self.settle(phone)                   # Only looks: also when updating was switched off since.
        if a["kind"] == UPDATE and not update_is_on():
            raise Stop("Updating is switched off. Nothing was asked for or installed. Run: continuum cancel")
        if team.id != a["target"]["team"]:
            raise Stop("This was started with another Apple ID. Sign in with that one.")
        reading = self.look(phone)
        _, release = self.verify(files.b64(a["keys"]), files.b64(a["manifest"]), reading.os)
        if a["kind"] == RENEW:
            return self.renew(account, team, phone, reading)
        trust.check_package(path, release)
        package.inspect(path, release)              # Before anything is asked for.
        if a["kind"] == UPDATE:
            return self.update(account, team, phone, path, release, reading, previous)
        if "device" not in a["agreed"] and not account.has_device(team, reading.udid):      # Before anything is asked for.
            raise Stop("Apple doesn't know this iPhone any more, and registering it wasn't agreed to. Run: continuum cancel")
        certificate = self.certificate(account, team)
        if "device" in a["agreed"]:
            account.device(team, reading.udid, DEVICE_NAME, self.journal)
        group = account.group(team, a["target"]["group"], self.journal)
        apps = self.register(account, team)
        self.status("Getting permission from Apple")
        profiles = {}
        for role, identifier in a["target"]["bundles"].items():
            app = apps[identifier.lower()]
            found = account.profile(team, app, a["target"]["group"], group, self.journal,
                                    self.attempt().get("made", {}).get(identifier) == app.id and app.identifier == identifier)
            if not package.fits(found, a["target"], identifier, certificate["fingerprint"], files.now(), reading.udid):
                raise Stop("Apple's permission doesn't match this iPhone. Nothing was installed. Try again later.")
            profiles[role] = found
        return self.install(phone, path, release, certificate, profiles)

    def update(self, account, team, phone, path, release, reading, previous):
        """What is there already, read again right before signing: nothing is made or changed in the account. `previous`: the
        installed version's package, the one its marker names, so that each part asks for what it asked for before."""
        a = self.attempt()
        old = self.previous_asked(previous, a)
        new = package.asked_by_role(path, release)
        changed = sorted(role for role in new if old.get(role) != new[role])
        if changed:
            raise Stop("The new version asks for other permissions than the installed one (%s), so it could lose what Continuum keeps. "
                       "Nothing was asked for or installed. Run: continuum cancel" % ", ".join(changed))
        certificate = account.own_certificate(team)
        if certificate is None or certificate["fingerprint"] != a["certificate"]:
            raise Stop("The signing certificate changed in the meantime. Nothing was installed. Run: continuum cancel")
        if not account.has_device(team, reading.udid) or account.known_group(team, a["target"]["group"]) is None:
            raise Stop("Apple doesn't know this iPhone or the storage of this copy any more. Nothing was installed. Run: continuum cancel")
        self.status("Getting permission from Apple")
        apps = self.same_ids(account, team)
        profiles = {}
        for role, identifier in a["target"]["bundles"].items():
            app = apps.get(identifier.lower())
            if app is None:
                raise Stop("App IDs of this copy ran out. Nothing was installed. Run: continuum cancel")
            found = account.profile(team, app, a["target"]["group"])
            if not package.fits(found, a["target"], identifier, certificate["fingerprint"], files.now(), reading.udid):
                raise Stop("Apple's permission doesn't match this iPhone. Nothing was installed. Try again later.")
            profiles[role] = found

        def again():
            """Right before the iPhone is asked: the switch, and all that was there, still there."""
            if not update_is_on():
                raise Stop("Updating is switched off. Nothing was installed. Run: continuum cancel")
            own = account.own_certificate(team)
            if own is None or own["fingerprint"] != a["certificate"] or not account.has_device(team, reading.udid) or \
                    account.known_group(team, a["target"]["group"]) is None:
                raise Stop("The certificate, this iPhone or the storage changed at Apple in the meantime. Nothing was installed. "
                           "Run: continuum cancel")
            self.same_ids(account, team)
        return self.install(phone, path, release, certificate, profiles, again)

    def same_ids(self, account, team):
        """The App IDs, and the group, Apple had for this copy when it was planned: the very same ones, by their ids."""
        a = self.attempt()
        _, apps = account.app_ids(team)
        planned = a["before"]["portal"]
        if {i: getattr(apps.get(i.lower()), "id", None) for i in planned["apps"]} != planned["apps"] or \
                account.known_group(team, a["target"]["group"]) != planned["group"]:
            raise Stop("App IDs or the storage of this copy changed at Apple in the meantime. Nothing was installed. Run: continuum cancel")
        return apps

    def previous_asked(self, previous, a):
        """{role: what it asked for} in the installed version's own package, its parts found where its own manifest says. That
        manifest is the one the copy's marker names (Setup wrote the digest of the manifest it verified then), the package the one
        it names; both read from a private copy, so that nothing changes them in between."""
        refuse = Stop("An update needs the installed version's own release.json and Continuum.ipa (--previous), to compare what each "
                      "part may access. Nothing was asked for or installed.")
        if previous is None:
            raise refuse
        here = self.journal.staged_path("previous")
        try:
            data = files.read(previous[0])
            payload = base64.b64decode(files.loads(data)["payload"], validate=True)
            manifest = files.loads(payload)
            with open(previous[1], "rb") as source, open(here, "wb") as f:
                while True:
                    chunk = source.read(1 << 20)
                    if not chunk:
                        break
                    f.write(chunk)
            same = hashlib.sha256(payload).hexdigest() == a["before"]["digest"] and manifest["sequence"] == a["before"]["sequence"] and \
                trust.digest(here) == (manifest["artifact"]["size"], manifest["artifact"]["sha256"]) and \
                sorted(b["role"] for b in manifest["bundles"]) == sorted(a["target"]["bundles"])
            if not same:
                raise refuse
            return package.asked_by_role(here, types.SimpleNamespace(bundles=manifest["bundles"]))
        except Stop:
            raise
        except Exception:
            raise refuse
        finally:
            if os.path.exists(here):
                os.remove(here)

    def continuity(self, signed, path, release):
        """An update keeps what the copy may access, and adds nothing: the main app's entitlements as iOS says them, the same;
        a part iOS doesn't list no more than its profile here allowed. Before the package leaves this device."""
        b, now = self.attempt()["before"], package.signed_entitlements(signed, path, release)
        for role, asked in now.items():
            if role in b["entitlements"]:
                ok = asked == b["entitlements"][role]
            else:
                ok = role in b["allowed"] and verify.covers(b["allowed"][role], asked)
            if not ok:
                raise Stop("The new version would change what Continuum may access (%s), and could lose what it keeps. Nothing was "
                           "installed. Run: continuum cancel" % role)

    def look(self, phone):
        """The phone is the right one, and nothing changed on it since the plan was made."""
        a, reading = self.attempt(), phone.read()
        if reading.udid != a["udid"]:
            raise Stop("This is another iPhone than the one this was started with.")
        if (reading.os, reading.build) != (a["os"], a["build"]):
            raise Stop("iOS was updated in the meantime. Run: continuum cancel, and start again.")
        reading.evidence_only = self.evidence_only(a)
        copies, unclear = reading.copies()
        if a["kind"] == INSTALL:
            if copies or unclear or a["target"]["group"] in reading.groups():
                raise Stop("Another copy of Continuum, or an app that uses its storage, came in the meantime. Run: continuum cancel")
            self.check_is_new(reading, a["target"])
        else:
            copy = next((c for c in copies if c.host == a["target"]["bundles"]["host"]), None)
            if unclear or copy is None or not self.is_before(copy, a):
                raise Stop("The copy of Continuum on this iPhone changed in the meantime. Run: continuum cancel")
        return reading

    @staticmethod
    def is_before(copy, a):
        b = a["before"]
        if a["kind"] == UPDATE:
            # Its release, signer and what iOS says it may access; not where iOS keeps it or until when it opens.
            return copy.same_identity(a["target"]) and (copy.certificate, copy.digest, copy.sequence, copy.signer) == (
                b["certificate"], b["digest"], b["sequence"], b["signer"]) and copy.entitlements == b["entitlements"]
        # A renewed copy only opens for longer.
        return copy.same_identity(a["target"]) and (copy.path, copy.certificate, copy.digest, copy.signer) == (
            b["path"], b["certificate"], b["digest"], b["signer"]) and (
            copy.until == b["until"] or a["kind"] == RENEW)

    def certificate(self, account, team):
        a = self.attempt()
        found = account.own_certificate(team) if a["certificate"] else account.certificate(team, self.journal)
        if found is None or a["certificate"] not in (None, found["fingerprint"]):
            raise Stop("The signing certificate changed in the meantime. Run: continuum cancel")
        if found["until"] <= files.now() or not found["serial"] or not found["machine"]:
            raise Stop("The signing certificate can't be used for Continuum. Run: continuum cancel")
        if a["certificate"] is None:
            self.journal.update(certificate=found["fingerprint"])
        return found

    def register(self, account, team):
        a = self.attempt()
        for identifier in a["target"]["bundles"].values():
            portal, apps = account.app_ids(team)
            if identifier not in a["register"]:
                if not portal.has(identifier):
                    raise Stop("An App ID ran out in the meantime. Run: continuum cancel, and start again.")
                continue
            self.status("Asking Apple for " + identifier)
            wanted = [i for i in a["register"] if i != identifier]
            if not self.ledger.register(identifier, a["id"], team.id, wanted, files.now(), portal, lambda i: self.made(i, account.ask_app_id(team, i))):
                portal, apps = account.app_ids(team)
                if identifier not in self.ledger.check_requests(portal, files.now()):
                    raise l.WrongStep()
        portal, apps = account.app_ids(team)
        if not all(portal.has(i) for i in a["target"]["bundles"].values()):
            raise l.PortalUnusable()
        return apps

    def made(self, identifier, app):
        """On disk as soon as Apple's answer is here: which App ID this attempt made, by its portal id. Nothing else ever is."""
        if app is not None:
            self.journal.update(made=dict(self.attempt().get("made", {}), **{identifier: app.id}))

    def renew(self, account, team, phone, reading):
        """One permission for each part. Each is written down before it is sent, sent once, and settled only by the very
        same one being on the iPhone. That it is missing, also after a restart, does not prove that it was never taken."""
        a, now = self.attempt(), files.now()
        if self.journal.waits():
            for n, (role, q) in enumerate(a["profiles"].items(), 1):
                if q["boot"] and not q["seen"] and not reading.has_profile(q["digest"]):
                    self.unconfirmed(n, a["profiles"])      # Also if it ran out: no other one is sent while this is open.
        if not a["profiles"] or min(q["until"] for q in a["profiles"].values()) <= now:
            self.status("Getting permission from Apple")
            _, apps = account.app_ids(team)
            copy, new = self.copy_of(reading), {}
            for role, identifier in a["target"]["bundles"].items():
                app = apps.get(identifier.lower())
                if app is None:
                    raise Stop("App IDs of this copy ran out. Run: continuum cancel, then: continuum repair --full")
                found = account.profile(team, app, a["target"]["group"])
                # Nothing is changed in the account to make it fit.
                # A part iOS doesn't list (RENEWAL_EVIDENCE): at least what its profile on the iPhone allowed.
                asked = copy.entitlements[role] if role in copy.entitlements else copy.allowed_before.get(role)
                if asked is None or not package.fits(found, a["target"], identifier, a["certificate"], now, reading.udid) or \
                        not verify.covers(found["entitlements"], asked):
                    raise Stop("Apple's permission doesn't fit this copy any more. Run: continuum cancel, then: continuum repair --full")
                new[role] = {"digest": found["digest"], "until": found["until"], "boot": None, "seen": False,
                             "data": base64.b64encode(found["data"]).decode()}
            self.journal.update(profiles=new)
        roles = list(self.attempt()["profiles"])
        for n, role in enumerate(roles, 1):
            reading = self.look(phone)          # Right before each of them.
            q = self.attempt()["profiles"][role]
            if not reading.has_profile(q["digest"]):
                if q["boot"]:
                    self.unconfirmed(n, roles)
                self.journal.profile(role, boot=reading.boot)
                try:
                    phone.add_profile(files.b64(q["data"]))
                except Exception:
                    pass                        # Whatever it was, only the iPhone's list tells.
                if not self.look(phone).has_profile(q["digest"]):
                    self.unconfirmed(n, roles)
            self.journal.profile(role, seen=True)
        a, reading = self.attempt(), self.look(phone)
        if not all(reading.has_profile(q["digest"]) for q in a["profiles"].values()) or \
                self.copy_of(reading).until < min(q["until"] for q in a["profiles"].values()):
            raise Stop("The iPhone didn't keep the new permission. Nothing was lost. " + RESTART)
        self.journal.update(phase=j.PRESENT)
        return self.settle(phone)

    @staticmethod
    def unconfirmed(n, roles):
        raise Stop("The iPhone hasn't confirmed permission %d of %d. It is not sent again. Nothing was lost. %s" % (n, len(roles), RESTART))

    def copy_of(self, reading):
        a = self.attempt()
        reading.evidence_only = self.evidence_only(a)
        return next((c for c in reading.copies()[0] if c.host == a["target"]["bundles"]["host"]), None)

    def first_install(self, a):
        """Whether this attempt may rest on FIRST_INSTALL_EVIDENCE: a first installation, with no copy before."""
        return bool(FIRST_INSTALL_EVIDENCE and not SIGNER_CAN_BE_PROVEN and a["kind"] == INSTALL and a["before"] is None)

    def evidence_only(self, a):
        """Whether the copy is read on what iOS says alone: FIRST_INSTALL_EVIDENCE or RENEWAL_EVIDENCE, for their kind only."""
        # An update that was sent is still looked at, read-only, after UPDATE_EVIDENCE was switched off.
        return self.first_install(a) or bool(not SIGNER_CAN_BE_PROVEN and (
            RENEWAL_EVIDENCE and a["kind"] == RENEW or a["kind"] == UPDATE and (UPDATE_EVIDENCE or a["dispatched"])))

    def tidy(self, phone):
        """Takes back what was uploaded: the signing key is in it. Only while no installation can use it any more."""
        a, names = self.journal.attempt, list(self.journal.record["uploads"])
        if names and (a is None or a["phase"] != j.INSTALLING):
            phone.remove(names)
            self.journal.removed(names)

    def install(self, phone, path, release, certificate, profiles, again=None):
        self.tidy(phone)
        name = self.journal.new_upload()
        t, signed = self.attempt()["target"], self.journal.staged_path(name)
        marker = p.marker(release.accepted, t["team"], t["group"], t["bundles"], certificate["fingerprint"])
        self.journal.update(phase=j.PREPARED, profiles={
            r: {"digest": q["digest"], "until": q["until"], "boot": None, "seen": False} for r, q in profiles.items()})
        try:
            package.sign(path, signed, release, t, certificate, profiles, marker, self.status)
            checked, code = package.check_signed(signed, path, release, t, certificate, profiles, marker, files.now())
            if self.attempt()["kind"] == UPDATE:
                self.continuity(signed, path, release)
                self.journal.update(signed_host=package.signed_entitlements(signed, path, release)["host"])
            # What was signed is the file that was checked.
            trust.check_package(path, release)
            self.journal.update(code=code)
            remote = phone.upload(signed, name, checked, self.status)
        finally:
            self.journal.clear_staged()
        self.journal.update(phase=j.STAGED)
        a, reading = self.attempt(), self.look(phone)
        self.verify(files.b64(a["keys"]), files.b64(a["manifest"]), reading.os)
        if any(q["until"] <= files.now() for q in profiles.values()):
            raise Stop("Apple's permission ran out in the meantime. Run: continuum continue")
        if again is not None:
            again()
        self.status("Installing")
        try:
            answer = phone.install(remote, lambda: self.journal.dispatch(reading.boot))
        except Exception:
            if not self.journal.attempt["dispatched"]:
                raise
            answer = None
        self.journal.update(reply={True: "complete", False: "refused", None: "unknown"}[answer])      # What it said, as evidence only.
        said = {True: "The iPhone says that Continuum is installed.", False: "The iPhone refused.", None: "The iPhone stopped answering."}
        raise Stop("%s To be sure, it has to be looked at after a restart. %s" % (said[answer], RESTART))

    UNCERTAIN = ("It can't be proven whether what is on the iPhone now is the old or the new copy. Nothing more is done, and nothing "
                 "else starts. Don't delete Continuum. Run: continuum continue later.")
    OLD = ("The iPhone still reports the old version after a restart, and the package was taken back from it. That doesn't prove "
           "iOS won't install it later, so the update stays open, and nothing else starts. Run: continuum continue to look again. "
           "If you decide it didn't happen, run: continuum cancel")

    def settle(self, phone):
        """What really happened. Only looks."""
        a, reading = self.attempt(), phone.read()
        if reading.udid != a["udid"]:
            raise Stop("This is another iPhone than the one this was started with.")
        if a["kind"] == UPDATE:
            return self.settle_update(phone, a, reading)
        host = a["target"]["bundles"]["host"]
        if a["phase"] == j.INSTALLING:
            if reading.boot == a["boot"]:
                raise Stop("The iPhone may still be working on it. " + RESTART)
            copy, unclear = self.copy_of(reading), reading.copies()[1]
            if copy and self.is_target(copy, a, reading):
                self.journal.update(phase=j.PRESENT)
            elif not unclear and (copy is not None and self.is_before(copy, a) if a["before"] else
                                  not any(reading.app(i) for i in a["target"]["bundles"].values())):
                self.finish(j.NOT_INSTALLED)
                self.tidy(phone)
                raise Stop("Continuum was not installed%s. You can start again." % (", and the copy you had is unchanged" if a["before"] else ""))
            else:
                raise Stop("It can't be proven whether what is on the iPhone now is the old or the new copy. Nothing more is done. Don't delete "
                           "it: your data may still be in it.")
        self.tidy(phone)
        self.prove(reading)
        return phone.give_pairing(host, a["pairings"], self.journal.new_pairing)

    def settle_update(self, phone, a, reading):
        """An update: the one copy there is the new release, the old one, or uncertain. No pairing file is given: the copy has one."""
        if reading.udid != a["udid"]:
            raise Stop("This is another iPhone than the one this was started with. Nothing was changed.")
        if (reading.os, reading.build) != (a["os"], a["build"]):
            raise Stop(self.UNCERTAIN)
        if a["phase"] == j.INSTALLING and reading.boot == a["boot"]:
            raise Stop("The iPhone may still be working on it. " + RESTART)
        reading.evidence_only = self.evidence_only(a)
        copies, unclear = reading.copies()
        if unclear or len(copies) != 1 or copies[0].host != a["target"]["bundles"]["host"]:
            raise Stop(self.UNCERTAIN)
        copy = copies[0]
        new = self.is_target(copy, a, reading) and copy.signer == a["before"]["signer"] and \
            copy.entitlements.get("host") == a.get("signed_host")
        if a["phase"] in (j.INSTALLING, j.REVIEW) and a.get("review") != "launch":
            if new:
                self.journal.update(phase=j.PRESENT, review=None)
            elif self.is_before(copy, a):
                names = list(self.journal.record["uploads"])
                phone.remove(names)
                if phone.staged(names):
                    raise Stop("The iPhone still reports the old version, but the package couldn't be taken back from it. Nothing more is "
                               "done. Don't delete Continuum. Run: continuum continue")
                self.journal.removed(names)
                self.journal.update(phase=j.REVIEW, review="old")
                raise Stop(self.OLD)
            else:
                raise Stop(self.UNCERTAIN)
        elif not new:
            raise Stop(self.UNCERTAIN)
        elif a["phase"] == j.REVIEW:
            self.journal.update(phase=j.PRESENT, review=None)       # Its launch or data are asked again.
        self.tidy(phone)
        return None

    def confirmed(self, opens, data, phone):
        """The owner's answers to an update, each its own: it opens with the new version; the apps and their data are there."""
        a = self.attempt()
        if a["kind"] != UPDATE or a["phase"] != j.PRESENT:
            raise Stop("Nothing is waiting for that answer. Run: continuum continue")
        self.settle_update(phone, a, phone.read())          # Read again, right before.
        if opens and data:
            return self.finish(j.OPENED)
        self.journal.update(phase=j.REVIEW, review="launch")

    def end_review(self):
        """The owner's typed decision to stop looking at an update that stays unconfirmed. It is no confirmation: the update is kept
        as an unresolved incident, which still holds everything else back until it is released by its id (release_incident)."""
        a = self.attempt()
        if a["kind"] != UPDATE or a["phase"] != j.REVIEW:
            raise Stop("Nothing is waiting for that decision.")
        self.journal.keep_incident(a)
        self.finish(j.NOT_INSTALLED if a.get("review") == "old" else j.NEEDS_REPAIR)
        return a["id"]

    def release_incident(self, ident):
        """After a review: lets other things start again. The incident stays on record; an earlier update may still land."""
        self.journal.release_incident(ident)

    def prove(self, reading):
        """All of the evidence again, right before something is done with the copy."""
        a, copy = self.attempt(), self.copy_of(reading)
        if copy is None or not self.is_target(copy, a, reading):
            raise Stop("The copy on this iPhone can't be proven to be the right one any more. Nothing more is done. To end this, run: continuum cancel")

    def is_target(self, copy, a, reading):
        """Who signed it, what code it is, and that it opens with the very permissions of this attempt."""
        b = a["before"]
        good = copy.same_identity(a["target"]) and copy.certificate == a["certificate"] and copy.until > files.now() and a["profiles"] and \
            set(a["profiles"]) == set(copy.bundles) and all(reading.has_profile(q["digest"]) for q in a["profiles"].values())
        if a["kind"] == RENEW:
            return bool(good and self.is_before(copy, a))
        code = copy.code == {} and self.evidence_only(a) or all(copy.code[r] in a["code"].get(r, []) for r in copy.bundles)
        moved = b is None or copy.path != b["path"] or copy.until > b["until"]
        if a["kind"] == UPDATE:
            moved = copy.sequence == a["release"]["sequence"] > b["sequence"] and copy.digest != b["digest"]
        return bool(good and copy.digest == a["release"]["digest"] and moved and code)

    def opened(self, works, phone):
        """The user's answer: Continuum opens, and has taken the pairing file."""
        a = self.attempt()
        if a["phase"] != j.PRESENT:
            raise Stop("Continuum is not on the iPhone yet. Run: continuum continue")
        reading = phone.read()
        if reading.udid != a["udid"]:
            raise Stop("This is another iPhone than the one this was started with.")
        self.prove(reading)
        other = phone.take_back_pairing(a["target"]["bundles"]["host"], a["pairings"])
        self.finish(j.OPENED if works else j.NEEDS_REPAIR)
        return other

    def finish(self, phase):
        self.journal.finish(phase)
        self.ledger.keep_plan(None)

    def check_again(self, account):
        """(found, still open). Never sends a request."""
        found, still = [], []
        teams = {t.id: t for t in account.service.teams()}
        for name in sorted({r["team"] for r in self.ledger.open()}):
            if name in teams:
                portal, _ = account.app_ids(teams[name])
                found += self.ledger.check_requests(portal, files.now())
                still += [r["identifier"] for r in self.ledger.open(name)]
        return found, still

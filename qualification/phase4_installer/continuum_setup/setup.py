"""The way from nothing, or from a copy that no longer opens, to Continuum.

Every step looks again before it changes something, and can be repeated after
an interruption. Only the request to install is never sent twice."""

import base64
import uuid

from . import Stop, files, journal as j, ledger as l, package, phone as p, trust

INSTALL, RENEW, REPAIR = "install", "renew", "repair"
PHONE, COMPUTER = "phone", "computer"
GROUP = "group.com.SideStore.SideStore."      # The one Continuum looks for (LCSharedUtils.m).
FREE_APPS = 3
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
        reading = phone.read()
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
            before = {"path": copy.path, "until": copy.until, "certificate": copy.certificate, "digest": copy.digest}
            if kind == RENEW:
                certificate = copy.certificate
                if certificate not in account.certificates(team):
                    raise Stop("The certificate of this copy doesn't work any more. Run: continuum repair --full")
            else:
                if release.manifest["sequence"] < copy.sequence:
                    raise Stop("The installed version is newer than the downloaded one. Download it again first.")
                ask.append(("data", "Continuum will be installed over the copy you have. Your apps and their data normally stay, but nobody can "
                                    "promise that, and this program can't check a backup. You may have to sign in to apps again."))
        if kind != RENEW:
            own = account.own_certificate(team)
            if own is None:
                ask.append(("certificate", "Apple will be asked for a new signing certificate. Nothing you have is revoked."))
            elif before and own["fingerprint"] != before["certificate"]:
                ask.append(("certificate", "Continuum will be signed with another certificate of the same Apple ID."))
            certificate = own["fingerprint"] if own else None
        portal, _ = account.app_ids(team)
        missing = [i for i in target["bundles"].values() if not portal.has(i)]
        if any(self.ledger.is_open(i, team.id) for i in missing):
            raise l.WrongStep()
        if len({i.lower() for i in missing} | {i for i in self.ledger.reserved(team.id) if not portal.has(i)}) > portal.remaining:
            raise l.NotEnough()
        ask += [("app-id:" + i, "Apple will be asked for the App ID %s." % i) for i in missing]
        ask.append(("method", "Doing this on the iPhone alone has not been proven on every iPhone and iOS version." if method == PHONE else
                    "This computer will be paired with your iPhone. You can remove it later in Settings."))
        return {"id": str(uuid.uuid4()).upper(), "kind": kind, "method": method, "release": release.accepted, "keys": base64.b64encode(keys).decode(),
                "manifest": base64.b64encode(manifest).decode(), "target": target, "udid": reading.udid, "os": reading.os, "certificate": certificate,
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
        keys, release = self.verify(files.b64(attempt["keys"]), files.b64(attempt["manifest"]), attempt["os"])
        if release.accepted != attempt["release"]:
            raise Stop("The download changed. Nothing was changed on your iPhone.")
        self.ledger.adopt(keys)
        self.ledger.begin(attempt["id"], release.accepted, attempt["target"]["team"], attempt["register"])
        self.journal.begin(attempt)

    def cancel(self):
        self.journal.abandon()
        self.ledger.keep_plan(None)

    # Afterwards. `run` goes on from wherever it stopped.

    def attempt(self):
        a = self.journal.attempt
        if a is None:
            raise Stop("Nothing is waiting to be continued.")
        return a

    def run(self, account, team, phone, path=None):
        a = self.attempt()
        if a["phase"] in (j.INSTALLING, j.PRESENT):
            return self.settle(phone)
        if team.id != a["target"]["team"]:
            raise Stop("This was started with another Apple ID. Sign in with that one.")
        reading = self.look(phone)
        _, release = self.verify(files.b64(a["keys"]), files.b64(a["manifest"]), reading.os)
        if a["kind"] != RENEW:
            trust.check_package(path, release)
            package.inspect(path, release)          # Before anything is asked for.
        certificate = self.certificate(account, team)
        account.device(team, reading.udid, "iPhone", self.journal)
        group = account.group(team, a["target"]["group"], self.journal)
        apps = self.register(account, team)
        self.status("Getting permission from Apple")
        profiles = {}
        for role, identifier in a["target"]["bundles"].items():
            found = account.profile(team, apps[identifier.lower()], a["target"]["group"], group)
            if not package.fits(found, a["target"], identifier, certificate["fingerprint"], files.now(), reading.udid):
                raise Stop("Apple's permission doesn't match this iPhone. Nothing was installed. Try again later.")
            profiles[role] = found
        if a["kind"] == RENEW:
            return self.renew(phone, profiles)
        return self.install(phone, path, release, certificate, profiles)

    def look(self, phone):
        """The phone is the right one, and nothing changed on it since the plan was made."""
        a, reading = self.attempt(), phone.read()
        if reading.udid != a["udid"]:
            raise Stop("This is another iPhone than the one this was started with.")
        copies, unclear = reading.copies()
        if a["kind"] == INSTALL:
            self.check_is_new(reading, a["target"])
        else:
            copy = next((c for c in copies if c.host == a["target"]["bundles"]["host"]), None)
            if unclear or copy is None or not self.is_before(copy, a):
                raise Stop("The copy of Continuum on this iPhone changed in the meantime. Run: continuum cancel")
        return reading

    @staticmethod
    def is_before(copy, a):
        b = a["before"]
        # A renewed copy only opens for longer.
        return copy.same_identity(a["target"]) and (copy.path, copy.certificate, copy.digest) == (b["path"], b["certificate"], b["digest"]) and (
            copy.until == b["until"] or a["kind"] == RENEW)

    def certificate(self, account, team):
        a = self.attempt()
        if a["kind"] == RENEW:
            if a["certificate"] not in account.certificates(team):
                raise Stop("The certificate of this copy doesn't work any more. Run: continuum cancel, then: continuum repair --full")
            return {"fingerprint": a["certificate"]}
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
            if not self.ledger.register(identifier, a["id"], team.id, wanted, files.now(), portal, lambda i: account.ask_app_id(team, i)):
                portal, apps = account.app_ids(team)
                if identifier not in self.ledger.check_requests(portal, files.now()):
                    raise l.WrongStep()
        portal, apps = account.app_ids(team)
        if not all(portal.has(i) for i in a["target"]["bundles"].values()):
            raise l.PortalUnusable()
        return apps

    def renew(self, phone, profiles):
        self.look(phone)
        for profile in profiles.values():
            phone.add_profile(profile["data"])
        a = self.attempt()
        copy = next((c for c in phone.read().copies()[0] if c.host == a["target"]["bundles"]["host"]), None)
        if copy is None or copy.until < min(q["until"] for q in profiles.values()):
            raise Stop("The iPhone didn't take the new permission. Nothing was lost. Run: continuum continue")
        self.journal.update(phase=j.PRESENT)
        return self.settle(phone)

    def install(self, phone, path, release, certificate, profiles):
        a, name = self.attempt(), str(uuid.uuid4())
        t, signed = a["target"], self.journal.staged_path(name)
        marker = p.marker(release.accepted, t["team"], t["group"], t["bundles"], certificate["fingerprint"])
        self.journal.update(phase=j.PREPARED, staged={"id": name})
        self.journal.clear_staged()
        package.sign(path, signed, release, t, certificate, profiles, marker, self.status)
        # What was signed is the file that was checked.
        trust.check_package(path, release)
        package.check_signed(signed, release, t, certificate, marker, files.now())
        remote = phone.upload(signed, name, self.status)
        self.journal.update(phase=j.STAGED)
        reading = self.look(phone)
        self.verify(files.b64(a["keys"]), files.b64(a["manifest"]), reading.os)
        if any(q["until"] <= files.now() for q in profiles.values()):
            raise Stop("Apple's permission ran out in the meantime. Run: continuum continue")
        self.status("Installing")
        try:
            answer = phone.install(remote, lambda: self.journal.dispatch(reading.boot))
        except Exception:
            if not self.journal.attempt["dispatched"]:
                raise
            answer = None
        said = {True: "The iPhone says that Continuum is installed.", False: "The iPhone refused.", None: "The iPhone stopped answering."}
        raise Stop("%s To be sure, it has to be looked at after a restart. %s" % (said[answer], RESTART))

    def settle(self, phone):
        """What really happened. Only looks."""
        a, reading = self.attempt(), phone.read()
        if reading.udid != a["udid"]:
            raise Stop("This is another iPhone than the one this was started with.")
        host = a["target"]["bundles"]["host"]
        if a["phase"] == j.INSTALLING:
            if reading.boot == a["boot"]:
                raise Stop("The iPhone may still be working on it. " + RESTART)
            copies, unclear = reading.copies()
            copy = next((c for c in copies if c.host == host), None)
            if copy and self.is_target(copy, a):
                self.journal.update(phase=j.PRESENT)
            elif not unclear and (copy is not None and self.is_before(copy, a) if a["before"] else
                                  not any(reading.app(i) for i in a["target"]["bundles"].values())):
                self.finish(j.NOT_INSTALLED)
                raise Stop("Continuum was not installed%s. You can start again." % (", and the copy you had is unchanged" if a["before"] else ""))
            else:
                raise Stop("What is on the iPhone now is neither the old nor the new copy. Nothing more is done. Don't delete it: your data may "
                           "still be in it.")
        phone.give_pairing(host)
        return host

    @staticmethod
    def is_target(copy, a):
        b = a["before"]
        return copy.same_identity(a["target"]) and copy.certificate == a["certificate"] and copy.digest == a["release"]["digest"] and \
            copy.until > files.now() and (b is None or copy.path != b["path"] or copy.until > b["until"])

    def opened(self, works):
        """The user's answer: Continuum opens, and its Renewal page shows that it can renew."""
        if self.attempt()["phase"] != j.PRESENT:
            raise Stop("Continuum is not on the iPhone yet. Run: continuum continue")
        self.finish(j.INSTALLED if works else j.NEEDS_REPAIR)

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

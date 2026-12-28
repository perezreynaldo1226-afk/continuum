import base64
import builtins
import hashlib
import json
import os
import plistlib
import socket
import types
import unittest
import zipfile

import world as w
from world import BASE, DAY, TEAM, Clock, World

from baristore import http, state
from baristore.apple import anisette, gsa, portal
from baristore.device import services
from baristore.sign import bundle, p12
from continuum_setup import __main__ as program
from continuum_setup import Stop, apple, files, link, journal, ledger, package, phone, setup, trust

HOST = "%s.%s" % (BASE, TEAM)
NAMES = [HOST + s for _, s in w.PARTS.values()]


def no_connection():
    e = portal.PortalError("developer services: refused")
    e.__cause__ = http.HttpError("refused")
    e.__cause__.__cause__ = ConnectionRefusedError()
    return e


def timeout():
    e = portal.PortalError("developer services: no answer")
    e.__cause__ = http.HttpError("it did not answer in time", True)
    return e


class Case(unittest.TestCase):
    def stops(self, text, what, *args, **more):
        with self.assertRaises(Stop) as e:
            what(*args, **more)
        self.assertIn(text, str(e.exception))

    def setUp(self):
        self.w = World()
        self.addCleanup(lambda: self.w.setup.close())


class Trust(Case):
    def test_only_a_signed_release_is_accepted(self):
        verify = lambda keys=None, release=None, os="27.2": self.w.setup.verify(keys or w.key_list(), release or self.w.manifest, os)
        self.assertEqual(verify()[1].manifest["sequence"], 5)
        for text, keys in {"wrong signature": w.signed({"schema": 1}, "root", w.RELEASE, trust.KEYS_CONTEXT), "unknown key": self.w.manifest,
                           "old key list": w.key_list(until=-1), "damaged key list": w.key_list(publicKey=base64.b64encode(w.raw(w.ROOT)).decode()),
                           "damaged": b"{}", "too large": b" " * 40000, "key not valid now": w.key_list(channels=["stable"]),
                           "old release": w.key_list(floor=6), "damaged key": w.key_list(epoch=0)}.items():
            self.stops(text, verify, keys)
        m = lambda **c: w.release(w.manifest(self.w.package, **c))
        both = lambda role, path, name: w.manifest(self.w.package)["bundles"] + [{"role": role, "path": path, "identifier": name}]
        for text, value in {
                "wrong signature": w.signed(w.manifest(self.w.package), "release", w.RELEASE, trust.KEYS_CONTEXT),
                "unknown key": w.signed({}, "other", w.RELEASE, trust.RELEASE_CONTEXT), "unknown format": m(schema=2),
                "damaged": w.signed(b'{"schema":1,"schema":1}', "release", w.RELEASE, trust.RELEASE_CONTEXT),
                "old release": m(expiresAt=0), "needs iOS 28.0": m(minimumOS="28.0"), "damaged release": m(variant="secondary"),
                "old release (channel)": m(channel="stable")}.items():
            self.stops(text.split(" (")[0], verify, None, value)
        for change in ({"sequence": True}, {"bundles": both("host", "PlugIns/X.appex", BASE + ".X")}, {"bundles": both("widget", "../X.appex", BASE + ".X")},
                       {"bundles": both("widget", "PlugIns/X.appex", "com.other.X")}, {"bundles": both("widget", "PlugIns/X.appex", BASE + ".share")},
                       {"artifact": {"size": 0, "sha256": "a" * 64}}, {"version": "1.x"}, {"sources": {}}):
            self.stops("damaged release", verify, None, m(**change))
        self.assertEqual(trust.ROOT_KEYS, {})

    def test_never_an_older_one(self):
        first = self.w.manifest
        self.w.begin()
        self.w.setup.cancel()
        self.w.manifest = w.release(w.manifest(self.w.package, sequence=4))
        self.stops("newer version", self.w.plan)
        self.w.manifest = w.release(w.manifest(self.w.package, build="6"))
        self.stops("newer version", self.w.plan)
        self.w.keys, self.w.manifest = w.key_list(epoch=2), first
        self.w.begin()
        self.w.setup.cancel()
        self.w.keys = w.key_list(epoch=1)
        self.stops("older key list", self.w.plan)

    def test_the_package_is_the_signed_one(self):
        self.w.begin()
        w.make_package(self.w.package, version="1.1")
        self.assertIn("not the signed one", self.w.run())
        self.assertEqual(self.w.service.count("addAppId") + self.w.service.count("submitDevelopmentCSR"), 0)

    def test_the_package_has_what_the_release_says(self):
        extra = dict(w.PARTS, widget=("PlugIns/Other.appex", ".Other"))
        for text, change in {"what the release says": {"parts": extra}, "can't renew itself": {"store": False}, "release says": {"build": "6"}}.items():
            w.make_package(self.w.package, **change)
            self.w.manifest = w.release(w.manifest(self.w.package, sequence=5 + len(text)))
            _, release = self.w.setup.verify(self.w.keys, self.w.manifest, "27.2")
            self.stops(text, package.inspect, self.w.package, release)


class Install(Case):
    def test_from_nothing(self):
        asked = self.w.begin()
        self.assertEqual(asked, ["certificate"] + ["app-id:" + n for n in NAMES] + ["method"])
        self.assertIn("Restart your iPhone", self.w.run())
        self.assertIn("still be working", self.w.run())
        self.w.device.restart()
        self.assertEqual(self.w.run(), HOST)
        self.w.setup.opened(True)
        s, d = self.w.service, self.w.device
        self.assertEqual([s.count(e) for e in ("addAppId", "submitDevelopmentCSR", "addDevice", "addApplicationGroup")], [4, 1, 1, 1])
        self.assertEqual((d.installs, list(d.apps)), (1, [HOST]))
        self.assertEqual(self.w.setup.journal.record["attempt"]["phase"], journal.INSTALLED)
        self.assertFalse([f for f in os.listdir(self.w.home) if f.startswith("staged")])
        # What Continuum needs to renew itself.
        copy = self.w.phone.read().copies()[0][0]
        self.assertEqual((copy.team, copy.bundles), (TEAM, dict(zip(w.PARTS, NAMES))))
        inside = "/%s%s" % (HOST, phone.INSIDE)
        self.assertEqual(d.files[inside + "PairingFile_RemoteRP.plist"], self.w.record.remote_only_xml())
        self.assertEqual(plistlib.loads(d.files["/" + HOST + phone.PREFERENCES]), {"isPairingReset": False, "activePairingProtocol": "rppairing"})
        self.assertNotIn(b"peer_", d.files[inside + "PairingFile_RemoteRP.plist"])
        path = os.path.join(self.w.home, "copy.ipa")
        with open(path, "wb") as f:
            f.write(next(v for k, v in d.files.items() if k.startswith(services.STAGING)))
        ipa, own = bundle.Ipa(path), self.w.account.own_certificate(self.w.team)
        store = "Payload/Continuum.app/Frameworks/SideStoreApp.framework"
        with zipfile.ZipFile(path) as z:
            certificate, key = p12.open_p12(z.read(store + "/ALTCertificate.p12"), own["machine"])
        self.assertEqual((certificate, key.private_numbers()), (own["der"], own["key"].private_numbers()))
        self.assertEqual(plistlib.loads(ipa.files[store + "/Info.plist"].data)["ALTCertificateID"], own["serial"])
        self.assertEqual(own["serial"], "%X" % w.x509.load_der_x509_certificate(own["der"]).serial_number)
        # Nothing is left to do, and it is not installed twice.
        self.stops("Nothing is waiting", self.w.setup.run, self.w.account, self.w.team, self.w.phone, self.w.package)
        self.stops("on this iPhone already", self.w.plan)

    def test_nothing_happens_without_a_yes(self):
        attempt, asked = self.w.plan()
        for some in ([], [c for c, _ in asked][1:], [c for c, _ in asked] + ["more"]):
            self.stops("Nothing was changed", self.w.setup.begin, attempt, some)
        self.assertIsNone(self.w.setup.journal.attempt)
        self.assertFalse([c for c in self.w.service.calls if not c.startswith("list")])

    def test_refused_before_it_begins(self):
        d, s = self.w.device, self.w.service
        d.apps = {"a.%d" % n: {"CFBundleIdentifier": "a.%d" % n, "Entitlements": {"get-task-allow": True}} for n in range(3)}
        self.stops("three such apps", self.w.plan)
        d.apps = {HOST.upper(): {"CFBundleIdentifier": HOST.upper()}}
        self.stops("has the name", self.w.plan)
        d.apps = {"b": {"CFBundleIdentifier": "b.c", "Entitlements": {apple.GROUPS: [setup.GROUP + TEAM]}}}
        self.stops("uses the storage", self.w.plan)
        d.apps = {}
        s.apps = {"x.%d" % n: set() for n in range(7)}
        self.stops("no App IDs left", self.w.plan)
        s.apps, d.os = {}, "16.0"
        self.stops("needs iOS 17.0", self.w.plan)
        d.properties = lambda: {"OSVersion": "27.2"}
        self.stops("which start", self.w.plan)

    def test_only_one_at_a_time(self):
        self.stops("already running", setup.Setup, self.w.home, w.valid)
        self.w.begin()
        self.stops("not finished yet", self.w.plan)

    def test_app_id_answer_lost(self):
        s = self.w.service
        self.w.begin()
        s.faults["addAppId"] = "lost"
        with self.assertRaises(portal.PortalError):
            self.w.run()
        self.assertIn("continuum check", self.w.run())
        self.assertEqual(s.count("addAppId"), 1)
        self.assertEqual(self.w.setup.check_again(self.w.account), ([NAMES[0]], []))
        self.assertIn("Restart", self.w.run())
        self.assertEqual(s.count("addAppId"), 4)

    def test_app_id_never_arrived(self):
        s = self.w.service
        self.w.begin()
        s.faults["addAppId"] = timeout()
        with self.assertRaises(portal.PortalError):
            self.w.run()
        for _ in range(3):
            self.assertIn("continuum check", self.w.run())
            self.assertEqual(self.w.setup.check_again(self.w.account), ([], [NAMES[0]]))
        self.w.setup.cancel()
        self.stops("continuum check", self.w.plan)
        self.assertEqual(s.count("addAppId"), 1)
        s.apps[NAMES[0]] = set()        # Much later.
        self.assertEqual(self.w.setup.check_again(self.w.account), ([NAMES[0]], []))
        self.assertNotIn("app-id:" + NAMES[0], self.w.begin())

    def test_app_id_certainly_not_sent(self):
        s = self.w.service
        self.w.begin()
        for fault in (no_connection(), portal.HeadersUnavailable("no"), portal.PortalError("taken", 35)):
            s.faults["addAppId"] = fault
            with self.assertRaises(ledger.NotSent):
                self.w.run()
        self.assertIn("Restart", self.w.run())
        self.assertEqual(s.count("addAppId"), 7)

    def test_app_id_ran_out_in_between(self):
        s = self.w.service
        s.apps[NAMES[1]] = set()
        self.w.begin()
        del s.apps[NAMES[1]]
        self.assertIn("ran out", self.w.run())

    def test_other_requests_are_asked_once(self):
        for endpoint in ("submitDevelopmentCSR", "addDevice", "addApplicationGroup"):
            for fault in ("lost", timeout()):
                with self.subTest(endpoint=endpoint, fault=str(fault)):
                    self.w.setup.close()
                    self.w = World()
                    s = self.w.service
                    self.w.begin()
                    s.faults[endpoint] = fault
                    with self.assertRaises(portal.PortalError):
                        self.w.run()
                    self.assertIn("Restart" if fault == "lost" else "not sent again", self.w.run())
                    self.assertEqual(s.count(endpoint), 1)
            self.w.setup.close()
            self.w = World()
            self.w.begin()
            self.w.service.faults[endpoint] = no_connection()
            with self.assertRaises(portal.PortalError):
                self.w.run()
            self.assertIn("Restart", self.w.run())

    def test_no_room_for_a_certificate(self):
        other = w.issue(w.helpers_key().public_key())
        self.w.service.certs = [(other, "a"), (other, "b")]
        self.w.begin()
        self.assertIn("never deletes one", self.w.run())
        self.assertEqual(self.w.service.count("addAppId"), 0)

    def test_an_upload_can_fail_without_a_restart(self):
        d = self.w.device
        self.w.begin()
        d.faults = {"upload": True}
        with self.assertRaises(services.ServiceError):
            self.w.run()
        d.faults = {"damage": True}
        self.assertIn("received something else", self.w.run())
        d.faults = {"open": True}
        self.assertIn("Nothing was installed", self.w.run())
        self.assertEqual((d.installs, d.boots), (0, 1))
        self.assertIn("Restart", self.w.run())
        self.assertEqual((d.installs, len([f for f in d.files if services.STAGING in f])), (1, 1))

    def test_install_answer_lost(self):
        d = self.w.device
        for fault, there in {"lost": True, "never": False, "refuse": False}.items():
            with self.subTest(fault=fault):
                self.w.setup.close()
                self.w = World()
                d = self.w.device
                self.w.begin()
                d.faults = {fault: True}
                self.assertIn("Restart", self.w.run())
                for _ in range(3):
                    self.assertIn("Restart", self.w.run())
                self.stops("can't be cancelled", self.w.setup.cancel)
                self.stops("not on the iPhone yet", self.w.setup.opened, True)
                self.assertEqual(d.installs, 1)
                d.restart()
                if there:
                    self.assertEqual(self.w.run(), HOST)
                else:
                    self.assertIn("was not installed", self.w.run())
                    self.assertEqual(self.w.begin(), ["method"])
                    self.w.run()
                    d.restart()
                    self.assertEqual(self.w.run(), HOST)
                    self.assertEqual((d.installs, self.w.service.count("addAppId")), (2, 4))

    def test_closed_right_before_the_request(self):
        self.w.begin()
        kept, sent = w.Conn.send, []
        w.Conn.send = lambda c, r: sent.append(json.loads(files.read(self.w.setup.journal.path))["attempt"]) or (_ for _ in ()).throw(KeyboardInterrupt())
        try:
            with self.assertRaises(KeyboardInterrupt):
                self.w.run()
        finally:
            w.Conn.send = kept
        self.assertEqual((sent[0]["dispatched"], sent[0]["boot"]), (True, "boot-1"))
        self.assertIn("Restart", self.w.run())
        self.assertEqual(self.w.device.installs, 0)

    def test_something_else_is_there_afterwards(self):
        d, other = self.w.device, w.issue(w.helpers_key().public_key())
        self.w.service.certs.append((other, "other"))
        self.w.begin()
        self.w.run()
        d.restart()
        d.apps[HOST][phone.MARKER]["certificate"] = hashlib.sha256(other).hexdigest()
        self.assertIn("neither the old nor the new", self.w.run())
        del d.apps[HOST][phone.MARKER]
        self.assertIn("neither the old nor the new", self.w.run())

    def test_the_same_phone_and_account(self):
        self.w.begin()
        self.w.device.udid = "other"
        self.assertIn("another iPhone", self.w.run())
        self.w.device.udid = w.UDID
        self.w.service.team = "OTHER"
        self.assertIn("another Apple ID", self.w.run())
        self.w.service.team = TEAM
        self.w.device.apps[NAMES[1]] = {"CFBundleIdentifier": NAMES[1]}
        self.assertIn("has the name", self.w.run())
        self.assertEqual(self.w.service.count("addAppId"), 0)

    def test_a_dispatched_install_knows_its_start(self):
        self.w.begin()
        self.w.setup.journal.update(dispatched=True)
        self.stops("installation is damaged", self.w.start)

    def test_time_runs_out(self):
        self.w.begin()
        Clock.shift = 31 * DAY
        self.assertIn("old key list", self.w.run())

    def test_settings_that_cannot_be_read_are_kept(self):
        self.w.begin()
        self.w.run()
        self.w.device.restart()
        path = "/" + HOST + phone.PREFERENCES
        self.w.device.files[path] = b"?"
        self.assertIn("left alone", self.w.run())
        self.assertEqual(self.w.device.files[path], b"?")
        self.w.device.files[path] = plistlib.dumps({"kept": 1})
        self.assertEqual(self.w.run(), HOST)
        self.assertEqual(plistlib.loads(self.w.device.files[path])["kept"], 1)


class Repair(Case):
    def setUp(self):
        super().setUp()
        self.w.installed()
        self.s, self.d = self.w.service, self.w.device
        self.first = dict(self.d.apps[HOST])
        Clock.shift = 8 * DAY           # Expired.
        self.w.keys, self.w.manifest = w.key_list(epoch=2), w.release(w.manifest(self.w.package, sequence=6))
        self.s.calls.clear()

    def test_an_expired_copy_opens_again(self):
        self.assertLess(self.w.phone.read().copies()[0][0].until, files.now())
        self.assertEqual(self.w.begin(setup.RENEW), ["method"])
        self.assertEqual(self.w.run(), HOST)
        self.w.setup.opened(True)
        self.assertGreater(self.w.phone.read().copies()[0][0].until, files.now() + 6 * DAY)
        self.assertEqual((self.d.installs, self.d.apps[HOST]), (1, self.first))
        self.assertEqual(self.s.count("addAppId") + self.s.count("submitDevelopmentCSR"), 0)

    def test_expired_app_ids_are_the_same_again(self):
        self.s.apps.clear()
        self.assertEqual(self.w.begin(setup.RENEW), ["app-id:" + n for n in NAMES] + ["method"])
        self.assertEqual(self.w.run(), HOST)
        self.assertEqual(sorted(self.s.apps), sorted(NAMES))

    def test_renewing_does_not_need_the_key(self):
        os.remove(state.mine("signing-key.der"))
        self.w.begin(setup.RENEW)
        self.assertEqual(self.w.run(), HOST)
        self.assertEqual(self.s.count("submitDevelopmentCSR"), 0)

    def test_a_permission_the_phone_did_not_keep(self):
        self.w.begin(setup.RENEW)
        kept, services.install_profile = services.install_profile, lambda s, data: None
        try:
            self.assertIn("didn't take the new permission", self.w.run())
        finally:
            services.install_profile = kept
        self.assertEqual(self.w.run(), HOST)

    def test_renewing_stopped_halfway(self):
        self.w.begin(setup.RENEW)
        kept, times = services.install_profile, []

        def once(s, data):
            if times:
                raise services.ServiceError("the connection closed")
            times.append(1)
            kept(s, data)
        services.install_profile = once
        try:
            with self.assertRaises(services.ServiceError):
                self.w.run()
        finally:
            services.install_profile = kept
        self.assertEqual(self.w.run(), HOST)

    def test_in_place(self):
        self.assertEqual(self.w.begin(setup.REPAIR), ["data", "method"])
        self.assertIn("Restart", self.w.run())
        self.d.restart()
        self.assertEqual(self.w.run(), HOST)
        self.assertEqual((self.d.installs, len(self.d.apps), self.s.count("addAppId")), (2, 1, 0))
        copy = self.w.phone.read().copies()[0][0]
        self.assertEqual((copy.bundles, copy.group, copy.sequence), (self.first[phone.MARKER]["bundles"], self.first[phone.MARKER]["group"], 6))
        self.w.setup.opened(False)
        self.assertEqual(self.w.setup.journal.record["attempt"]["phase"], journal.NEEDS_REPAIR)
        self.w.begin(setup.REPAIR)

    def test_lost_key_means_another_certificate(self):
        os.remove(state.mine("signing-key.der"))
        self.assertEqual(self.w.begin(setup.REPAIR), ["data", "certificate", "method"])
        self.assertIn("Restart", self.w.run())
        self.d.restart()
        self.assertEqual(self.w.run(), HOST)
        self.assertEqual(self.s.count("submitDevelopmentCSR"), 1)

    def test_revoked_certificate(self):
        self.s.certs.clear()
        self.stops("--full", self.w.plan, setup.RENEW)
        self.assertEqual(self.w.begin(setup.REPAIR), ["data", "certificate", "method"])

    def test_not_installed_keeps_the_old_copy(self):
        self.w.begin(setup.REPAIR)
        self.d.faults = {"never": True}
        self.w.run()
        self.d.restart()
        self.assertIn("the copy you had is unchanged", self.w.run())
        self.assertEqual(self.d.apps[HOST], self.first)

    def test_stops_if_the_identity_is_not_certain(self):
        app = self.d.apps[HOST]
        marker = app[phone.MARKER]

        def changed(**values):
            self.d.apps[HOST] = dict(app, **{phone.MARKER: dict(marker, **values)})
        for values in ({"team": "OTHER"}, {"group": "group.other"}, {"bundles": dict(marker["bundles"], host="com.other.app")}, {"schema": 2},
                       {"bundles": dict(marker["bundles"], share="com.other.share")}, {"certificate": ""}, {"sequence": "5"}):
            changed(**values)
            for kind in (setup.RENEW, setup.REPAIR, setup.INSTALL):
                self.stops("can't be proven", self.w.plan, kind)
        changed(bundles={k: v for k, v in marker["bundles"].items() if k != "share"})
        self.stops("other parts", self.w.plan, setup.REPAIR)
        changed(bundles=dict(marker["bundles"], share=HOST + ".Other"))
        self.stops("other parts", self.w.plan, setup.REPAIR)
        changed(sequence=7)
        self.stops("is newer", self.w.plan, setup.REPAIR)
        self.d.apps[HOST] = {k: v for k, v in app.items() if k != phone.MARKER}
        self.stops("No copy", self.w.plan, setup.REPAIR)
        self.d.apps[HOST] = app
        self.stops("No copy", self.w.plan, setup.REPAIR, host="com.other.app")
        self.assertEqual([c for c in self.s.calls if not c.startswith("list")], [])

    def test_stops_for_another_account(self):
        self.s.team = "OTHER"
        self.stops("another Apple ID", self.w.plan, setup.REPAIR)
        self.stops("another Apple ID", self.w.plan, setup.RENEW)

    def test_more_than_one_copy(self):
        other = HOST + "2"
        m = self.first[phone.MARKER]
        self.d.apps[other] = dict(self.first, CFBundleIdentifier=other, Entitlements=dict(self.first["Entitlements"], **{
            "application-identifier": TEAM + "." + other}), **{phone.MARKER: dict(m, bundles={k: v.replace(HOST, other) for k, v in m["bundles"].items()})})
        self.stops("Name the one", self.w.plan, setup.REPAIR)
        self.assertEqual(self.w.plan(setup.REPAIR, host=HOST)[0]["target"]["bundles"]["host"], HOST)

    def test_the_copy_changed_in_the_meantime(self):
        self.w.begin(setup.REPAIR)
        self.d.apps[HOST] = dict(self.first, Path="/private/new")
        self.assertIn("changed in the meantime", self.w.run())
        self.assertEqual(self.d.installs, 1)

    def test_the_copy_changed_while_signing(self):
        for kind in (setup.RENEW, setup.REPAIR):
            self.d.apps[HOST] = self.first
            self.w.begin(kind)
            kept, known = self.s.downloadTeamProvisioningProfile, list(self.d.profiles)

            def change(body):
                self.d.apps[HOST] = dict(self.first, Path="/private/new")
                return kept(body)
            self.s.downloadTeamProvisioningProfile = change
            self.assertIn("changed in the meantime", self.w.run())
            self.s.downloadTeamProvisioningProfile = kept
            self.assertEqual((self.d.installs, self.d.profiles), (1, known))
            self.w.setup.cancel()


class Shared(Case):
    """The record that Continuum's own updates use too."""

    def test_an_update_keeps_its_places(self):
        l, now = self.w.setup.ledger, files.to_swift(files.now())
        plan = {"flow": "update", "attempt": "6F9619FF-8B86-D011-B42D-00CF4FC964FF", "release": {"sequence": 5, "digest": "d", "publisher": "p"},
                "team": TEAM, "identifiers": ["com.u.%d" % n for n in range(4)]}
        l._save(lambda r: r["plans"].append(plan))
        self.w.service.apps = {"x.%d" % n: set() for n in range(3)}
        self.stops("no App IDs left", self.w.plan)
        l._save(lambda r: r["found"].append({"team": TEAM, "identifier": "com.u.0", "seenAt": now}))
        self.w.service.apps = {"x.0": set(), "x.1": set(), "com.u.0": set()}
        self.w.begin()
        self.w.start()
        self.assertEqual([p["flow"] for p in self.w.setup.ledger.record["plans"]], ["update", "bootstrap"])
        self.w.setup.cancel()
        self.assertEqual(self.w.setup.ledger.record["plans"], [plan])

    def test_an_open_request_of_the_app(self):
        now = files.to_swift(files.now())
        self.w.setup.ledger._save(lambda r: r["requests"].append({"team": TEAM, "identifier": NAMES[2].upper(), "askedAt": now, "state": "unknown", "checks": 0}))
        self.stops("continuum check", self.w.plan)

    def test_lists_that_prove_nothing(self):
        self.w.begin()
        l, a, now = self.w.setup.ledger, self.w.setup.attempt(), files.now()
        never = lambda i: self.fail("asked")
        list_ = lambda age, *names: ledger.Portal(TEAM, now - age, names, 9)
        self.stops("not up to date", l.register, NAMES[0], a["id"], TEAM, [], now, list_(301), never)
        self.stops("not up to date", l.register, NAMES[0], a["id"], TEAM, [], now, list_(-1), never)
        self.stops("not up to date", l.register, NAMES[0], a["id"], TEAM, [], now, list_(0, "a", "A"), never)
        self.stops("hasn't confirmed", l.register, "com.not.planned", a["id"], TEAM, [], now, list_(0), never)
        self.stops("no App IDs left", l.register, NAMES[0], a["id"], TEAM, NAMES, now, ledger.Portal(TEAM, now, [], 3), never)
        self.assertFalse(l.register(NAMES[0], a["id"], TEAM, [], now, list_(0), lambda i: None))
        self.stops("not up to date", l.register, NAMES[1], a["id"], TEAM, [], now, list_(0), never)     # Places may have changed since.
        self.stops("not up to date", l.check_requests, ledger.Portal(TEAM, now + 1, [NAMES[0]], 9), now + 302)
        self.stops("not up to date", l.check_requests, list_(0, NAMES[0]), now)         # From before it was asked for.
        self.assertEqual(l.check_requests(ledger.Portal(TEAM, now + 1, [NAMES[0]], 9), now + 1), [NAMES[0]])
        self.stops("not up to date", l.register, NAMES[1], a["id"], TEAM, [], now + 2, ledger.Portal(TEAM, now + 1, [], 9), never)

    def test_a_damaged_record_is_not_an_empty_one(self):
        self.w.begin()
        for name, text in (("account.json", "App IDs is damaged"), ("attempt.json", "installation is damaged")):
            path = os.path.join(self.w.home, name)
            good = files.read(path)
            for bad in (b"", b"{}", good[:-1], good.replace(b'"schema": 1', b'"schema": 2', 1), good.replace(b'{"', b'{"schema": 1, "', 1)):
                files.write(path, bad)
                self.stops(text, self.w.start)
                self.assertEqual(files.read(path), bad)
            files.write(path, good)
        self.w.start()


class Program(Case):
    """The commands, as the user types them."""

    def setUp(self):
        super().setUp()
        self.w.setup.close()
        self.said, self.answers = [], ["yes"] * 9
        for name, data in (("keys.json", self.w.keys), ("release.json", self.w.manifest)):
            with open(os.path.join(self.w.home, name), "wb") as f:
                f.write(data)
        umask = os.umask(0)
        os.umask(umask)
        self.addCleanup(os.umask, umask)
        for where, name, value in ((program, "folder", lambda: self.w.home), (program, "say", self.said.append), (program, "status", lambda *a: None),
                                   (link, "on_wifi", lambda status: self.w.phone), (apple, "sign_in", lambda *a: self.w.account),
                                   (trust, "ROOT_KEYS", w.ROOTS), (builtins, "input", lambda text: self.answers.pop(0)), (program.getpass, "getpass", lambda text: "")):
            self.addCleanup(setattr, where, name, getattr(where, name))
            setattr(where, name, value)

    def command(self, *words):
        program.main([*words, "--release", self.w.home])

    def test_install_continue_repair(self):
        self.stops("Restart", self.command, "install")
        self.assertIn("- Apple will be asked for the App ID %s." % HOST, self.said)
        self.stops("Restart", self.command, "continue")
        self.w.device.restart()
        self.command("continue")
        self.assertEqual(self.said[-1], "Done.")
        self.command("repair")
        self.assertEqual(self.said[-1], "Done.")
        self.assertEqual(self.w.device.installs, 1)
        self.answers = ["x", "yes", "no"]
        self.command("repair")
        self.assertIn("repair --full", self.said[-1])
        self.answers = ["yes"] * 9
        self.stops("Restart", self.command, "repair", "--full")

    def test_no_check_cancel(self):
        self.answers = ["someone", "no"]
        self.stops("Nothing was changed", self.command, "install")
        self.stops("Nothing is waiting", self.command, "continue")
        self.answers = ["yes"] * 9
        self.w.service.faults["addAppId"] = timeout()
        with self.assertRaises(portal.PortalError):
            self.command("install")
        self.command("check")
        self.assertEqual(self.said[-2:], ["Not confirmed yet: " + HOST, "Nothing was sent again."])
        self.command("cancel")
        self.assertEqual(self.w.device.installs, 0)

    def test_older_ios_needs_a_file_once(self):
        self.stops("can't be paired without a computer", link.pair, self.said.append, "26.4")
        self.stops("lockdown", link.pair_with_file, plistlib.dumps({"HostID": "x"}))
        link.pair_with_file(self.w.record.remote_only_xml())
        self.assertEqual(link.record().host.identifier, self.w.record.host.identifier)

    def test_a_code_is_not_a_choice(self):
        ways = [("again", "Send the code again")]
        self.answers = ["000001", "1", "123456"]
        self.assertEqual([program.ask_code("", ways) for _ in range(3)], ["000001", "again", "123456"])


class Borders(Case):
    def test_who_may_be_talked_to(self):
        apple.restrict()
        c, sent = gsa.http_client(), []
        kept, http.Client._send = http.Client._send, lambda self, *a: sent.append(a) or (_ for _ in ()).throw(w.Lost())
        try:
            for url, headers in {"http://gsa.apple.com/": {}, "https://apple.com.evil.example/": {}, "https://evil.example/": {},
                                 "https://gsa.apple.com:8443/": {}, "https://raw.githubusercontent.com/x": {},
                                 "https://ani.sidestore.io/": {"x-apple-gs-token": "secret"}}.items():
                with self.assertRaises(http.HttpError):
                    c.request("GET", url, headers=headers)
            self.assertEqual(sent, [])
            for url in ("https://gsa.apple.com/", "https://ani.sidestore.io/v3"):
                with self.assertRaises(w.Lost):
                    c.request("GET", url)
            # Nobody can send it somewhere else.
            http.Client._send = lambda self, *a: sent.append(a) or types.SimpleNamespace(
                status=302, headers=http.Headers({"Location": "https://gsa.apple.com/2"}), read=lambda: b"", close=lambda: None)
            with self.assertRaises(http.HttpError):
                c.request("GET", "https://gsa.apple.com/1")
            anisette.refresh_routes()
            anisette.refresh(failed=True)
            self.assertEqual(len(sent), 3)
        finally:
            http.Client._send = kept
        state.write_private(state.path("settings.json"), json.dumps({"anisette": "http://evil.example"}).encode())
        self.assertEqual(list(anisette.attempts()), list(apple.ANISETTE))
        self.assertEqual(http.DNS_SERVERS, ())

    def test_only_these_errors_prove_that_nothing_was_sent(self):
        self.assertTrue(apple.never_sent(no_connection()))
        e = portal.PortalError("x")
        e.__cause__ = socket.gaierror()
        self.assertTrue(apple.never_sent(e))
        for e in (timeout(), portal.PortalError("HTTP 500"), portal.PortalError("x", 1100), ConnectionResetError(), OSError()):
            self.assertFalse(apple.never_sent(e))

    def test_switched_off(self):
        import continuum_setup
        continuum_setup.LIVE = False
        try:
            self.stops("test build", lambda: self.w.phone)
            self.stops("test build", apple.sign_in, "a", "b", None, None)
            for command in ("install", "repair", "continue", "check", "cancel", "pair"):
                self.stops("test build", program.main, [command])
        finally:
            continuum_setup.LIVE = True


if __name__ == "__main__":
    unittest.main()

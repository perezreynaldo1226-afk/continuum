import _thread
import base64
import builtins
import hashlib
import io
import json
import os
import plistlib
import shutil
import socket
import subprocess
import sys
import threading
import time
import types
import unittest
import warnings
import zipfile
import zlib
from http import client

import world as w
from world import BASE, DAY, TEAM, Clock, World

from baristore import ashell, awake, http, state
from baristore.apple import anisette, gsa, portal
from baristore.device import services
from baristore.pairing import flow
from baristore.sign import bundle, codesign, p12
from continuum_setup import __main__ as program
import continuum_setup
from continuum_setup import Stop, apple, files, link, journal, ledger, package, phone, probe, setup, trust, verify

HOST = "%s.%s" % (BASE, TEAM)
NAMES = [HOST + s for _, s in w.PARTS.values()]


def no_connection():
    return w.NotWritten("developer services: refused")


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
        self.assertEqual(trust.ROOT_KEYS, {"root-1": bytes.fromhex("b77c3888b342c57955bc3285fbbff813e87d77e19b376a4a4164c23bc1d6d8d3")})     # Disposable: the owner's one root key.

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


class ImportCertificate(Case):
    """A certificate the account still lists, from a .p12 exported where it was made: BariStore's open_p12 and Portal.adopt."""

    def p12(self, listed=True, password="made-up-7"):
        from baristore import crypto
        from cryptography.hazmat.primitives.serialization import load_der_private_key
        key = crypto.rsa_generate()
        cert = w.issue(load_der_private_key(crypto.rsa_to_der(key), None).public_key())
        if listed:
            self.w.service.certs.append((cert, "MACHINE-1"))
        return p12.pkcs12(cert, key, password, "Exported"), cert

    def key_file(self):
        return os.path.join(os.environ["BARISTORE_HOME"], "signing-key.der")

    def test_a_listed_one_becomes_continuums(self):
        data, cert = self.p12()
        team, before = self.w.team, len(self.w.service.calls)
        self.assertIsNone(self.w.account.import_certificate(team, data, "made-up-7"))
        self.assertEqual(self.w.service.calls[before:], ["listAllDevelopmentCerts"])          # Only read at Apple.
        found = self.w.account.own_certificate(team)
        self.assertEqual((found["der"], found["machine"]), (cert, "MACHINE-1"))
        self.assertEqual(oct(os.stat(self.key_file()).st_mode & 0o777), "0o600")

    def test_never_over_a_key_that_is_here(self):
        portal.load_or_create_key()
        kept = open(self.key_file(), "rb").read()
        data, _ = self.p12()
        team, before = self.w.team, len(self.w.service.calls)
        self.stops("never replaced", self.w.account.import_certificate, team, data, "made-up-7")
        self.assertEqual(open(self.key_file(), "rb").read(), kept)
        self.assertEqual(self.w.service.calls[before:], [])

    def test_never_over_anything_with_the_name(self):
        """A damaged key file, a link that leads nowhere, and one that appears while the file is opened: each is left as it is."""
        data, _ = self.p12()
        for make in ("damaged", "link", "meanwhile"):
            with self.subTest(make=make):
                path, real = self.key_file(), p12.open_p12
                os.makedirs(os.path.dirname(path), exist_ok=True)
                if make == "damaged":
                    files.write(path, b"not a key")
                elif make == "link":
                    os.symlink(os.path.join(os.path.dirname(path), "nowhere"), path)
                else:
                    p12.open_p12 = lambda *a: (files.write(path, b"another"), real(*a))[1]
                try:
                    self.stops("has a signing key here already" if make != "meanwhile" else "appeared here meanwhile",
                               self.w.account.import_certificate, self.w.team, data, "made-up-7")
                finally:
                    p12.open_p12 = real
                if make == "link":
                    self.assertTrue(os.path.islink(path) and not os.path.exists(path))
                else:
                    self.assertEqual(open(path, "rb").read(), b"not a key" if make == "damaged" else b"another")
                self.assertEqual([n for n in os.listdir(os.path.dirname(path)) if n.endswith(".tmp")], [])
                os.remove(path)

    def test_only_a_certificate_that_works_now(self):
        from baristore import crypto
        from cryptography.hazmat.primitives.serialization import load_der_private_key
        key, other = crypto.rsa_generate(), crypto.rsa_generate()
        for cert, text in ((w.issue(load_der_private_key(crypto.rsa_to_der(key), None).public_key(), days=1), "isn't valid now"),
                           (w.issue(load_der_private_key(crypto.rsa_to_der(other), None).public_key()), "P12Error")):    # BariStore's open_p12 refuses first.
            with self.subTest(text=text):
                w.Clock.shift = 2 * DAY if text == "isn't valid now" else 0
                self.addCleanup(setattr, w.Clock, "shift", 0)
                self.w.service.certs.append((cert, "MACHINE-1"))
                with self.assertRaises(Stop) as e:
                    self.w.account.import_certificate(self.w.team, p12.pkcs12(cert, key, "made-up-7", "Exported"), "made-up-7")
                self.assertIn(text, str(e.exception))
                self.assertFalse(os.path.lexists(self.key_file()))

    def test_not_while_the_account_has_a_plan(self):
        data, _ = self.p12()
        self.w.begin()
        self.w.setup.journal._save(lambda record: record.update(attempt=None, asked={}))      # The journal alone looks finished.
        self.assertTrue(self.w.setup.ledger.record["plans"])
        self.stops("isn't finished", self.w.setup.import_certificate, self.w.account, self.w.team, data, "made-up-7")
        self.assertFalse(os.path.lexists(self.key_file()))

    def test_not_while_an_installation_is_open(self):
        data, _ = self.p12()
        self.w.begin()
        self.stops("isn't finished", self.w.setup.import_certificate, self.w.account, self.w.team, data, "made-up-7")
        self.assertFalse(os.path.lexists(self.key_file()))

    def test_refusals_change_nothing_and_say_no_password(self):
        for data, password, text in ((self.p12(listed=False)[0], "made-up-7", "doesn't list that certificate"), (self.p12()[0], "wrong-one-9", "P12Error"),
                                     (b"not a certificate", "made-up-7", "isn't a certificate file")):
            with self.assertRaises(Stop) as e:
                self.w.account.import_certificate(self.w.team, data, password)
            self.assertIn(text, str(e.exception))
            self.assertNotIn(password, str(e.exception))
            self.assertFalse(os.path.exists(self.key_file()))

    def test_behind_the_switch(self):
        data, _ = self.p12()
        continuum_setup.LIVE = False
        try:
            self.stops("test build", self.w.account.import_certificate, self.w.team, data, "made-up-7")
        finally:
            continuum_setup.LIVE = True
        self.assertFalse(os.path.exists(self.key_file()))


class Install(Case):
    def test_registering_the_iphone_is_its_own_agreement(self):
        attempt, asked = self.w.plan()
        said = dict(asked)["device"]
        self.assertIn("register this iPhone (iPhone16,2, iOS 27.2 (24C100), its number ending in %s)" % w.UDID[-8:], said)
        self.assertNotIn(w.UDID[:-8], said)
        self.stops("Nothing was changed", self.w.setup.begin, attempt, [code for code, _ in asked if code != "device"])
        self.assertEqual(self.w.service.count("addDevice"), 0)

    def test_an_iphone_apple_forgot_after_the_plan_isnt_registered(self):
        self.w.service.devices.append(w.UDID)
        self.assertNotIn("device", self.w.begin())
        self.w.service.devices.clear()
        self.assertIn("registering it wasn't agreed to", self.w.run())
        self.assertEqual(self.w.service.count("addDevice"), 0)

    def test_an_iphone_apple_knows_is_not_asked_about(self):
        self.w.service.devices.append(w.UDID)
        self.assertNotIn("device", self.w.begin())
        self.w.run()
        self.assertEqual(self.w.service.count("addDevice"), 0)

    def test_an_app_id_made_before_is_not_given_the_group(self):
        """Apple gives an App ID the groups it is sent in place of those it has, and those can't be read for sure."""
        s = self.w.service
        attempt, asked = self.w.plan()
        s.apps[NAMES[0]] = {"group.example.other"}
        attempt["register"].remove(NAMES[0])
        self.w.setup.begin(attempt, [code for code, _ in asked])
        self.assertIn("can't be read for sure", self.w.run())
        self.assertEqual([s.count(e) for e in ("updateAppId", "assignApplicationGroupToAppId")], [0, 0])
        self.assertEqual(s.apps[NAMES[0]], {"group.example.other"})

    def test_an_app_id_that_appeared_after_the_plan_is_not_given_the_group(self):
        """Missing when planned is no proof that this attempt made it: its profile may be empty only because it is out of date."""
        s = self.w.service
        self.w.begin()
        s.apps[NAMES[0]] = set()                    # From anywhere, after the plan, before it was asked for.
        self.assertIn("can't be read for sure", self.w.run())
        self.assertEqual([s.count(e) for e in ("updateAppId", "assignApplicationGroupToAppId")], [0, 0])
        self.assertNotIn(NAMES[0], self.w.setup.journal.record["attempt"].get("made", {}))

    def test_only_apples_answer_for_this_identifier_is_proof(self):
        s = self.w.service
        made = s.addAppId
        for answer in ({}, {"appId": {"appIdId": "", "identifier": NAMES[0]}}, {"appId": {"appIdId": "id-x", "identifier": "other.app"}},
                       {"appId": {"appIdId": "id-" + NAMES[0], "identifier": "other.app"}}):
            with self.subTest(answer=answer):
                self.w.setup.close()
                self.w = World()
                s = self.w.service
                made = s.addAppId
                s.addAppId = lambda body, made=made, answer=answer: (made(body), answer)[1] if body["identifier"] == NAMES[0] else made(body)
                self.w.begin()
                self.assertIn("can't be read for sure", self.w.run())
                self.assertEqual(s.count("assignApplicationGroupToAppId"), 0)

    def test_a_new_app_id_with_groups_already_stops(self):
        s = self.w.service
        made = s.addAppId

        def with_a_group(body):
            r = made(body)
            s.apps[body["identifier"]] = {"group.listed.nowhere"}
            return r
        s.addAppId = with_a_group
        self.w.begin()
        self.assertIn("has app groups already", self.w.run())
        self.assertEqual([s.count(e) for e in ("updateAppId", "assignApplicationGroupToAppId")], [0, 0])

    def test_a_group_listed_twice_stops(self):
        s = self.w.service
        listed = s.listApplicationGroups
        s.listApplicationGroups = lambda body: (lambda r: dict(r, applicationGroupList=r["applicationGroupList"] * 2))(listed(body))
        self.w.begin()
        self.assertIn("can't be read for sure", self.w.run())
        self.assertEqual(s.count("assignApplicationGroupToAppId"), 0)

    def test_each_group_request_is_asked_once(self):
        """Done but unanswered: found, and the next App ID goes on. Unclear: looked for, not there, and not sent again."""
        for endpoint in ("updateAppId", "assignApplicationGroupToAppId"):
            for fault in ("lost", timeout()):
                with self.subTest(endpoint=endpoint, fault=str(fault)):
                    self.w.setup.close()
                    self.w = World()
                    s = self.w.service
                    self.w.begin()
                    s.faults[endpoint] = fault
                    with self.assertRaises(portal.PortalError):
                        self.w.run()
                    said = self.w.run()
                    if fault == "lost":
                        self.assertNotIn("not sent again", said)
                        self.assertEqual(s.count(endpoint), len(NAMES))
                        self.assertTrue(all(s.apps[n] == {setup.GROUP + TEAM} for n in NAMES))
                    else:
                        self.assertIn("not sent again", said)
                        self.assertEqual(s.count(endpoint), 1)

    def test_an_unagreed_device_stops_before_the_certificate(self):
        s = self.w.service
        s.devices.append(w.UDID)
        self.assertNotIn("device", self.w.begin())
        s.devices.clear()
        self.assertIn("registering it wasn't agreed to", self.w.run())
        self.assertEqual([s.count(e) for e in ("submitDevelopmentCSR", "addDevice", "addAppId")], [0, 0, 0])

    def test_from_nothing(self):
        asked = self.w.begin()
        self.assertEqual(asked, ["certificate", "device"] + ["app-id:" + n for n in NAMES] + ["exclusive", "method"])
        self.assertIn("Restart your iPhone", self.w.run())
        self.assertIn("still be working", self.w.run())
        self.w.device.restart()
        s, d = self.w.service, self.w.device
        on_phone = next(v for k, v in d.files.items() if k.startswith(services.STAGING))
        d.files[services.STAGING + "/" + phone.PREFIX + "of-another.ipa"] = b"kept"
        d.files["/%s/Documents/mine.mobiledevicepairing" % HOST] = b"mine"
        name = self.w.run()
        # What Continuum needs to renew itself: one new file for the user to choose, and nothing else.
        self.assertEqual(d.files["/%s/Documents/%s" % (HOST, name)], self.w.record.remote_only_xml())
        self.assertNotIn(b"peer_", self.w.record.remote_only_xml())
        self.assertEqual(self.w.run(), name)
        self.assertIn("/%s/Documents/%s" % (HOST, name), d.files)
        self.w.setup.opened(True, self.w.phone)
        self.assertEqual(sorted(d.files.values()), [b"kept", b"mine"])
        self.assertEqual([s.count(e) for e in ("addAppId", "submitDevelopmentCSR", "addDevice", "addApplicationGroup")], [4, 1, 1, 1])
        self.assertEqual((d.installs, list(d.apps)), (1, [HOST]))
        self.assertEqual(self.w.setup.journal.record["attempt"]["phase"], journal.OPENED)
        self.assertFalse([f for f in os.listdir(self.w.home) if f.startswith("staged")])
        copy = self.w.phone.read().copies()[0][0]
        self.assertEqual((copy.team, copy.bundles), (TEAM, dict(zip(w.PARTS, NAMES))))
        path = os.path.join(self.w.home, "copy.ipa")
        with open(path, "wb") as f:
            f.write(on_phone)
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
        d.extensions = [{"CFBundleIdentifier": NAMES[1]}]
        self.stops("has the name", self.w.plan)
        d.extensions = []
        s.apps = {"x.%d" % n: set() for n in range(7)}
        self.stops("no App IDs left", self.w.plan)
        s.apps, d.os = {}, "16.0"
        self.stops("not tried on iOS 16.0", self.w.plan)
        self.stops("needs iOS 17.0", self.w.setup.plan, setup.INSTALL, setup.COMPUTER, self.w.keys, self.w.manifest, self.w.account, self.w.team, self.w.phone)
        d.os, d.build = "27.2", "24C101"
        self.stops("(24C101) yet", self.w.plan)
        good = d.properties()
        for name in set(good) - {"ProductType"}:
            d.properties = lambda: {k: v for k, v in good.items() if k != name}
            self.stops("which start", self.w.plan)
        d.build = "24C100"
        for model in (None, "iPhone 16 of Someone"):          # Optional, and only Apple's kind of name.
            d.properties = lambda: dict({k: v for k, v in good.items() if k != "ProductType"}, BuildVersion="24C100",
                                        **({} if model is None else {"ProductType": model}))
            self.assertIn("register this iPhone (iPhone, iOS", dict(self.w.plan()[1])["device"])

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
        # Found, but which request made it isn't known: its groups aren't changed (they would be replaced).
        self.assertIn("can't be read for sure", self.w.run())
        self.assertEqual([s.count(e) for e in ("addAppId", "updateAppId", "assignApplicationGroupToAppId")], [len(NAMES), 0, 0])   # Each once.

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
        for _ in range(2):
            s.faults["addAppId"] = no_connection()
            self.assertIn("Nothing was asked for", self.w.run())
        self.assertIn("Restart", self.w.run())
        self.assertEqual(s.count("addAppId"), 6)

    def test_a_refusal_proves_nothing(self):
        for fault in (portal.PortalError("taken", 35), portal.PortalError("full", 37), portal.HeadersUnavailable("no"), ConnectionRefusedError()):
            with self.subTest(fault=str(fault)):
                self.w.setup.close()
                self.w = World()
                self.w.begin()
                self.w.service.faults["addAppId"] = fault
                with self.assertRaises(type(fault)):
                    self.w.run()
                self.assertIn("continuum check", self.w.run())
                self.assertEqual(self.w.service.count("addAppId"), 1)

    def test_app_id_ran_out_in_between(self):
        s = self.w.service
        s.apps[NAMES[1]] = set()
        self.w.begin()
        del s.apps[NAMES[1]]
        self.assertIn("ran out", self.w.run())

    def test_not_while_a_prerequisite_waits(self):
        """prerequisites.py asked Apple and has no answer: Setup asks for nothing that could be the same."""
        folder = os.path.join(self.w.setup.journal.folder, journal.PREREQUISITES_FOLDER)
        os.makedirs(folder)
        files.write(os.path.join(folder, "attempt.json"), b'{"schema": 1, "attempt": null, "asked": {"device:x": 1}, "uploads": []}')
        self.stops("prerequisites look", self.w.plan)
        self.assertEqual([c for c in self.w.service.calls if c not in ("listTeams", "listAllDevelopmentCerts", "listAppIds", "listDevices")], [])

    def test_one_certificate_request_also_after_a_cancel(self):
        """Apple's answer to the request is lost and it doesn't list the certificate yet: a new attempt doesn't ask again."""
        s = self.w.service
        attempt, asked = self.w.plan()
        self.assertIn("one new signing certificate. This Apple ID has 0 that still work", dict(asked)["certificate"])
        self.w.setup.begin(attempt, [code for code, _ in asked])
        s.faults["submitDevelopmentCSR"] = timeout()
        with self.assertRaises(portal.PortalError):
            self.w.run()
        self.w.setup.cancel()
        self.assertIn("certificate", self.w.begin())
        self.assertIn("not sent again", self.w.run())
        self.assertEqual(s.count("submitDevelopmentCSR"), 1)
        self.assertNotIn("revokeDevelopmentCert", s.calls)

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
            self.assertIn("Nothing was asked for", self.w.run())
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
        d.faults = {"open": 5}
        self.assertIn("Nothing was installed", self.w.run())
        self.assertEqual((d.installs, d.boots), (0, 1))
        self.assertIn("Restart", self.w.run())
        self.assertEqual((d.installs, len([f for f in d.files if services.STAGING in f])), (1, 1))
        # The key is in it, so it does not stay. On the iPhone only until it can't be needed any more.
        self.assertFalse([f for f in os.listdir(self.w.home) if f.startswith("staged")])
        self.w.setup.tidy(self.w.phone)
        self.assertTrue([f for f in d.files if services.STAGING in f])
        d.restart()
        self.w.run()
        self.assertFalse([f for f in d.files if services.STAGING in f])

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
                self.stops("not on the iPhone yet", self.w.setup.opened, True, self.w.phone)
                self.assertEqual(d.installs, 1)
                d.restart()
                if there:
                    self.assertIn(".mobiledevicepairing", self.w.run())
                else:
                    self.assertIn("was not installed", self.w.run())
                    self.assertEqual(self.w.begin(), ["exclusive", "method"])
                    self.w.run()
                    d.restart()
                    self.assertIn(".mobiledevicepairing", self.w.run())
                    self.assertEqual((d.installs, self.w.service.count("addAppId")), (2, 4))

    def test_closed_right_before_the_request(self):
        self.w.begin()
        kept, sent = w.Conn.send, []
        w.Conn.send = lambda c, r: kept(c, r) if r["Command"] == "Browse" else sent.append(json.loads(files.read(self.w.setup.journal.path))["attempt"]) or (_ for _ in ()).throw(KeyboardInterrupt())
        try:
            with self.assertRaises(KeyboardInterrupt):
                self.w.run()
        finally:
            w.Conn.send = kept
        self.assertEqual((sent[0]["dispatched"], sent[0]["boot"]), (True, "boot-1"))
        self.assertIn("Restart", self.w.run())
        self.assertEqual(self.w.device.installs, 0)

    def test_something_else_is_there_afterwards(self):
        d = self.w.device
        other = w.issue(w.helpers_key().public_key())
        self.w.service.certs.append((other, "other"))
        self.w.begin()
        self.w.run()
        d.restart()
        good, extensions, profiles = d.apps[HOST], d.extensions, d.profiles
        d.extensions = []                   # The iPhone doesn't tell.
        self.assertIn("can't be proven whether", self.w.run())
        d.extensions, d.profiles = extensions, profiles[1:]
        self.assertIn("can't be proven whether", self.w.run())
        d.profiles = profiles[1:] + [w.profile(TEAM, HOST, [c for c, _ in self.w.service.certs], [w.UDID], [setup.GROUP + TEAM], 8)]
        self.assertIn("can't be proven whether", self.w.run())      # One that fits, but not the one that was installed.
        d.profiles = profiles
        d.apps[HOST][phone.MARKER]["certificate"] = hashlib.sha256(other).hexdigest()
        self.assertIn("can't be proven whether", self.w.run())
        del d.apps[HOST][phone.MARKER]
        self.assertIn("can't be proven whether", self.w.run())
        self.assertEqual(d.installs, 1)

    def test_the_same_phone_and_account(self):
        self.w.begin()
        self.w.device.udid = "other"
        self.assertIn("another iPhone", self.w.run())
        self.w.device.udid = w.UDID
        self.w.service.team = "OTHER"
        self.assertIn("another Apple ID", self.w.run())
        self.w.service.team = TEAM
        self.w.device.build = "24C101"
        self.assertIn("iOS was updated", self.w.run())
        self.w.device.build = w.BUILD
        self.w.device.apps["b.c"] = {"CFBundleIdentifier": "b.c", "Entitlements": {apple.GROUPS: [setup.GROUP + TEAM]}}
        self.assertIn("uses its storage", self.w.run())
        self.w.device.apps.clear()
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

    def test_a_pairing_that_arrives_damaged(self):
        self.w.begin()
        self.w.run()
        self.w.device.restart()
        kept, w.Afc.write_file = w.Afc.write_file, lambda afc, path, f, total: afc.device.files.update({afc._path(path): b"?"})
        try:
            self.assertIn("didn't arrive", self.w.run())
        finally:
            w.Afc.write_file = kept
        d = self.w.device
        bad = next(f for f in d.files if "Documents" in f)
        good = self.w.run()
        self.assertEqual(d.files["/%s/Documents/%s" % (HOST, good)], self.w.record.remote_only_xml())
        self.assertEqual(d.files[bad], b"?")            # Not written over.
        self.stops("there already", self.w.phone.give_pairing, HOST, [], lambda: bad.rsplit("/", 1)[1])
        self.assertEqual(d.files[bad], b"?")
        self.assertEqual(self.w.run(), good)
        part = self.w.setup.journal.new_pairing()
        d.files["/%s/Documents/%s" % (HOST, part)] = self.w.record.remote_only_xml()[:50]
        self.assertEqual(self.w.setup.opened(True, self.w.phone), [bad.rsplit("/", 1)[1]])
        self.assertEqual([f for f in d.files if "Documents" in f], [bad])

    def test_the_evidence_is_asked_for_every_time(self):
        """Also once the installation was confirmed: before the pairing is given, and before it is taken back."""
        self.w.begin()
        self.w.run()
        d = self.w.device
        d.restart()
        self.w.run()
        app, extensions, profiles, code = d.apps[HOST], d.extensions, d.profiles, d.code
        given = {f for f in d.files if "Documents" in f}
        other = w.profile(TEAM, HOST, [c for c, _ in self.w.service.certs], [w.UDID], [setup.GROUP + TEAM], 9)

        # All of it says another certificate, and that one could open it, too.
        fresh = w.issue(w.helpers_key().public_key())
        swapped = {i: dict(c, certificate=hashlib.sha256(fresh).hexdigest()) for i, c in code.items()}
        wider = [w.profile(TEAM, n, [fresh], [w.UDID], [setup.GROUP + TEAM], 9) for n in NAMES]
        marked = dict(app, **{phone.MARKER: dict(app[phone.MARKER], certificate=hashlib.sha256(fresh).hexdigest())})

        def changed(app=app, extensions=extensions, profiles=profiles, code=code, shift=0):
            d.apps, d.extensions, d.profiles, d.code, Clock.shift = {HOST: app} if app else {}, extensions, profiles, code, shift
        for what in ({"app": marked, "code": swapped, "profiles": profiles + wider}, {"app": None}, {"extensions": extensions[1:]}, {"profiles": profiles[1:] + [other]}, {"code": {}}, {"shift": 8 * DAY},
                     {"code": dict(code, **{NAMES[2]: dict(code[NAMES[2]], cdhash="0" * 40)})},
                     {"code": dict(code, **{NAMES[2]: dict(code[NAMES[2]], certificate="0" * 64)})},
                     {"app": dict(app, **{phone.MARKER: dict(app[phone.MARKER], digest="other")})}):
            changed(**what)
            with self.subTest(str(what)[:60]):
                self.stops("can't be proven", self.w.setup.settle, self.w.phone)
                self.stops("can't be proven", self.w.setup.opened, True, self.w.phone)
                self.assertEqual({f for f in d.files if "Documents" in f}, given)
        # Nothing is open any more, so the user can end it.
        self.assertEqual(["/%s/Documents/%s" % (HOST, n) for n in self.w.setup.cancel()], list(given))
        self.assertEqual(self.w.setup.journal.record["attempt"]["phase"], journal.NEEDS_REPAIR)
        changed()
        self.stops("on this iPhone already", self.w.plan)

    def test_forget(self):
        self.w.begin()
        self.stops("isn't finished", self.w.setup.check_nothing_waits)
        self.w.setup.cancel()
        self.w.setup.check_nothing_waits()
        self.w.setup.journal.new_upload()
        self.stops("isn't finished", self.w.setup.check_nothing_waits)
        self.w.setup.tidy(self.w.phone)
        self.w.setup.check_nothing_waits()


class Signed(Case):
    """What signing made is read back by code that did not sign it."""

    def setUp(self):
        super().setUp()
        self.w.begin()
        self.kept, self.saw = package.check_signed, []
        self.addCleanup(setattr, package, "check_signed", self.kept)
        self.w.device.faults = {"upload": True}

    def after(self, change):
        """Changes the signed package before it is checked. `change` gets and gives {name: bytes}."""
        def check(path, *more):
            self.kept(path, *more)
            with zipfile.ZipFile(path) as z:
                infos, inside = {i.filename: i for i in z.infolist()}, {n: z.read(n) for n in z.namelist()}
            inside = change(inside) or inside
            with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
                for name, data in inside.items():
                    info = zipfile.ZipInfo(name)
                    info.external_attr = infos[name].external_attr if name in infos else 0o100644 << 16
                    z.writestr(info, data)
            return self.kept(path, *more)
        package.check_signed = check
        return self.w.run()

    def test_any_change_is_found(self):
        app, share = "Payload/Continuum.app/", "Payload/Continuum.app/PlugIns/Share.appex/"
        w.make_package(self.w.package, more=[(app + "data.txt", b"data", 0o644)])
        self.w.setup.cancel()
        self.w.manifest = w.release(w.manifest(self.w.package, sequence=6))
        self.w.begin()

        def byte(name, at):
            def change(inside):
                data = bytearray(inside[name])
                data[at] ^= 1
                inside[name] = bytes(data)
            return change
        size = 0x8000
        for what in (byte(app + "host", 0x2000), byte(app + "host", size + 200), byte(app + "host", -4000), byte(share + "share", 0x1500), byte(app + "data.txt", 0),
                     byte(app + "Info.plist", -20), byte(app + "embedded.mobileprovision", 3), byte(app + "_CodeSignature/CodeResources", -30),
                     byte(app + "Frameworks/SideStoreApp.framework/ALTCertificate.p12", 50), byte(app + "Frameworks/SideStoreApp.framework/SideStoreApp", 0x3000),
                     lambda inside: inside.update({app + "more.txt": b"x"}), lambda inside: {k: v for k, v in inside.items() if k != app + "data.txt"},
                     lambda inside: inside.update({app + "Info.plist": inside[app + "Info.plist"] + b"\n"}),
                     lambda inside: inside.update({app + "share": inside[share + "share"]}),
                     lambda inside: inside.update({app + "host": inside[share + "share"]})):
            self.assertIn("Signing went wrong", self.after(what))
        self.assertEqual(self.w.device.files, {})

    def test_background_tasks_are_named_by_the_new_identifier_too(self):
        """BariStore keeps an app's task names and adds them with its new identifier: that, and nothing more, is its description."""
        names = [BASE + ".bgtask.*", BASE + ".refresh", "fixed.name"]
        w.make_package(self.w.package, tasks=names)
        self.w.setup.cancel()
        self.w.manifest = w.release(w.manifest(self.w.package, sequence=6))
        self.w.device.faults = {}
        self.w.begin()
        self.assertIn("after a restart", self.w.run())
        with zipfile.ZipFile(io.BytesIO(next(iter(self.w.device.files.values())))) as z:
            info = plistlib.loads(z.read("Payload/Continuum.app/Info.plist"))
        self.assertEqual(info["BGTaskSchedulerPermittedIdentifiers"], names + [HOST + ".bgtask.*", HOST + ".refresh"])

    def test_no_other_background_task(self):
        w.make_package(self.w.package, tasks=[BASE + ".refresh"])
        self.w.setup.cancel()
        self.w.manifest = w.release(w.manifest(self.w.package, sequence=6))
        self.w.device.faults = {}
        kept = bundle._follow_watch
        self.addCleanup(setattr, bundle, "_follow_watch", kept)

        def more(b, info, ids):
            kept(b, info, ids)
            if "BGTaskSchedulerPermittedIdentifiers" in info:
                info["BGTaskSchedulerPermittedIdentifiers"] = info["BGTaskSchedulerPermittedIdentifiers"] + ["other.task"]
            return True
        bundle._follow_watch = more
        self.w.begin()
        self.assertIn("Signing went wrong (a changed description)", self.w.run())

    def test_a_changed_program_alone(self):
        self.w.device.faults = {}
        self.w.run()
        own = self.w.account.own_certificate(self.w.team)
        path = os.path.join(self.w.home, "copy.ipa")
        with open(path, "wb") as f:
            f.write(next(iter(self.w.device.files.values())))
        with zipfile.ZipFile(path) as z:
            code = z.read("Payload/Continuum.app/host")
        self.assertEqual(verify.Signed(code, own).name, HOST)
        for at in (0x1800, 0x5000):
            self.stops("changed program", verify.Signed, code[:at] + bytes([code[at] ^ 1]) + code[at + 1:], own)

    def test_signed_with_something_else(self):
        """The signer itself puts in what it was not told."""
        kept, wrong = package.sign, {}
        self.addCleanup(setattr, package, "sign", kept)

        def sign(path, out, release, target, certificate, profiles, marker, status):
            profiles = {role: dict(q, **{k: change(q[k]) for k, change in wrong.items() if k != "marker"}) for role, q in profiles.items()}
            kept(path, out, release, target, certificate, profiles, wrong.get("marker", marker), status)
        package.sign = sign
        for text, change in {"missing permissions": {"entitlements": lambda e: dict(e, more=True)}, "another permission": {"data": lambda d: d + b" "},
                             "changed description": {"marker": {"schema": 1}}}.items():
            wrong.clear()
            wrong.update(change)
            self.assertIn(text, self.w.run())

    def test_signing_may_not_change_the_code(self):
        """Even if everything about it is signed correctly."""
        w.make_package(self.w.package, more=[("Payload/Continuum.app/data.txt", b"data", 0o644)])
        self.w.setup.cancel()
        self.w.manifest = w.release(w.manifest(self.w.package, sequence=6))
        self.w.begin()
        kept, extra = package.sign, {}

        def sign(path, *more):
            with zipfile.ZipFile(path) as z:
                inside = [(i, z.read(i)) for i in z.infolist()]
            other = os.path.join(self.w.home, "other.ipa")
            with zipfile.ZipFile(other, "w") as z:
                for info, data in inside:
                    z.writestr(info, change(data) if info.filename.endswith("/share") else extra.get(info.filename, data))
                for name in set(extra) - {i.filename for i, _ in inside}:
                    z.writestr(name, extra[name])
            kept(other, *more)
        package.sign = sign
        self.addCleanup(setattr, package, "sign", kept)
        for at in (24, 88, 400, 0x2000, 0x7FF0):
            change = lambda data: data[:at] + bytes([data[at] ^ 1]) + data[at + 1:]
            with self.subTest(at=at):
                self.assertIn("Signing went wrong", self.w.run())
        change = lambda data: data
        for name in ("data.txt", "more.txt"):
            extra.clear()
            extra["Payload/Continuum.app/" + name] = b"x"
            self.assertIn("Signing went wrong", self.w.run())
        extra.clear()
        with self.assertRaises(services.ServiceError):      # The upload, that fails in this test.
            self.w.run()

    def test_the_right_permissions(self):
        self.assertTrue(verify.covers({"a": ["T.*"], "b": True}, {"a": ["T.x", "T.*"], "b": True}))
        for asked in ({"a": ["U.x"]}, {"b": True}, {"a": True}, {"c": "x"}):
            self.assertFalse(verify.covers({"a": ["T.*"], "b": False}, asked))
        kept = package.keychain
        package.keychain = lambda e, team: kept(e, team) | {team + ".missing"}
        try:
            self.assertIn("missing permissions", self.w.run())
        finally:
            package.keychain = kept
        w.make_package(self.w.package, keychain=("host",))
        _, release = self.w.setup.verify(self.w.keys, w.release(w.manifest(self.w.package, sequence=6)), "27.2")
        self.stops("allowed to do", package.inspect, self.w.package, release)

    def test_all_slices_say_the_same(self):
        """The phone picks one of them."""
        w.make_package(self.w.package, fat=("share",))
        self.w.setup.cancel()
        self.w.manifest = w.release(w.manifest(self.w.package, sequence=6))
        self.w.begin()
        self.w.device.faults = {}
        self.assertIn("Restart", self.w.run())
        share, own = "Payload/Continuum.app/PlugIns/Share.appex/share", self.w.account.own_certificate(self.w.team)
        with open(os.path.join(self.w.home, "copy.ipa"), "wb") as f:
            f.write(next(iter(self.w.device.files.values())))
        with zipfile.ZipFile(f.name) as z:
            good = z.read(share)
        self.assertEqual(len(verify.slices(good)), 2)
        self.w.device.restart()
        self.assertIn(".mobiledevicepairing", self.w.run())
        first, second = verify.slices(good)
        entry = lambda n: good[8 + n * 20:28 + n * 20]
        twice = w.fat_program(first, first)
        swapped = good[:8] + entry(1)[:8] + entry(0)[8:] + entry(0)[:8] + entry(1)[8:] + good[48:]
        for bad in (twice, swapped, good + b"x", good[:8] + entry(0) + entry(0) + good[48:], good[:8] + entry(0)[:8] + entry(1)[8:] + entry(1) + good[48:],
                    good[:60] + b"x" + good[61:]):
            self.stops("Signing went wrong", verify.slices, bad)
        a, b = (verify.Signed(x, own) for x in (first, second))
        self.assertTrue(a.is_same(b))
        self.assertNotEqual(a.cdhash, b.cdhash)
        for name, value in {"name": "x", "team": "x", "seals": {}, "entitlements": {}}.items():
            self.assertFalse(a.is_same(types.SimpleNamespace(**dict(vars(b), **{name: value}))))

    def test_a_second_slice_of_someone_else(self):
        """Signed as it should be, but it may do more."""
        w.make_package(self.w.package, fat=("share",))
        self.w.setup.cancel()
        self.w.manifest = w.release(w.manifest(self.w.package, sequence=6))
        self.w.begin()
        name = "Payload/Continuum.app/PlugIns/Share.appex/share"

        def change(inside):
            data = inside[name]
            code = verify.slices(data)
            target = codesign.Target(NAMES[3], {"more": True}, None, None)
            own = self.w.account.own_certificate(self.w.team)
            leaf = package.der.cert_info(own["der"])
            who = codesign.Identity(own["der"], package.chain(leaf), own["key"], TEAM, "x")
            with zipfile.ZipFile(self.w.package) as z:
                second = verify.slices(z.read(name))[1]
            inside[name] = w.fat_program(code[0], codesign._sign_in_memory(second, target, who))
        self.assertIn("another team", self.after(change))

    def test_the_same_checksum_is_not_the_same_file(self):
        data = b"data" * 8
        target = zlib.crc32(data)
        # Any four bytes at the end can give any CRC32.
        start = b"evil" * 7
        want = target ^ zlib.crc32(start + bytes(4))
        rows = [(zlib.crc32(start + (1 << n).to_bytes(4, "little")) ^ zlib.crc32(start + bytes(4)), 1 << n) for n in range(32)]
        value = 0
        for bit in range(32):
            pivot = next((row for row in rows if row[0] >> bit & 1), None)
            if pivot is None:
                continue
            rows = [(r[0] ^ pivot[0], r[1] ^ pivot[1]) if r is not pivot and r[0] >> bit & 1 else r for r in rows if r is not pivot]
            if want >> bit & 1:
                want, value = want ^ pivot[0], value ^ pivot[1]
        other = start + value.to_bytes(4, "little")
        self.assertEqual((zlib.crc32(other), len(other)), (target, len(data)))
        name = "Payload/Continuum.app/data.txt"
        w.make_package(self.w.package, more=[(name, data, 0o644)])
        self.w.setup.cancel()
        self.w.manifest = w.release(w.manifest(self.w.package, sequence=6))
        self.w.begin()
        kept = package.sign

        def sign(path, *more):
            changed = os.path.join(self.w.home, "other.ipa")
            with zipfile.ZipFile(path) as z, zipfile.ZipFile(changed, "w") as out:
                for info in z.infolist():
                    out.writestr(info, other if info.filename == name else z.read(info))
            kept(changed, *more)
        package.sign = sign
        self.addCleanup(setattr, package, "sign", kept)
        self.assertIn("a changed file", self.w.run())

    def test_names_that_could_be_mixed_up(self):
        def archive(*names):
            path = os.path.join(self.w.home, "names.zip")
            with warnings.catch_warnings(), zipfile.ZipFile(path, "w") as z:
                warnings.simplefilter("ignore")
                for name in names:
                    z.writestr(name, b"")
            with zipfile.ZipFile(path) as z:
                return verify.files_of(z)
        self.assertEqual(list(archive("Payload/a", "Payload/b/", "Payload/b/c")), ["Payload/a", "Payload/b/c"])
        for names in (("Payload/a", "Payload/a"), ("Payload/a", "Payload/A"), ("Payload/\u00e9", "Payload/e\u0301"), ("Payload/../a",), ("Payload//a",),
                      ("Payload/./a",), ("other",), ("Payload/a\\b",)):
            self.stops("Signing went wrong", archive, *names)

    def test_the_key_that_is_put_in(self):
        """It has to be the approved one, whatever signing did."""
        own, kept = self.w.account.certificate(self.w.team, self.w.setup.journal), p12.pkcs12
        self.addCleanup(setattr, p12, "pkcs12", kept)
        other, fresh = w.helpers_key(), w.issue(w.helpers_key().public_key())
        again = w.issue(own["key"].public_key())        # The same key, but not the approved certificate.
        for made in (lambda der, key, *more: kept(again, key, *more), lambda der, key, *more: kept(fresh, other, *more), lambda der, key, *more: kept(der, other, *more), lambda *a: b"none",
                     lambda der, key, word, name: kept(der, key, "another", name)):
            p12.pkcs12 = made
            self.assertIn("Signing went wrong", self.w.run())
        self.assertEqual(self.w.device.files, {})
        verify.key_file(kept(own["der"], own["key"], own["machine"], "Continuum"), own)

    def test_a_file_that_became_another_kind(self):
        name = "Payload/Continuum.app/PlugIns/Share.appex/share"

        def linked(path, *more):
            with zipfile.ZipFile(path) as z:
                inside = [(i, z.read(i)) for i in z.infolist()]
            with zipfile.ZipFile(path, "w") as z:
                for info, data in inside:
                    if info.filename == name:
                        info.external_attr = 0o100644 << 16
                    z.writestr(info, data)
            return self.kept(path, *more)
        package.check_signed = linked
        self.assertIn("another kind of file", self.w.run())

    def test_another_signer(self):
        other = w.x509.load_der_x509_certificate(w.issue(w.helpers_key().public_key()))

        def swapped(path, source, release, target, certificate, *more):
            return self.kept(path, source, release, target, dict(certificate, **change), *more)
        package.check_signed = swapped
        for change in ({"der": other.public_bytes(w.serialization.Encoding.DER)}, {"key": w.helpers_key()}, {"team": "OTHER"}):
            self.assertIn("Signing went wrong", self.w.run())


class FirstInstallEvidence(Case):
    """setup.FIRST_INSTALL_EVIDENCE: what a real iPhone says, with no word of any part's code, for a first installation only."""

    def setUp(self):
        super().setUp()
        kept = (setup.SIGNER_CAN_BE_PROVEN, setup.FIRST_INSTALL_EVIDENCE, phone.code_identities)
        self.addCleanup(lambda: (setattr(setup, "SIGNER_CAN_BE_PROVEN", kept[0]), setattr(setup, "FIRST_INSTALL_EVIDENCE", kept[1]),
                                 setattr(phone, "code_identities", kept[2])))
        setup.SIGNER_CAN_BE_PROVEN, setup.FIRST_INSTALL_EVIDENCE = False, True
        phone.code_identities = lambda session: {}            # As every iPhone: nothing.

    def test_a_first_installation_ends_opened(self):
        file = self.w.installed()                            # The pairing file Continuum was given: the end of a first installation.
        self.assertTrue(file.endswith(".mobiledevicepairing"), file)
        self.assertIsNone(self.w.setup.journal.attempt)
        self.assertIn(HOST, self.w.device.apps)

    def test_off_nothing_starts(self):
        setup.FIRST_INSTALL_EVIDENCE = False
        self.stops("no way yet to prove", self.w.plan)

    def test_never_for_a_renewal_or_a_repair(self):
        self.w.installed()
        for kind in (setup.RENEW, setup.REPAIR):
            with self.assertRaises(Stop):
                self.w.plan(kind)

    def test_not_when_a_copy_is_there(self):
        self.w.installed()
        self.stops("no way yet to prove", self.w.plan)       # A copy is there: never over it on this evidence.

    def test_the_marker_has_to_name_the_certificate_it_was_signed_with(self):
        self.w.begin()
        self.w.run()
        d = self.w.device
        d.apps[HOST] = dict(d.apps[HOST], **{phone.MARKER: dict(d.apps[HOST][phone.MARKER], certificate="0" * 64)})
        self.w.device.restart()
        self.assertIn("can't be proven", self.w.run())

    def test_the_profiles_have_to_be_listed(self):
        self.w.begin()
        self.w.run()
        self.w.device.profiles = []
        self.w.device.restart()
        self.assertIn("can't be proven", self.w.run())


class HidingExtensions(Case):
    """An iPhone like the owner's: iOS 27.3.1 lists no extension, however it is asked, and says nothing of any part's code."""

    def setUp(self):
        super().setUp()
        self.kept = kept = (setup.SIGNER_CAN_BE_PROVEN, setup.FIRST_INSTALL_EVIDENCE, phone.code_identities, phone.listed)
        self.addCleanup(lambda: (setattr(setup, "SIGNER_CAN_BE_PROVEN", kept[0]), setattr(setup, "FIRST_INSTALL_EVIDENCE", kept[1]),
                                 setattr(phone, "code_identities", kept[2]), setattr(phone, "listed", kept[3])))
        setup.SIGNER_CAN_BE_PROVEN, setup.FIRST_INSTALL_EVIDENCE = False, True
        phone.code_identities = lambda session: {}
        self.shown = None           # Which extensions iOS lists: None for none at all.
        phone.listed = lambda session, kind, *more: kept[3](session, kind, *more) if kind != "PluginKitPlugin" else \
            [e for e in kept[3](session, kind, *more) if self.shown is not None and e["CFBundleIdentifier"] in self.shown]

    def installing(self):
        self.w.begin()
        self.w.run()
        self.w.device.restart()
        return self.w.run()


class NoExtensionListed(HidingExtensions):
    """setup.FIRST_INSTALL_EVIDENCE alone accepts the main app for its extensions."""

    def test_a_first_installation_ends_opened(self):
        self.assertTrue(self.installing().endswith(".mobiledevicepairing"))
        self.w.setup.opened(True, self.w.phone)
        self.assertIsNone(self.w.setup.journal.attempt)

    def test_every_part_still_needs_its_profile(self):
        self.w.begin()
        self.w.run()
        d = self.w.device
        d.profiles = d.profiles[:-1]
        d.restart()
        self.assertIn("can't be proven", self.w.run())

    def test_not_when_ios_lists_some_of_them(self):
        self.shown = {HOST + w.PARTS["share"][1]}
        self.assertIn("can't be proven", self.installing())

    def test_not_without_the_switch(self):
        """With a proven signer, as every other test has it, the main app alone is not the whole copy."""
        setup.SIGNER_CAN_BE_PROVEN, setup.FIRST_INSTALL_EVIDENCE = True, False
        phone.code_identities = self.kept[2]
        self.assertIn("can't be proven", self.installing())


class RenewalEvidence(HidingExtensions):
    """setup.RENEWAL_EVIDENCE: a renewal adds profiles alone, on the evidence a first installation had. Repair stays closed."""

    def setUp(self):
        super().setUp()
        kept = (setup.RENEWAL_EVIDENCE, setup.REPAIR_IS_DESIGNED)
        self.addCleanup(lambda: (setattr(setup, "RENEWAL_EVIDENCE", kept[0]), setattr(setup, "REPAIR_IS_DESIGNED", kept[1])))
        setup.RENEWAL_EVIDENCE, setup.REPAIR_IS_DESIGNED = True, False
        self.installing()
        self.w.setup.opened(True, self.w.phone)
        self.d = self.w.device
        self.first, self.installs = dict(self.d.apps[HOST]), self.d.installs
        self.w.service.calls.clear()
        Clock.shift = 8 * DAY           # Expired.

    def until(self):
        r = self.w.phone.read()
        r.evidence_only = True
        return r.copies()[0][0].until

    def test_an_expired_copy_opens_again(self):
        self.assertLess(self.until(), files.now())
        self.assertEqual(self.w.begin(setup.RENEW), ["method"])
        self.assertIn(".mobiledevicepairing", self.w.run())
        self.w.setup.opened(True, self.w.phone)
        self.assertGreater(self.until(), files.now() + 6 * DAY)
        self.assertEqual((self.d.installs, self.d.apps[HOST]), (self.installs, self.first))     # The app itself: untouched.
        self.assertEqual(self.w.service.count("addAppId") + self.w.service.count("submitDevelopmentCSR"), 0)

    def test_repair_stays_closed(self):
        self.stops("Repairing is not available", self.w.plan, setup.REPAIR)

    def test_off_nothing_is_renewed(self):
        setup.RENEWAL_EVIDENCE = False
        self.stops("Repairing is not available", self.w.plan, setup.RENEW)

    def test_a_copy_signed_with_another_certificate_is_not_renewed(self):
        self.d.apps[HOST] = dict(self.first, **{phone.MARKER: dict(self.first[phone.MARKER], certificate="0" * 64)})
        with self.assertRaises(Stop):
            self.w.plan(setup.RENEW)


class UpdateEvidence(HidingExtensions):
    """setup.UPDATE_EVIDENCE: a strictly newer release over the copy, on the first installation's evidence, asking Apple for
    nothing but profiles, each part asking for what the installed version's own package asked for. It ends with the owner's
    answers on the new version; anything less stays open for review, and nothing else starts."""
    CHANGES = ("addAppId", "submitDevelopmentCSR", "addDevice", "addApplicationGroup", "assignApplicationGroupToAppId", "updateAppId",
               "revokeDevelopmentCert")

    def setUp(self):
        super().setUp()
        kept = (setup.UPDATE_EVIDENCE, setup.RENEWAL_EVIDENCE, setup.REPAIR_IS_DESIGNED)
        self.addCleanup(lambda: (setattr(setup, "UPDATE_EVIDENCE", kept[0]), setattr(setup, "RENEWAL_EVIDENCE", kept[1]),
                                 setattr(setup, "REPAIR_IS_DESIGNED", kept[2])))
        setup.UPDATE_EVIDENCE, setup.RENEWAL_EVIDENCE, setup.REPAIR_IS_DESIGNED = True, False, False
        self.installing()
        self.w.setup.opened(True, self.w.phone)
        self.d = self.w.device
        self.first = dict(self.d.apps[HOST])
        old = os.path.join(self.w.home, "previous")
        os.makedirs(old)
        shutil.copy(self.w.package, os.path.join(old, "Continuum.ipa"))
        with open(os.path.join(old, "release.json"), "wb") as f:
            f.write(self.w.manifest)
        self.previous = (os.path.join(old, "release.json"), os.path.join(old, "Continuum.ipa"))
        self.newer()
        self.w.service.calls.clear()

    def newer(self, **more):
        w.make_package(self.w.package, version="1.1", build="6", **more)
        self.w.manifest = w.release(w.manifest(self.w.package, sequence=6, version="1.1", build="6"))

    def go(self, previous=True):
        self.w.start()
        try:
            return self.w.setup.run(self.w.account, self.w.team, self.w.phone, self.w.package, self.previous if previous else None)
        except Stop as e:
            return "stop: " + str(e)

    def changes(self):
        return sum(self.w.service.count(e) for e in self.CHANGES)

    def staged(self):
        return [q for q in self.d.files if q.startswith(services.STAGING)]

    def phase(self):
        return (self.w.setup.journal.attempt or {}).get("phase")

    def lost(self):
        """Dispatched, and iOS installed nothing: the package stays staged until a restart is seen."""
        self.w.begin(setup.UPDATE)
        self.d.faults = {"never": True}
        self.go()
        self.assertNotEqual(self.staged(), [])

    def test_a_newer_release_replaces_the_copy(self):
        self.assertEqual(sorted(self.w.begin(setup.UPDATE)), ["data", "method", "parts"])
        self.assertIn("after a restart", self.go())
        self.d.restart()
        self.assertIsNone(self.go())                    # No pairing file: the copy has one.
        self.w.setup.confirmed(True, True, self.w.phone)
        self.assertIsNone(self.w.setup.journal.attempt)
        self.assertEqual(self.d.apps[HOST][phone.MARKER]["sequence"], 6)
        self.assertEqual((self.changes(), self.staged()), (0, []))

    def continue_with(self, path, previous):
        self.w.start()
        try:
            return self.w.setup.run(self.w.account, self.w.team, self.w.phone, path, previous)
        except Stop as e:
            return "stop: " + str(e)

    def test_a_continuation_before_dispatch_needs_the_checked_package(self):
        self.w.begin(setup.UPDATE)
        installs = self.d.installs
        gone = os.path.join(self.w.home, "nowhere", "Continuum.ipa")
        for path, previous in ((gone, self.previous), (gone, None)):
            self.assertIn("can't be read", self.continue_with(path, previous))
        self.assertIn("--previous", self.continue_with(self.w.package, None))
        self.assertEqual((self.d.installs, self.staged(), self.changes(), self.w.service.count("downloadTeamProvisioningProfile")),
                         (installs, [], 0, 0))
        self.assertFalse(self.w.setup.journal.attempt["dispatched"])
        self.assertIn("after a restart", self.continue_with(self.w.package, self.previous))     # The same package goes on.
        self.assertEqual(self.d.installs, installs + 1)

    def test_a_continuation_after_dispatch_only_looks_without_the_package(self):
        self.lost()                                         # Sent; iOS installed nothing.
        installs, downloads = self.d.installs, self.w.service.count("downloadTeamProvisioningProfile")
        gone = os.path.join(self.w.home, "nowhere", "Continuum.ipa")
        said = self.continue_with(gone, None)
        self.assertNotIn("can't be read", str(said))
        self.assertTrue(self.w.setup.journal.attempt["dispatched"])
        self.assertEqual((self.d.installs, self.w.service.count("downloadTeamProvisioningProfile"), self.changes()),
                         (installs, downloads, 0))

    def test_the_plan_names_every_part_and_asks_for_no_app_id(self):
        attempt, asked = self.w.plan(setup.UPDATE)
        said = dict(asked)["parts"]
        bundles = attempt["target"]["bundles"]
        self.assertGreater(len(bundles), 1)
        self.assertIn("Its %d parts keep the App IDs" % len(bundles), said)
        for role, identifier in bundles.items():
            self.assertIn("%s %s" % (role, identifier), said)
        self.assertEqual(attempt["register"], [])
        self.assertFalse([c for c, _ in asked if c.startswith("app-id:") or c in ("certificate", "device", "exclusive")])
        self.assertEqual(self.changes(), 0)

    def test_never_the_same_or_an_older_release(self):
        for sequence in (5, 4):         # The ledger refuses another package for a sequence it accepted, or an older one; the plan, too.
            self.w.manifest = w.release(w.manifest(self.w.package, sequence=sequence, version="1.1", build="6"))
            with self.assertRaises(Stop):
                self.w.plan(setup.UPDATE)
        self.assertEqual(self.changes(), 0)

    def test_off_nothing_is_updated(self):
        setup.UPDATE_EVIDENCE = False
        self.stops("Repairing is not available", self.w.plan, setup.UPDATE)

    def test_switched_off_after_the_plan_nothing_is_asked(self):
        attempt, asked = self.w.plan(setup.UPDATE)
        setup.UPDATE_EVIDENCE = False
        self.stops("switched off", self.w.setup.begin, attempt, [c for c, _ in asked])
        setup.UPDATE_EVIDENCE = True
        self.w.setup.begin(attempt, [c for c, _ in asked])
        setup.UPDATE_EVIDENCE = False
        self.assertIn("switched off", self.go())
        self.assertEqual((self.d.installs, self.staged(), self.w.service.count("downloadTeamProvisioningProfile")), (1, [], 0))

    def test_switched_off_after_it_was_sent_it_only_looks(self):
        self.w.begin(setup.UPDATE)
        self.go()
        setup.UPDATE_EVIDENCE = False
        self.d.restart()
        self.assertIsNone(self.go())                    # Read-only, to its end.

    def test_only_with_the_certificate_it_was_signed_with(self):
        self.d.apps[HOST] = dict(self.first, **{phone.MARKER: dict(self.first[phone.MARKER], certificate="0" * 64)})
        self.stops("never asks for another one", self.w.plan, setup.UPDATE)

    def test_no_app_id_is_asked_for(self):
        del self.w.service.apps[next(i for i in self.w.service.apps if i.endswith(w.PARTS["share"][1]))]
        self.stops("ran out", self.w.plan, setup.UPDATE)
        self.assertEqual(self.changes(), 0)

    def test_nothing_is_made_again_after_the_plan(self):
        """Gone between the plan and the run: an App ID or the group. Install's steps would ask Apple again; an update stops."""
        self.w.begin(setup.UPDATE)
        share = next(i for i in self.w.service.apps if i.endswith(w.PARTS["share"][1]))
        kept = self.w.service.apps.pop(share)
        self.assertIn("App IDs or the storage of this copy changed", self.go())
        self.w.service.apps[share] = kept
        self.w.setup.cancel()
        self.w.service.calls.clear()
        self.w.begin(setup.UPDATE)
        self.w.service.groups.clear()
        self.assertIn("storage of this copy", self.go())
        self.assertEqual((self.changes(), self.d.installs), (0, 1))

    def test_everything_is_checked_again_right_before_it_is_sent(self):
        self.w.begin(setup.UPDATE)
        kept, service = phone.Phone.upload, self.w.service
        self.addCleanup(setattr, phone.Phone, "upload", kept)

        def upload(self, *a):
            done = kept(self, *a)
            service.groups.clear()                          # Gone at Apple after the profiles, before the iPhone is asked.
            return done
        phone.Phone.upload = upload
        self.assertIn("changed at Apple in the meantime", self.go())
        self.assertEqual((self.d.installs, self.w.setup.journal.attempt["dispatched"]), (1, False))

    def test_every_app_id_is_checked_again_right_before_it_is_sent(self):
        self.w.begin(setup.UPDATE)
        kept, service = phone.Phone.upload, self.w.service
        self.addCleanup(setattr, phone.Phone, "upload", kept)
        share = next(i for i in service.apps if i.endswith(w.PARTS["share"][1]))

        def upload(self, *a):
            done = kept(self, *a)
            service.apps.pop(share)
            return done
        phone.Phone.upload = upload
        self.assertIn("App IDs or the storage of this copy changed", self.go())
        self.assertEqual((self.d.installs, self.w.setup.journal.attempt["dispatched"]), (1, False))

    def test_the_answers_come_from_the_same_iphone(self):
        self.w.begin(setup.UPDATE)
        self.go()
        self.d.restart()
        self.go()
        self.d.udid = "00008130-0000000000000000"
        self.stops("another iPhone", self.w.setup.confirmed, True, True, self.w.phone)
        self.assertEqual(self.phase(), journal.PRESENT)

    def test_the_new_copy_has_to_ask_for_what_it_was_signed_with(self):
        self.w.begin(setup.UPDATE)
        self.go()
        app = self.d.apps[HOST]
        self.d.apps[HOST] = dict(app, Entitlements=dict(app["Entitlements"], more=True))
        self.d.restart()
        self.assertIn("can't be proven", self.go())

    def test_the_installed_version_is_read_where_its_own_release_says(self):
        """A newer release may move a part: the installed version's package is read by its own manifest."""
        moved = dict(w.PARTS, share=("PlugIns/Sharing.appex", w.PARTS["share"][1]))
        w.make_package(self.w.package, parts=moved, version="1.1", build="6")
        self.w.manifest = w.release(w.manifest(self.w.package, sequence=6, version="1.1", build="6", bundles=[
            {"role": r, "path": p, "identifier": BASE + x} for r, (p, x) in moved.items()]))
        self.w.begin(setup.UPDATE)
        self.assertIn("after a restart", self.go())

    def test_only_with_the_installed_versions_own_package(self):
        self.w.begin(setup.UPDATE)
        self.assertIn("--previous", self.go(previous=False))
        shutil.copy(self.w.package, self.previous[1])           # Not the one its release names.
        self.assertIn("--previous", self.go())
        self.assertEqual((self.d.installs, self.w.service.count("downloadTeamProvisioningProfile")), (1, 0))

    def test_a_part_that_would_ask_for_other_permissions(self):
        """The keychain of a part iOS doesn't list: only the installed version's package tells what it asked for."""
        self.newer(keychain=("host", "liveProcess", "share"))
        self.w.begin(setup.UPDATE)
        self.assertIn("other permissions than the installed one (share)", self.go())
        self.assertEqual((self.d.installs, self.staged()), (1, []))

    def test_the_old_release_stays_open_for_review(self):
        self.lost()
        self.d.restart()
        self.assertIn("doesn't prove", self.go())
        self.assertEqual((self.staged(), self.phase(), self.d.apps[HOST]), ([], journal.REVIEW, self.first))
        self.assertIn("doesn't prove", self.go())               # Looked at again: the same.
        self.stops("can't be cancelled like this", self.w.setup.cancel)
        self.stops("not finished", self.w.plan, setup.UPDATE)   # Nothing else starts.
        ident = self.w.setup.end_review()                       # The owner's typed decision (continuum cancel): no confirmation.
        self.assertIsNone(self.w.setup.journal.attempt)
        self.stops("may still land", self.w.plan, setup.UPDATE)  # Still held back, by this incident alone.
        self.w.start()
        self.assertEqual(self.w.setup.journal.unresolved(), [ident])
        self.w.setup.release_incident(ident)                    # After a review: continuum release ID.
        self.w.plan(setup.UPDATE)
        self.assertEqual([i["id"] for i in self.w.setup.journal.record["incidents"]], [ident])    # Kept on record.
        self.stops("No unresolved update", self.w.setup.release_incident, ident)

    def test_a_late_install_after_the_review_is_seen(self):
        self.lost()
        package = next(self.d.files[q] for q in self.staged())
        self.d.restart()
        self.go()
        late = os.path.join(self.w.home, "late.ipa")
        with open(late, "wb") as f:
            f.write(package)
        self.d.add(late)                                        # iOS installed it after all.
        self.assertIsNone(self.go())
        self.w.setup.confirmed(True, True, self.w.phone)
        self.assertEqual(self.d.apps[HOST][phone.MARKER]["sequence"], 6)

    def test_the_old_release_with_the_package_still_there(self):
        self.lost()
        self.d.restart()
        kept = phone.Phone.remove
        self.addCleanup(setattr, phone.Phone, "remove", kept)
        phone.Phone.remove = lambda self, names: None
        self.assertIn("couldn't be taken back", self.go())
        self.assertEqual(self.phase(), journal.INSTALLING)

    def test_a_stop_while_taking_the_package_back(self):
        self.lost()
        self.d.restart()
        kept = journal.Journal.removed
        self.addCleanup(setattr, journal.Journal, "removed", kept)

        def once(self, names):
            journal.Journal.removed = kept
            raise OSError("stopped")
        journal.Journal.removed = once
        with self.assertRaises(OSError):
            self.go()
        self.assertEqual((self.phase(), self.staged()), (journal.INSTALLING, []))
        self.assertIn("doesn't prove", self.go())
        self.assertEqual(self.phase(), journal.REVIEW)

    def test_a_marker_that_is_neither_is_uncertain(self):
        self.lost()
        self.d.apps[HOST] = dict(self.first, **{phone.MARKER: dict(self.first[phone.MARKER], sequence=6)})     # The old digest.
        self.d.restart()
        self.assertIn("can't be proven", self.go())
        self.assertNotEqual(self.staged(), [])          # Nothing is taken away while it is uncertain.

    def test_another_copy_makes_it_uncertain(self):
        self.w.begin(setup.UPDATE)
        self.go()
        self.d.apps["com.other.app"] = dict(self.d.apps[HOST], CFBundleIdentifier="com.other.app")
        self.d.restart()
        self.assertIn("can't be proven", self.go())

    def test_it_ends_only_with_the_owners_answers(self):
        self.w.begin(setup.UPDATE)
        self.go()
        self.d.restart()
        self.go()
        self.w.setup.confirmed(True, False, self.w.phone)       # Opens, but the data isn't there.
        self.assertEqual(self.phase(), journal.REVIEW)
        self.stops("can't be cancelled like this", self.w.setup.cancel)
        self.assertIsNone(self.go())                            # Looked at again: asked again.
        self.w.setup.confirmed(True, True, self.w.phone)
        self.assertIsNone(self.w.setup.journal.attempt)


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
        sent = len(self.d.sent)
        self.assertIn(".mobiledevicepairing", self.w.run())
        self.w.setup.opened(True, self.w.phone)
        self.assertEqual(len(self.d.sent) - sent, 4)
        self.assertGreater(self.w.phone.read().copies()[0][0].until, files.now() + 6 * DAY)
        self.assertEqual((self.d.installs, self.d.apps[HOST]), (1, self.first))
        self.assertEqual(self.s.count("addAppId") + self.s.count("submitDevelopmentCSR"), 0)

    def test_switched_off_until_there_is_one_record(self):
        setup.REPAIR_IS_DESIGNED = False
        try:
            for kind in (setup.RENEW, setup.REPAIR):
                self.stops("not available yet", self.w.plan, kind)
        finally:
            setup.REPAIR_IS_DESIGNED = True

    def test_renewing_changes_nothing_in_the_account(self):
        s = self.s
        kept = (dict(s.apps), dict(s.groups), list(s.devices))
        for change in (lambda: s.apps.pop(NAMES[3]), lambda: s.groups.clear(), lambda: s.devices.clear()):
            change()
            self.stops("repair --full", self.w.plan, setup.RENEW)
            s.apps, s.groups, s.devices = dict(kept[0]), dict(kept[1]), list(kept[2])
        self.w.begin(setup.RENEW)
        s.apps[NAMES[2]] = set()                # It lost its storage.
        self.assertIn("doesn't fit this copy", self.w.run())
        s.apps = dict(kept[0])
        app = self.d.extensions[0]
        app["Entitlements"] = dict(app["Entitlements"], more=True)
        self.assertIn("doesn't fit this copy", self.w.run())
        self.assertEqual([c for c in s.calls if not c.startswith(("list", "download"))], [])
        self.assertEqual(len(self.d.sent), 0)
        self.w.setup.cancel()
        self.assertEqual(self.w.begin(setup.REPAIR), ["data", "exclusive", "method"])

    def test_full_repair_asks_for_expired_app_ids(self):
        self.s.apps.clear()
        self.assertEqual(self.w.begin(setup.REPAIR), ["data"] + ["app-id:" + n for n in NAMES] + ["exclusive", "method"])
        self.assertIn("Restart", self.w.run())
        self.assertEqual(sorted(self.s.apps), sorted(NAMES))

    def test_the_signer_has_to_be_certain(self):
        """The name is the same for every certificate of a person. Only the certificate itself counts, for each part."""
        d = self.d
        code, other = d.code, hashlib.sha256(w.issue(w.helpers_key().public_key())).hexdigest()
        for wrong in ({}, dict(code, **{HOST: dict(code[HOST], certificate=other)}), dict(code, **{NAMES[3]: dict(code[NAMES[3]], certificate=other)}),
                      {k: v for k, v in code.items() if k != NAMES[1]}):
            d.code = wrong
            for kind in (setup.RENEW, setup.REPAIR):
                self.stops("can't be proven", self.w.plan, kind)
        d.code = code
        self.w.begin(setup.RENEW)
        d.code = {}
        self.assertIn("changed in the meantime", self.w.run())
        self.assertEqual(len(d.sent), 0)

    def test_an_iphone_is_not_known_to_tell_it(self):
        self.assertEqual(w.REAL_IDENTITIES(None), {})

    def test_nothing_starts_that_can_not_be_proven(self):
        setup.SIGNER_CAN_BE_PROVEN = False
        self.addCleanup(setattr, setup, "SIGNER_CAN_BE_PROVEN", True)
        for method in (setup.PHONE, setup.COMPUTER):
            for kind in (setup.INSTALL, setup.RENEW, setup.REPAIR):
                self.stops("no way yet to prove", self.w.setup.plan, kind, method, self.w.keys, self.w.manifest, self.w.account, self.w.team,
                           self.w.phone)

    def test_a_renewed_copy_has_to_be_the_same_copy(self):
        """Another place means that something installed over it."""
        self.w.begin(setup.RENEW)
        self.w.run()
        d, old = self.d, self.d.apps[HOST]["Path"]
        d.apps[HOST] = dict(d.apps[HOST], Path=old + "x")
        d.extensions = [dict(e, Path=e["Path"].replace(old, old + "x")) for e in d.extensions]
        self.stops("can't be proven", self.w.setup.settle, self.w.phone)
        self.stops("can't be proven", self.w.setup.opened, True, self.w.phone)

    def test_renewing_does_not_need_the_key(self):
        os.remove(state.mine("signing-key.der"))
        self.w.begin(setup.RENEW)
        self.assertIn(".mobiledevicepairing", self.w.run())
        self.assertEqual(self.s.count("submitDevelopmentCSR"), 0)

    def test_the_answer_to_a_permission_gets_lost(self):
        for n in range(4):
            with self.subTest(part=n):
                self.w.setup.close()
                self.setUp()
                self.w.begin(setup.RENEW)
                kept, times = self.d.take, []

                def take(data):
                    times.append(data)
                    if len(times) == n + 1:
                        self.d.faults = {"deaf": True}
                    kept(data)
                self.d.take = take
                self.assertIn("permission %d of 4" % (n + 1), self.w.run())
                downloads = self.s.count("downloadTeamProvisioningProfile")
                for _ in range(3):              # Not again, and no other one either.
                    self.assertIn("permission %d of 4" % (n + 1), self.w.run())
                self.assertEqual(len(times), n + 1)
                self.stops("can't be cancelled", self.w.setup.cancel)
                self.d.restart()                # That it is missing afterwards proves nothing either.
                self.assertIn("permission %d of 4" % (n + 1), self.w.run())
                self.assertEqual(len(times), n + 1)
                self.d.profiles.append(times[n])
                self.assertIn(".mobiledevicepairing", self.w.run())
                self.assertEqual((len(times), len(set(times))), (4, 4))
                self.assertEqual(self.s.count("downloadTeamProvisioningProfile"), downloads)

    def test_a_permission_that_arrived_without_an_answer(self):
        self.w.begin(setup.RENEW)
        self.d.faults = {"mute": True}
        self.assertIn(".mobiledevicepairing", self.w.run())
        self.assertEqual(len(self.d.sent), 4)

    def test_it_arrives_later(self):
        self.w.begin(setup.RENEW)
        self.d.faults = {"deaf": True}
        self.w.run()
        q = self.w.setup.attempt()["profiles"]["host"]
        self.assertEqual((q["boot"], q["seen"], q["digest"]), ("boot-2", False, self.d.sent[0]))
        self.d.profiles.append(files.b64(q["data"]))
        self.assertIn(".mobiledevicepairing", self.w.run())
        self.assertEqual(len(self.d.sent), 4)

    def test_an_open_permission_stays_open_when_it_ran_out(self):
        self.w.begin(setup.RENEW)
        self.d.faults = {"deaf": True}
        self.w.run()
        before, q = self.s.count("downloadTeamProvisioningProfile"), self.w.setup.attempt()["profiles"]["host"]
        Clock.shift += 8 * DAY
        self.d.restart()
        for _ in range(2):
            self.assertIn("permission 1 of 4", self.w.run())
        self.stops("can't be cancelled", self.w.setup.cancel)
        self.assertEqual((len(self.d.sent), self.s.count("downloadTeamProvisioningProfile")), (1, before))
        self.assertEqual(self.w.setup.attempt()["profiles"]["host"], q)
        self.d.profiles.append(files.b64(q["data"]))        # There it is. Now new ones may follow.
        self.assertIn(".mobiledevicepairing", self.w.run())
        self.assertEqual(len(self.d.sent), 5)

    def test_permissions_that_were_never_sent_are_replaced(self):
        self.w.begin(setup.RENEW)
        look, self.w.setup.look = self.w.setup.look, None
        reading = self.w.phone.read()
        self.w.setup.look = lambda phone: (_ for _ in ()).throw(Stop("closed"))
        self.stops("closed", self.w.setup.renew, self.w.account, self.w.team, self.w.phone, reading)
        self.w.setup.look = look
        Clock.shift += 8 * DAY
        self.assertIn(".mobiledevicepairing", self.w.run())
        self.assertEqual(len(self.d.sent), 4)

    def test_a_permission_the_phone_did_not_keep(self):
        self.w.begin(setup.RENEW)
        kept = self.d.take

        def take(data):
            kept(data)
            if len(self.d.sent) == 4:
                self.d.profiles.remove(files.b64(self.w.setup.attempt()["profiles"]["host"]["data"]))
        self.d.take = take
        self.assertIn("didn't keep", self.w.run())
        self.d.take = kept

    def test_in_place(self):
        self.assertEqual(self.w.begin(setup.REPAIR), ["data", "exclusive", "method"])
        self.assertIn("Restart", self.w.run())
        self.d.restart()
        self.assertIn(".mobiledevicepairing", self.w.run())
        self.assertEqual((self.d.installs, len(self.d.apps), self.s.count("addAppId")), (2, 1, 0))
        copy = self.w.phone.read().copies()[0][0]
        self.assertEqual((copy.bundles, copy.group, copy.sequence), (self.first[phone.MARKER]["bundles"], self.first[phone.MARKER]["group"], 6))
        self.w.setup.opened(False, self.w.phone)
        self.assertEqual(self.w.setup.journal.record["attempt"]["phase"], journal.NEEDS_REPAIR)
        self.w.begin(setup.REPAIR)

    def test_lost_key_means_another_certificate(self):
        os.remove(state.mine("signing-key.der"))
        self.assertEqual(self.w.begin(setup.REPAIR), ["data", "certificate", "exclusive", "method"])
        self.assertIn("Restart", self.w.run())
        self.d.restart()
        self.assertIn(".mobiledevicepairing", self.w.run())
        self.assertEqual(self.s.count("submitDevelopmentCSR"), 1)

    def test_revoked_certificate(self):
        self.s.certs.clear()
        self.stops("--full", self.w.plan, setup.RENEW)
        self.assertEqual(self.w.begin(setup.REPAIR), ["data", "certificate", "exclusive", "method"])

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
        extensions = self.d.extensions
        first = extensions[0]
        for name, parts in {"none are told": [], "one is missing": extensions[1:], "one more": extensions + [dict(first, CFBundleIdentifier=HOST + ".x")],
                            "another signer": [dict(first, SignerIdentity="x")] + extensions[1:],
                            "elsewhere": [dict(first, Path="/private/9/x")] + extensions[1:],
                            "other permissions": [dict(first, Entitlements=dict(first["Entitlements"], **{apple.GROUPS: []}))] + extensions[1:],
                            "nothing is told": [{k: v for k, v in first.items() if k != "Entitlements"}] + extensions[1:]}.items():
            with self.subTest(name):
                self.d.extensions = parts
                self.stops("can't be proven", self.w.plan, setup.REPAIR)
        self.d.extensions = extensions
        for change in ({"SignerIdentity": ""}, {"Container": ""}, {"GroupContainers": {}}, {"Entitlements": {}},
                       {"Entitlements": dict(app["Entitlements"], **{"com.apple.developer.team-identifier": "OTHER"})},
                       {"Entitlements": dict(app["Entitlements"], **{"application-identifier": "OTHER." + HOST})}):
            self.d.apps[HOST] = dict(app, **change)
            self.stops("can't be proven", self.w.plan, setup.REPAIR)
        self.d.apps = {HOST: app, "b.c": {"CFBundleIdentifier": "b.c", "Entitlements": {apple.GROUPS: [marker["group"]]}}}
        self.stops("can't be proven", self.w.plan, setup.REPAIR)
        self.d.apps = {HOST: app}
        for values in ({"team": "OTHER"}, {"group": "group.other"}, {"bundles": dict(marker["bundles"], host="com.other.app")}, {"schema": 2},
                       {"bundles": dict(marker["bundles"], share="com.other.share")}, {"certificate": ""}, {"sequence": "5"}):
            changed(**values)
            for kind in (setup.RENEW, setup.REPAIR, setup.INSTALL):
                self.stops("can't be proven", self.w.plan, kind)
        changed(bundles={k: v for k, v in marker["bundles"].items() if k != "share"})
        self.stops("can't be proven", self.w.plan, setup.REPAIR)
        self.d.extensions = [e for e in extensions if e["CFBundleIdentifier"] != NAMES[3]]
        self.stops("other parts", self.w.plan, setup.REPAIR)
        self.d.extensions = extensions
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
        """Another one, under another Apple ID and with its own storage."""
        change = lambda v: {k: change(x) for k, x in v.items()} if isinstance(v, dict) else [change(x) for x in v] if isinstance(v, list) else \
            v.replace(TEAM, "OTHER") .replace("/private/1", "/private/9") if isinstance(v, str) else v
        other = change(self.first)
        other["GroupContainers"] = {setup.GROUP + "OTHER": "/shared"}
        self.d.apps[other["CFBundleIdentifier"]] = other
        self.d.extensions += [dict(change(e)) for e in self.d.extensions]
        self.d.code.update({change(i): c for i, c in self.d.code.items()})
        self.stops("Name the one", self.w.plan, setup.REPAIR)
        self.assertEqual(self.w.plan(setup.REPAIR, host=HOST)[0]["target"]["bundles"]["host"], HOST)
        self.stops("another Apple ID", self.w.plan, setup.REPAIR, host=other["CFBundleIdentifier"])

    def moved(self):
        self.d.extensions = [dict(e, Path=e["Path"].replace("/private/1", "/private/new")) for e in self.d.extensions]
        return dict(self.first, Path="/private/new/Continuum.app")

    def test_the_copy_changed_in_the_meantime(self):
        self.w.begin(setup.REPAIR)
        self.d.apps[HOST] = self.moved()
        self.assertIn("changed in the meantime", self.w.run())
        self.assertEqual(self.d.installs, 1)

    def test_the_copy_changed_while_signing(self):
        extensions = self.d.extensions
        for kind in (setup.RENEW, setup.REPAIR):
            self.d.apps[HOST], self.d.extensions = self.first, extensions
            self.w.begin(kind)
            kept, known = self.s.downloadTeamProvisioningProfile, list(self.d.profiles)

            def change(body):
                self.d.apps[HOST] = self.moved()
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
        self.stops("update of Continuum is not finished", self.w.plan)
        self.w.start()
        self.assertEqual(self.w.setup.ledger.record["plans"], [plan])
        # Even so the rules would leave its places alone.
        self.assertEqual(self.w.setup.ledger.reserved(TEAM), {"com.u.%d" % n for n in range(4)})
        l = self.w.setup.ledger
        l._save(lambda r: r["found"].append({"team": TEAM, "identifier": "com.u.0", "seenAt": now}))
        self.assertEqual(l.reserved(TEAM), {"com.u.%d" % n for n in range(1, 4)})

    def test_an_open_request_of_the_app(self):
        now = files.to_swift(files.now())
        self.w.setup.ledger._save(lambda r: r["requests"].append({"team": TEAM, "identifier": "com.any", "askedAt": now, "state": "unknown", "checks": 0}))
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
                                   (link, "on_wifi", lambda status: self.w.phone), (program, "sign_in", lambda signer=None, choose=None:
                                       (self.w.account, choose(self.w.account, program.choose_team)) if choose else self.w.account),
                                   (trust, "ROOT_KEYS", w.ROOTS), (builtins, "input", lambda text: self.answers.pop(0))):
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
        self.assertIn("only at its first renewal", self.said[-1])
        self.command("repair")
        self.assertIn("only at its first renewal", self.said[-1])
        self.assertEqual(self.w.device.installs, 1)
        self.answers = ["yes", "no"]                 # Go on? Does Continuum open? (The Apple ID is asked on the sign-in page now.)
        self.command("repair")
        self.assertIn("Don't remove Continuum", self.said[-1])
        self.answers = ["yes"] * 9
        self.stops("Restart", self.command, "repair", "--full")
        self.stops("isn't finished", self.command, "forget")
        self.w.device.restart()
        self.command("continue")
        self.assertTrue(os.path.exists(state.mine("signing-key.der")))
        self.answers = ["no", "yes"]
        self.stops("Nothing was changed", self.command, "forget")
        self.command("forget")
        self.assertFalse(os.path.exists(os.path.join(self.w.home, "tools")))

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

    def test_only_an_unused_connection_proves_that_nothing_was_sent(self):
        """The real client and BariStore's real portal calls, on a socket that is not there or does not answer."""
        class Socket:
            def __init__(self):
                self.sent = b""

            def sendall(self, data):
                self.sent += bytes(data)
                if fail_at is not None and len(self.sent) > fail_at:
                    raise fault

            def makefile(self, *a, **k):
                return io.BytesIO(b"")

            def close(self):
                pass
        gs = types.SimpleNamespace(http=apple.Client(fresh=True))
        service = portal.Portal(gs, None)
        service._headers = lambda: {}
        a, team = apple.Account(service), types.SimpleNamespace(id=TEAM)
        kept, made = client.HTTPSConnection.connect, []
        self.addCleanup(setattr, client.HTTPSConnection, "connect", kept)

        def connect(c):
            if refuse:
                raise refuse
            c.sock = Socket()
            made.append(c.sock)
        client.HTTPSConnection.connect = connect
        fail_at = fault = None
        for refuse in (ConnectionRefusedError(), socket.gaierror(), TimeoutError(), OSError()):
            with self.assertRaises(ledger.NotSent):
                a.ask_app_id(team, "com.a")
        self.assertEqual(made, [])
        refuse = None
        # The very same kinds of errors, once something may have left.
        for fail_at, fault in ((0, ConnectionRefusedError()), (0, BrokenPipeError()), (300, TimeoutError()), (None, None)):
            with self.assertRaises(portal.PortalError):
                a.ask_app_id(team, "com.a")
        self.assertEqual(len(made), 4)          # Each of them once.
        self.assertIn(b"addAppId.action", made[-1].sent)
        # Without the count nothing is known.
        gs.http, refuse = http.Client(fresh=True), ConnectionRefusedError()
        with self.assertRaises(portal.PortalError):
            a.ask_app_id(team, "com.a")

    def test_the_phone_has_to_name_itself(self):
        good = self.w.device.properties()
        self.w.device.properties = lambda: {k: v for k, v in good.items() if k != "UniqueDeviceID"}
        self.stops("doesn't say", self.w.phone.read)

    def test_switched_off(self):
        import continuum_setup
        continuum_setup.LIVE = False
        try:
            self.stops("test build", lambda: self.w.phone)
            self.stops("test build", apple.sign_in, "a", "b", None, None)
            for command in ("install", "repair", "continue", "check", "cancel", "forget", "pair"):
                self.stops("test build", program.main, [command])
        finally:
            continuum_setup.LIVE = True


FOLDER, REAL_RECORD = probe.folder, link.record


class Gates(unittest.TestCase):
    """In a process of its own, with nothing replaced: whatever PROBE says, the ways to an account, to signing and to a change stay closed."""

    CODE = """
import continuum_setup, json, socket, tempfile
def offline(*_):
    raise SystemExit("open: the network")
socket.socket.connect = socket.socket.connect_ex = socket.socket.sendto = socket.create_connection = socket.getaddrinfo = offline
from baristore.device import services, session
from continuum_setup import Stop, __main__ as program, apple, phone, probe, setup, trust
# Disposable: only the update is open, for the owner's one iPhone; first install, renewal, repair and the proof of a signer stay closed.
assert (continuum_setup.LIVE, setup.REPAIR_IS_DESIGNED, setup.SIGNER_CAN_BE_PROVEN, setup.FIRST_INSTALL_EVIDENCE, setup.RENEWAL_EVIDENCE,
        setup.UPDATE_EVIDENCE, setup.QUALIFIED, trust.ROOT_KEYS) == (True, False, False, False, False, True, frozenset({("27.3.1", "24C101")}), {"root-1": bytes.fromhex("b77c3888b342c57955bc3285fbbff813e87d77e19b376a4a4164c23bc1d6d8d3")})
assert phone.code_identities(None) == {}
home = tempfile.mkdtemp()
program.folder = lambda: home
def closed(f, *a):
    try:
        f(*a)
    except Stop as e:
        assert "test build" in str(e), e
        return
    raise SystemExit("open: %r %r" % (f, a))
program.check_live()
assert set(probe.QUESTIONS) == {services.INSTALL, services.MISAGENT} and len(probe.QUESTIONS[services.INSTALL]) == 3
assert {q.get("Command") or q["MessageType"] for v in probe.QUESTIONS.values() for q in v} == {"Browse", "Lookup", "CopyAll"}
assert probe.Look.__mro__[1] is session.Session and session.Session.connect is not probe.Look.connect
if not continuum_setup.PROBE:
    closed(probe.main, ["here"])
    closed(probe.main, ["pair"])
print("closed")
"""

    def test_closed(self):
        r = subprocess.run([sys.executable, "-B", "-c", self.CODE], capture_output=True, text=True, env=dict(os.environ))
        self.assertEqual((r.stdout, r.returncode), ("closed\n", 0), r.stderr[-600:])


class Device(unittest.TestCase):
    """BariStore's own connection, in a process of its own, against a pretend iPhone that signs with the right or a wrong key."""

    CODE = """
import base64, json, os, socket, tempfile, threading
import continuum_setup
from baristore import crypto
from baristore.device import rppairing, session
from baristore.pairing import tlv8
from baristore.pairing.identity import HostIdentity, PairingRecord, Peer
from continuum_setup import probe
continuum_setup.PROBE = True
os.environ["BARISTORE_HOME"] = tempfile.mkdtemp()
phone, other, host = (HostIdentity.generate() for _ in range(3))

def device(sock, signer, got):
    def recv():
        head = rppairing.read_exact(sock, 11)
        return json.loads(rppairing.read_exact(sock, int.from_bytes(head[9:], "big")))
    send = lambda value: sock.sendall(rppairing.frame({"message": {"plain": {"_0": value}}, "originatedBy": "device", "sequenceNumber": 0}))
    try:
        recv()
        send({"response": {"_1": {"handshake": {"_0": {}}}}})
        m1 = tlv8.decode(base64.b64decode(recv()["message"]["plain"]["_0"]["event"]["_0"]["pairingData"]["_0"]["data"]))
        private, public = crypto.x25519_pair()
        key = crypto.hkdf_sha512(crypto.x25519_shared(private, m1[tlv8.PUBLIC_KEY]), b"Pair-Verify-Encrypt-Salt", b"Pair-Verify-Encrypt-Info")
        inner = tlv8.encode([(tlv8.IDENTIFIER, b"phone"), (tlv8.SIGNATURE, signer.sign(public + b"phone" + m1[tlv8.PUBLIC_KEY]))])
        send({"event": {"_0": {"pairingData": {"_0": {"data": base64.b64encode(tlv8.encode([(tlv8.STATE, bytes([2])), (tlv8.PUBLIC_KEY, public),
            (tlv8.ENCRYPTED_DATA, crypto.chacha_seal(key, bytes(4) + b"PV-Msg02", inner))])).decode()}}}}})
        recv()
        got.append("M3")
    except Exception:
        got.append("nothing more")
    finally:
        sock.close()

for signer, known, wanted in ((other, phone.public_key(), ("wrong_device", "nothing more")), (phone, phone.public_key(), ("no_answer", "M3")),
                              (other, b"", ("no_answer", "M3"))):
    ours, theirs = socket.socketpair()
    got, asked = [], []
    class Sock:
        def __getattr__(self, name):
            return getattr(ours, name)
        def setsockopt(self, *a):
            pass
    socket.create_connection = lambda where, timeout=None: asked.append(where) or Sock()
    t = threading.Thread(target=device, args=(theirs, signer, got))
    t.start()
    try:
        probe.Look(PairingRecord(host, Peer(public_key=known)), (session.LOOPBACK, 49152), probe.Limit(20))
    except Exception as e:
        kind = probe.category(e)[0]
    t.join(10)
    assert (kind, *got) == wanted, (kind, got, wanted)
    assert asked == [("10.7.0.1", 49152)], asked

# A tunnel whose later steps fail in an unplanned way is closed.
closed = []
class Tunnel:
    def __init__(self, *a):
        self.rsd_port, self.stack = 1, self
    def connect(self, port):
        raise ValueError("unplanned")
    def close(self):
        closed.append(True)
session.Tunnel = Tunnel
try:
    probe.Look(PairingRecord(host, Peer()), (session.LOOPBACK, 49152), probe.Limit(20))
except ValueError:
    pass
assert closed == [True]
print("proven")
"""

    def test_it_has_to_sign(self):
        r = subprocess.run([sys.executable, "-B", "-c", self.CODE],
                           capture_output=True, text=True, env=dict(os.environ))
        self.assertEqual((r.stdout, r.returncode), ("proven\n", 0), r.stderr[-900:])


class Probe(Case):
    """A look that changes nothing, on the phone of `installed`."""

    def setUp(self):
        super().setUp()
        self.w.installed()
        self.w.setup.close()
        self.said, self.answers, d, self.start = [], [], self.w.device, w.Session.__init__
        for where, name, value in ((continuum_setup, "PROBE", True), (program, "folder", lambda: self.w.home), (probe, "folder", lambda: self.w.home), (program, "say", self.said.append),
                                   (probe, "PARTS", ("LiveProcess", "LaunchApp", "Share", "Widget")), (probe.session, "looped", lambda wait: True), (probe.session, "knock", self.knock),
                                   (probe.session, "advertised_ports", lambda: [50000]), (w.Session, "__init__", lambda s, *a: self.reached(s, *a)), (link, "record", lambda: self.w.record),
                                   (services.ServiceConn, "open", w.REAL_OPEN), (services, "installed_profiles", w.REAL_PROFILES),
                                   (builtins, "input", lambda text: self.answers.pop(0)), (builtins, "print", lambda *a, **k: None)):
            self.addCleanup(setattr, where, name, getattr(where, name))
            setattr(where, name, value)
        self.asked, self.opened, self.closed, self.port = [], [], [], 49152
        self.w.record.peer.public_key = b"k" * 32
        self.addCleanup(setattr, w.Session, "close", w.Session.close)
        w.Session.close = lambda s: (self.closed.append(s), self.said.append("closed"))
        umask = os.umask(0)
        os.umask(umask)
        self.addCleanup(os.umask, umask)

    def reached(self, s, record, where, identified):
        self.opened.append((where, identified))
        self.start(s, record, self.w.device, identified)

    def knock(self, host, port, wait):
        self.asked.append((host, port))
        return "answered" if port == self.port else "closed"

    def look(self, seconds=60):
        return probe.Look(self.w.record, ("10.7.0.1", 1), probe.Limit(seconds))

    def report(self, *words):
        """One look, as if it was the first."""
        for name in (probe.ONCE, probe.REPORT):
            if os.path.exists(os.path.join(self.w.home, name)):
                os.remove(os.path.join(self.w.home, name))
        probe.main(list(words))
        shown, asked = json.loads(self.said[-2]), os.path.exists(os.path.join(self.w.home, probe.ONCE))
        self.assertEqual(shown if asked else None, json.loads(files.read(os.path.join(self.w.home, probe.REPORT)) or b"null"))
        self.assertEqual([c["check"] for c in shown["checks"]], [c[0] for c in probe.CHECKS])
        return shown

    def states(self, r):
        return {c["check"]: (c["status"], c["evidence"], c["error"], c["code"]) for c in r["checks"]}

    def test_what_it_tells(self):
        d = self.w.device
        d.apps["b.c"] = {"CFBundleIdentifier": "b.c", "SignerIdentity": "Someone", "SecretTeamCode": "x", "DTXcode": "2700"}
        before = json.dumps([sorted(d.apps), len(d.profiles), sorted(d.files), d.installs, d.sent])
        r = self.report("here")
        self.assertEqual((r["schema"], r["os"], r["build"], r["same_start_as_before"], r["way"], r["overall"]), (3, "27.2", w.BUILD, None, "here", "UNAVAILABLE"))
        c = r["counts"]
        self.assertEqual((c["apps"]["count"], c["apps"]["entitlements"]), (2, 1))
        self.assertEqual(c["every_kind"], {"count": 6, "kinds": [{"kind": "User", "count": 2}, {"kind": "PluginKitPlugin", "count": 4}], "other_kinds": 0, "inside_an_app": 3})
        p = c["parts"]
        self.assertEqual({k: p[k] for k in p if k not in ("told", "fields")}, {"asked": 4, "control_was_told": True, "not_asked_for": 0, "inside_their_app": 3, "same_signer": 3})
        self.assertEqual({p["told"][k] for k in ("count", "path", "signer", "entitlements", "name", "team", "groups", "group_containers")}, {3})
        self.assertEqual(c["profiles"], {"answer": "list", "entries": [{"kind": "data", "count": 4}], "count": 4, "left_out": 0, "unreadable": 0, "repeated": 0, "expired": 0,
                                         "again": {"answer": "list", "count": 4, "left_out": 0, "unreadable": 0}})
        self.assertEqual(set(c["own_apps"].values()), {1})
        # One of the two is signed with a personal Apple ID. What only one has is counted, too, but not named if it is unknown.
        f = c["app_fields"]
        self.assertEqual((f["count"], f["developer_signed"]), (2, 1))
        self.assertEqual({k["field"]: (k["all"], k["developer_signed"], k["types"]) for k in f["known"]},
                         {"SignerIdentity": (2, 1, ["text"]), "Entitlements": (1, 1, ["mapping"]), "DTXcode": (1, 0, ["text"])})
        self.assertEqual(f["unknown_that_could_matter"], {"on_every_one": 0, "on_any": 1, "on_every_developer_signed": 0, "on_any_developer_signed": 0})
        states = self.states(r)
        without = {"signing_certificate", "code_identity", "signing_certificate_of_parts", "code_identity_of_parts"}
        self.assertEqual({k for k, v in states.items() if v[0] != "PASS"}, without)
        self.assertEqual(states["code_identity"], ("UNAVAILABLE", "missing", None, None))
        self.assertEqual({k for k, v in r["capabilities"].items() if not v}, {"may_prove_certificate", "may_prove_code", "may_prove_certificate_of_parts", "may_prove_code_of_parts"})
        # Known names are shown if every one has them. Others are only counted, as an app could have made them up.
        for a in list(d.apps.values()) + d.extensions:
            a.update(CDHash=b"1", MyTeamName="x")
        r = self.report()
        self.assertEqual(r["counts"]["app_fields"]["unknown_that_could_matter"], {"on_every_one": 1, "on_any": 2, "on_every_developer_signed": 1, "on_any_developer_signed": 1})
        self.assertIn({"field": "CDHash", "all": 2, "developer_signed": 1, "types": ["data"]}, r["counts"]["app_fields"]["known"])
        self.assertTrue(r["capabilities"]["may_prove_code"] and r["capabilities"]["may_prove_code_of_parts"])
        self.assertEqual(json.dumps([sorted(d.apps), len(d.profiles), sorted(d.files), d.installs, d.sent]), before)
        for secret in (TEAM, BASE, "b.c", w.UDID, "Test", "Someone", "MyTeamName", "SecretTeamCode", "2700", "boot-", "LiveProcess", "stocks"):
            self.assertNotIn(secret, "".join(self.said) + files.read(os.path.join(self.w.home, probe.REPORT)).decode())
        # Two services, and only what is on the list, or the one question by name.
        asked = [(n, q) for n, q in d.wire if q and q != probe.HELLO]
        self.assertEqual({n for n, _ in d.wire}, {services.INSTALL[0], services.MISAGENT[0]})
        self.assertEqual(len(asked), 2 * 6)
        named = [q for n, q in asked if q not in probe.QUESTIONS[(n,)]]
        self.assertEqual(named, [{"Command": "Lookup", "ClientOptions": {"ApplicationType": "Any", "BundleIDs": [
            HOST + "." + x for x in ("LiveProcess", "LaunchApp", "Share", "Widget")] + ["com.apple.stocks.widget"]}}] * 2)

    def test_the_start_of_the_first_look(self):
        """Its mark is only read: whether this is another start than then."""
        path, mark = os.path.join(self.w.home, probe.KEPT), hashlib.sha256(b"saltboot-%d" % self.w.device.boots).hexdigest()
        for start, told in ((mark, True), ("0" * 64, False), (None, None)):
            kept = json.dumps({"salt": "salt", "start": start}).encode()
            files.write(path, kept)
            self.assertIs(self.report()["same_start_as_before"], told)
            self.assertEqual(files.read(path), kept)

    def test_only_once(self):
        d, once, path = self.w.device, os.path.join(self.w.home, probe.ONCE), os.path.join(self.w.home, probe.REPORT)
        # Nothing was contacted yet, so it doesn't count.
        probe.session.looped = lambda wait: False
        self.report("here")
        self.assertTrue([x for x in self.said if "doesn't count" in x])
        self.assertEqual((os.path.exists(once), os.path.exists(path), self.asked, self.opened), (False, False, [], []))
        probe.session.looped = lambda wait: True
        # If it can't be written down, nothing is asked.
        kept = probe.ONCE
        probe.ONCE = "missing/x"
        try:
            self.stops("not asked", probe.main, ["here"])
        finally:
            probe.ONCE = kept
        self.assertEqual((self.asked, self.opened), ([], []))
        # Two at the same time: only one of them gets it.
        probe.begin(once)
        self.stops("not asked", probe.begin, once)
        os.remove(once)
        there = []
        probe.session.knock = lambda *a: there.append(os.path.exists(once)) or self.knock(*a)
        r = self.report("here")
        self.assertEqual(there, [True])                 # Before the first contact.
        asked = (list(self.asked), list(self.opened), len(d.wire))
        for _ in range(2):
            probe.main(["here"])
            self.assertEqual(json.loads(self.said[-2]), r)
        self.assertIn("The look was made already. The iPhone is not asked again. This is its report.", self.said)
        self.assertEqual((self.asked, self.opened, len(d.wire)), asked)
        # What is shown again is checked again.
        for damaged in (b"", b"{", b'{"os": "Ann"}'):
            files.write(path, damaged)
            count = len(self.said)
            self.stops("doesn't belong" if b"Ann" in damaged else "did not finish", probe.main, ["here"])
            self.assertEqual(len(self.said), count)
        self.assertEqual((self.asked, self.opened, len(d.wire)), asked)

    def test_two_at_the_same_time(self):
        """Only the run that began keeps its report, whatever the other one does and whenever it ends."""
        path = os.path.join(self.w.home, probe.REPORT)
        # The other one begins, asks and ends while this one is still at the check of the VPN, which then fails.
        done = []

        def slow(wait):
            if not done:
                done.append(True)
                probe.main(["here"])
                done.append(files.read(path))
                probe.session.looped = lambda wait: False
                return False
            return True
        probe.session.looped = slow
        probe.main(["here"])
        self.assertEqual((files.read(path), json.loads(done[1])["checks"][3]["status"]), (done[1], "PASS"))
        self.assertIn("no_loopback_vpn", self.said[-2])
        self.assertTrue([x for x in self.said if "is not kept" in x])
        # The other one is still asking when this one wants to begin: it stops, and leaves nothing.
        for name in (probe.ONCE, probe.REPORT):
            os.remove(os.path.join(self.w.home, name))
        asked = len(self.asked)
        probe.session.looped = lambda wait: probe.begin(os.path.join(self.w.home, probe.ONCE)) or True
        self.stops("not asked", probe.main, ["here"])
        self.assertEqual((os.path.exists(path), len(self.asked)), (False, asked))

    def test_the_same_list_twice(self):
        """Both answers have to be whole. What was left out could have been different."""
        d, good = self.w.device, list(self.w.device.profiles)
        seen = []
        for first, second, state in ((good, good[::-1], ("PASS", "present", None)), (good, good[1:], ("UNAVAILABLE", "different", None)), (good, good + good[:1], ("UNAVAILABLE", "different", None)),
                                     (good + good[:1], good[:1] + good, ("PASS", "present", None)), (good + good[:1], good + good[1:2], ("UNAVAILABLE", "different", None)),
                                     (good + ["a"], good + ["b"], ("UNAVAILABLE", "partial", "incomplete")), (good + ["a"], good, ("UNAVAILABLE", "partial", "incomplete")),
                                     (good, good + ["a"], ("UNAVAILABLE", "partial", "incomplete")), (good + [b"broken"], good + [b"broken"], ("UNAVAILABLE", "partial", "incomplete")),
                                     ([], [], ("UNAVAILABLE", "empty", None)), (good, None, ("FAIL", "not_checked", "malformed")), (None, good, ("FAIL", "not_checked", "malformed"))):
            replies = [first, second]
            kept = probe.Answer

            def one(session):
                p = replies.pop(0)
                d.answers = {services.MISAGENT[0]: [{"Status": 0, "Payload": p} if p is not None else {"Status": 0}]}
                return kept(session)
            one.state = kept.state
            probe.Answer = one
            try:
                r = self.report()
            finally:
                probe.Answer, d.answers = kept, {}
            self.assertEqual(self.states(r)["profiles_again"][:3], state)
            self.assertEqual(r["capabilities"]["lists_the_same_profiles_twice"], state[0] == "PASS")
            seen.append(r["counts"]["profiles"])
            if first is None or len(first) != len([p for p in first if p in good]):
                self.assertFalse(r["capabilities"]["tells_parts_and_permissions"])
        self.assertEqual([p["repeated"] for p in seen[:4]], [0, 0, 0, 1])
        self.assertEqual([(p["left_out"], p["unreadable"]) for p in (seen[5], seen[8])], [(1, 0), (0, 1)])
        self.assertEqual([(p["again"]["left_out"], p["again"]["unreadable"]) for p in (seen[7], seen[8])], [(1, 0), (0, 1)])
        self.assertEqual([(p["answer"], p["again"]["answer"]) for p in seen[-2:]], [("list", "missing"), ("missing", "list")])

    def test_interrupted_is_not_repeated(self):
        kept = w.Session.__init__
        w.Session.__init__ = lambda *a: (_ for _ in ()).throw(KeyboardInterrupt())
        with self.assertRaises(KeyboardInterrupt):
            probe.main(["here"])
        w.Session.__init__, asked = kept, len(self.asked)
        self.stops("did not finish", probe.main, ["here"])
        self.assertEqual((len(self.asked), self.w.device.wire), (asked, []))

    def test_empty_is_not_the_same_as_unknown(self):
        d, install, permissions = self.w.device, services.INSTALL[0], services.MISAGENT[0]
        seen = lambda r: (self.states(r)["profiles"][:3], r["counts"]["profiles"] and [r["counts"]["profiles"][k] for k in ("answer", "entries", "count", "left_out")])
        missing, empty, unknown, partial = ("UNAVAILABLE", "missing", None), ("UNAVAILABLE", "empty", None), ("FAIL", "not_checked", "malformed"), ("UNAVAILABLE", "partial", "incomplete")
        for reply, wanted in (({"Status": 0, "Payload": []}, (empty, ["list", [], 0, 0])), ({"Status": 0}, (unknown, ["missing", [], 0, 0])),
                              ({"Status": 0, "Payload": {"private": b"x"}}, (unknown, ["mapping", [], 0, 0])),
                              ({"Status": 0, "Payload": [{"private": 1}, "private", b"x", True]},
                               (partial, ["list", [{"kind": "data", "count": 1}, {"kind": "mapping", "count": 1}, {"kind": "text", "count": 1}, {"kind": "yes_or_no", "count": 1}], 1, 3])),
                              ({"Payload": []}, (unknown, None)), ({"Status": "private"}, (unknown, None))):
            d.answers = {permissions: [reply]}
            with self.subTest(reply):
                self.assertEqual(seen(self.report()), wanted)
        d.answers = {}
        # Extensions: none told, or an answer in another form. The control tells whether the question works at all.
        control = {probe.CONTROL: {"ApplicationType": "PluginKitPlugin"}}
        for found, state, control in (({}, missing, False), (control, missing, True), ([], unknown, None), (None, unknown, None), ({"a.b": "private"}, unknown, None)):
            d.answers = {"Lookup": [{"Status": "Complete", "LookupResult": found} if found is not None else {"Status": "Complete"}]}
            r = self.report()
            with self.subTest(found):
                self.assertEqual((self.states(r)["parts"][:3], self.states(r)["every_kind"][:3]), (state, state))
                self.assertEqual(r["counts"]["parts"] and r["counts"]["parts"]["control_was_told"], control)
                self.assertFalse(r["capabilities"]["tells_parts_and_permissions"])
        self.assertNotIn("private", "".join(self.said))

    def test_parts_have_to_belong_to_their_app(self):
        d = self.w.device
        for change in ({"Path": "/elsewhere/x.appex"}, {"SignerIdentity": "Someone"}, {"Entitlements": None}):
            kept = dict(d.extensions[0])
            d.extensions[0].update(change)
            d.extensions[0] = {k: v for k, v in d.extensions[0].items() if v is not None}
            r = self.report()
            self.assertFalse(r["capabilities"]["tells_parts_and_permissions"], change)
            self.assertTrue(r["capabilities"]["tells_parts_by_name"])
            d.extensions[0] = kept
        self.assertTrue(self.report()["capabilities"]["tells_parts_and_permissions"])
        # Something that was not asked for is only counted.
        d.answers = {"Lookup": [{"LookupResult": {"x.y": {"CDHash": b"1"}, HOST + ".Share": {}}}]}
        p = self.report()["counts"]["parts"]
        self.assertEqual((p["not_asked_for"], p["told"]["count"], p["control_was_told"]), (1, 1, False))

    def test_the_question_by_name(self):
        look = self.look()
        for bad in (["a b"], ["nodots"], [HOST, "x\n.y"], ["a.b%d" % i for i in range(probe.MOST + 1)]):
            with self.assertRaises(probe.Blocked):
                look.ask_for_parts(bad)
        question = {"Command": "Lookup", "ClientOptions": {"ApplicationType": "Any", "BundleIDs": [HOST + "." + p for p in probe.PARTS] + [probe.CONTROL]}}
        with self.assertRaises(probe.Blocked):          # Not before it was made.
            services.ServiceConn.open(look, services.INSTALL).send(question)
        look.ask_for_parts({HOST})
        services.ServiceConn.open(look, services.INSTALL).send(question)
        with self.assertRaises(probe.Blocked):
            look.ask_for_parts({"c.d"})
        for service, change in ((services.INSTALL, {"BundleIDs": ["c.d"]}), (services.INSTALL, {"ApplicationType": "System"}), (services.MISAGENT, {})):
            with self.assertRaises(probe.Blocked):
                services.ServiceConn.open(look, service).send(dict(question, ClientOptions=dict(question["ClientOptions"], **change)))

    def test_nothing_else_can_be_sent(self):
        d, look = self.w.device, self.look()
        for names in (services.AFC, services.HOUSE_ARREST, services.LOCKDOWN, services.COMPANION, services.INSTALL + services.AFC, services.INSTALL[0], ()):
            with self.assertRaises(probe.Blocked):
                look.connect(names)
        browse, copy = probe.BROWSE[0], probe.QUESTIONS[services.MISAGENT][0]
        options = browse["ClientOptions"]
        bad = [{"Command": "Install", "PackagePath": "x"}, {"Command": "Uninstall"}, dict(browse, Command="Install"), dict(browse, PackagePath="x"),
               dict(browse, ClientOptions=dict(options, More=1)), dict(browse, ClientOptions=dict(options, ApplicationType="System")),
               dict(browse, ClientOptions=dict(options, ReturnAttributes=options["ReturnAttributes"] + ["x"])),
               dict(browse, ClientOptions=dict(options, ReturnAttributes=[{"Command": "Install"}])), {"Command": "Browse"}, copy, dict(copy, Command="Browse"),
               probe.HELLO, dict(probe.HELLO, Command="Browse"), {}]
        for service, values in ((services.INSTALL, bad), (services.MISAGENT, [browse, dict(copy, ProfileType="x"), dict(copy, Profile=b"x"), {"MessageType": "Install"},
                                                                             {"MessageType": "Remove", "ProfileID": "x"}, dict(copy, MessageType="RemoveAll")])):
            for value in values:
                conn = services.ServiceConn.open(look, service)
                count = len(d.wire)
                with self.assertRaises(probe.Blocked):
                    conn.send(value)
                with self.assertRaises(probe.Blocked):          # And then not even a good one.
                    conn.send(probe.QUESTIONS[service][0])
                self.assertEqual(len(d.wire), count)
        # Not without the greeting, not two at once, not a second one.
        good = probe.frame(browse)
        for before, data in (([], good), ([probe.frame(probe.HELLO)], good + good), ([probe.frame(probe.HELLO)], good[:-1]), ([probe.frame(probe.HELLO), good], good)):
            conn = look.connect(services.INSTALL)
            for x in before:
                conn.write_all(x)
            with self.assertRaises(probe.Blocked):
                conn.write_all(data)

    def test_errors_are_only_categories(self):
        d, install, permissions = self.w.device, services.INSTALL[0], services.MISAGENT[0]
        d.answers = {install: [{"Error": "private text", "ErrorDescription": "private text"}], permissions: [{"Status": -402653103}]}
        r = self.report()
        states = self.states(r)
        self.assertEqual(states["apps"], ("FAIL", "not_checked", "refused", None))
        self.assertEqual(states["profiles"], ("FAIL", "not_checked", "refused", -402653103))
        self.assertEqual(states["signer_name"], ("UNAVAILABLE", "not_checked", "not_reached", None))
        self.assertEqual((states["ios_version"][0], r["overall"], r["counts"]["own_apps"]), ("PASS", "FAIL", None))
        self.assertIn(probe.HELP["refused"], self.said)
        d.answers = {install: [{"Error": "APIInternalError"}]}
        states = self.states(self.report())
        self.assertEqual((states["parts"][3], states["profiles"][0]), ("APIInternalError", "PASS"))       # The others go on.
        d.answers = {install: []}               # It says nothing.
        self.assertEqual(self.states(self.report())["apps"][2], "timeout")
        d.answers = {}
        d.extensions, d.properties = [], lambda: {"OSVersion": "27.2 of Ann", "BuildVersion": "24C101"}
        r = self.report()
        states = self.states(r)
        self.assertEqual((r["os"], r["build"]), (None, None))
        self.assertEqual({states[k][:2] for k in ("ios_version", "device_identity", "start_identity", "parts", "every_kind", "parts_and_permissions")}, {("UNAVAILABLE", "missing")})
        self.assertNotIn("private", "".join(self.said))
        for e, kind in ((OSError(54, "private"), ("connection_lost", 54)), (probe.session.NoRoute("x"), ("no_loopback_vpn", None)), (ValueError("x"), ("unexpected", None)),
                        (probe.session.NotPaired(), ("not_paired", None)), (probe.session.OpenError("x"), ("no_answer", None)), (probe.Blocked(), ("blocked", None)), (Stop("private"), ("no_answer", None))):
            self.assertEqual(probe.category(e), kind)

    def test_a_service_that_is_not_there(self):
        kept = w.Session.__init__

        def fewer(s, *more):
            kept(s, *more)
            del s.services[services.MISAGENT[0]]
        w.Session.__init__ = fewer
        r = self.report()
        self.assertEqual(self.states(r)["profiles"], ("UNAVAILABLE", "unsupported", "not_offered", None))
        self.assertEqual(self.states(r)["apps"][0], "PASS")

    def test_a_phone_that_can_not_be_reached(self):
        session = probe.session
        after = lambda r, name: {v[2] for v in list(self.states(r).values())[[c[0] for c in probe.CHECKS].index(name) + 1:]}
        session.looped = lambda wait: False
        r = self.report("here")
        self.assertEqual((self.states(r)["loopback"][2], r["overall"], r["counts"], after(r, "loopback")), ("no_loopback_vpn", "FAIL", None, {"not_reached"}))
        self.assertEqual(self.asked, [])
        session.looped = lambda wait: True
        self.port = 50000
        self.assertEqual(self.states(self.report())["connect"][0], "PASS")
        self.assertEqual((self.asked, self.opened[-1][0]), ([("10.7.0.1", 49152), ("10.7.0.1", 50000)], ("10.7.0.1", 50000)))
        self.port = None
        self.assertEqual(self.states(self.report())["find_iphone"][2], "no_answer")
        session.knock = lambda *a: "silent"
        self.assertEqual(self.states(self.report())["find_iphone"][2], "no_loopback_vpn")
        session.knock = self.knock
        self.port, self.w.device.wire = 49152, []
        w.Session.__init__ = lambda *a: (_ for _ in ()).throw(session.NotPaired())
        r = self.report("here")
        self.assertEqual((self.states(r)["find_iphone"][0], self.states(r)["connect"][2], after(r, "connect")), ("PASS", "not_paired", {"not_reached"}))
        link.record = lambda: (_ for _ in ()).throw(Stop("none"))
        r = self.report("here")
        self.assertEqual((self.states(r)["pairing_file"][2], after(r, "pairing_file")), ("not_paired", {"not_reached"}))
        self.assertEqual(self.w.device.wire, [])

    def test_only_this_phone(self):
        limit = probe.Limit(60)
        for host in ("127.0.0.1", "192.168.1.5", "10.7.0.2", "example.com"):
            with self.assertRaises(probe.Blocked):
                probe.Look(self.w.record, (host, 49152), limit)
        os.environ["BARISTORE_DEVICE"], os.environ["BARISTORE_ECHO"] = "192.168.1.5:49152", "1"
        self.addCleanup(os.environ.pop, "BARISTORE_DEVICE", None)
        self.addCleanup(os.environ.pop, "BARISTORE_ECHO", None)
        with self.assertRaises(probe.Blocked):
            self.look()
        self.stops("another device", probe.main, ["here"])
        self.assertEqual((self.opened, self.asked, self.w.device.wire), ([], [], []))
        del os.environ["BARISTORE_DEVICE"]
        r = self.report("here")
        self.assertNotIn("BARISTORE_ECHO", os.environ)
        # It has to prove itself whenever the pairing has a key for that. If not, the report says so.
        self.assertEqual((self.opened[-1][1], r["capabilities"]["proved_its_identity"]), (True, True))
        self.w.record.peer.public_key = b""
        r = self.report("here")
        self.assertEqual((self.opened[-1][1], r["capabilities"]["proved_its_identity"]), (False, False))
        self.assertEqual(self.states(r)["device_signature"][:2], ("UNAVAILABLE", "missing"))
        self.stops("probe", probe.main, ["wifi"])

    def test_a_connection_that_comes_too_late_is_closed(self):
        go, ended, kept = threading.Event(), threading.Event(), w.Session.__init__
        self.addCleanup(go.set)

        def slow(s, *more):
            go.wait(5)
            kept(s, *more)
        w.Session.__init__ = slow
        self.short(EACH=0.1, GRACE=0.05)
        r = self.report("here")
        self.assertEqual((self.states(r)["connect"][:3], self.closed), (("FAIL", "not_checked", "timeout"), []))
        self.assertEqual({v[2] for v in list(self.states(r).values())[4:]}, {"not_reached"})
        w.Session.close = lambda s: (self.closed.append(s), ended.set())
        go.set()
        self.assertTrue(ended.wait(5))
        self.assertEqual((len(self.closed), self.w.device.wire), (1, []))

    def short(self, **times):
        for name, value in times.items():
            self.addCleanup(setattr, probe, name, getattr(probe, name))
            setattr(probe, name, value)

    def test_a_check_that_hangs(self):
        """If closing its connection ends it, the others go on. If not, the phone is asked nothing more."""
        read, write, close = w.Bytes.read_exact, w.Bytes.write_all, w.Bytes.close
        for name, kept in (("read_exact", read), ("write_all", write), ("close", close)):
            self.addCleanup(setattr, w.Bytes, name, kept)
        browse = lambda q: q == probe.LOOKUP
        for blocked in ("read", "write"):
            for ends in (True, False):
                free, hanging = threading.Event(), []
                self.addCleanup(free.set)

                def hang(conn, kind, go):
                    if kind == blocked and conn.device.wire and any(q and browse(q) for n, q in conn.device.wire[-1:]):
                        hanging.append(conn)
                        free.wait(5)
                        raise OSError("closed")
                    return go()
                w.Bytes.read_exact = lambda c, n, timeout: hang(c, "read", lambda: read(c, n, timeout))

                def writes(c, data, timeout):
                    write(c, data, timeout)
                    hang(c, "write", lambda: None)
                w.Bytes.write_all = writes
                w.Bytes.close = lambda c: free.set() if ends and c in hanging else None
                self.short(EACH=0.1, GRACE=0.5 if ends else 0.05)
                self.closed.clear()
                self.w.device.wire.clear()
                states = self.states(self.report("here"))
                with self.subTest((blocked, ends)):
                    self.assertEqual((states["app_fields"][0], states["every_kind"][2]), ("PASS", "timeout"))
                    self.assertEqual(states["profiles"][0::2], ("PASS", None) if ends else ("UNAVAILABLE", "not_reached"))
                    self.assertEqual(states["parts"][0], "PASS" if ends else "UNAVAILABLE")
                    self.assertEqual(len(self.closed), 1)
                    # At once if it hangs, and else before anything is worked out.
                    said = [x.split(" (")[0].split()[-1] for x in self.said]
                    said = said[len(said) - 1 - said[::-1].index("closed"):]
                    self.assertEqual(said[1], "counts" if ends else "every_kind")
                    if not ends:
                        self.assertTrue(browse(self.w.device.wire[-1][1]))      # Nothing after it.
                        count = len(self.w.device.wire)
                        free.set()
                        time.sleep(0.05)
                        self.assertEqual(len(self.w.device.wire), count)

    def test_nothing_after_its_time(self):
        sent, asked = [], []

        class Conn:
            def write_all(self, data, timeout):
                sent.append(timeout)

            def read_exact(self, n, timeout):
                asked.append((n, timeout))
                time.sleep(0.03)
                return b"x" * n

            def close(self):
                sent.append("closed")
        limit = probe.Limit(5)
        wire = probe.Wire(limit.hold(Conn()), probe.BROWSE, limit)
        wire.write_all(probe.frame(probe.HELLO))
        self.assertTrue(4 < sent[0] <= 5)
        self.assertEqual(wire.read_exact(40000), b"x" * 40000)
        self.assertEqual([n for n, _ in asked], [16384, 16384, 7232])
        limit.cancel()
        self.assertEqual(sent[1:], ["closed"])
        for f in (lambda: wire.write_all(probe.frame(probe.BROWSE[0])), lambda: wire.read_exact(1), lambda: limit.hold(Conn())):
            with self.assertRaises(TimeoutError):
                f()
        self.assertEqual(sent[1:], ["closed", "closed"])        # The late one, too.
        # A trickle doesn't make it longer.
        limit = probe.Limit(0.1)
        start = time.monotonic()
        with self.assertRaises(TimeoutError):
            probe.Wire(Conn(), probe.BROWSE, limit).read_exact(64 << 20)
        self.assertLess(time.monotonic() - start, 1)
        with self.assertRaises(TimeoutError):
            probe.Wire(Conn(), probe.BROWSE, limit).write_all(probe.frame(probe.HELLO))
        with self.assertRaises(TimeoutError):
            self.look(-1)
        self.assertEqual(self.opened, [])

    def test_the_whole_time(self):
        self.short(ALL=-1)
        self.assertEqual({v[2] for v in self.states(self.report()).values()} - {"not_reached"}, {"timeout"})
        self.assertEqual((self.opened, self.asked), ([], []))
        # Closing may hang, too.
        probe.ALL = 300
        self.short(CLOSE=0.05, GRACE=0.05)
        free = threading.Event()
        self.addCleanup(free.set)
        w.Session.close = lambda s: free.wait(5)
        start = time.monotonic()
        self.assertEqual(self.states(self.report())["profiles"][0], "PASS")
        self.assertLess(time.monotonic() - start, 3)

    def test_interrupted(self):
        self.addCleanup(setattr, probe.Answer, "__init__", probe.Answer.__init__)
        probe.Answer.__init__ = lambda *a: (_ for _ in ()).throw(KeyboardInterrupt())
        with self.assertRaises(KeyboardInterrupt):
            probe.main(["here"])
        self.assertEqual(len(self.closed), 1)

    def test_ctrl_c_closes_what_is_open(self):
        closed = threading.Event()

        def ask(limit):
            limit.hold(types.SimpleNamespace(close=closed.set))
            _thread.interrupt_main()
            closed.wait(5)
        with self.assertRaises(KeyboardInterrupt):
            probe.bounded(probe.Limit(5), ask)
        self.assertTrue(closed.is_set())

    def test_closing_that_hangs(self):
        """A connection that can't even be closed keeps nobody waiting: after its time, and after Ctrl-C."""
        self.short(GRACE=0.1)
        free, closed = threading.Event(), []
        self.addCleanup(free.set)

        def close():
            free.wait(20)
            closed.append(True)

        def ask(interrupt):
            def work(limit):
                for _ in range(3):
                    limit.hold(types.SimpleNamespace(close=close))
                if interrupt:
                    _thread.interrupt_main()
                    time.sleep(0.3)
                return "done"
            return work
        start, limit = time.monotonic(), probe.Limit(0.1)
        self.assertEqual(probe.bounded(limit, lambda l: (ask(False)(l), free.wait(20)))[1], False)
        self.assertTrue(limit.over)
        # The work itself ends, but not the closing: that is not over either.
        def until_stopped(limit):
            ask(False)(limit)
            while not limit.over:
                time.sleep(0.005)
        self.assertEqual(probe.bounded(probe.Limit(0.1), until_stopped)[1], False)
        with self.assertRaises(KeyboardInterrupt):
            probe.bounded(probe.Limit(5), ask(True))
        self.assertLess(time.monotonic() - start, 3)
        self.assertEqual(closed, [])
        free.set()                                      # Late, but it is still done.
        for _ in range(200):
            if len(closed) == 9:
                break
            time.sleep(0.01)
        self.assertEqual(len(closed), 9)

    def test_a_service_that_can_not_be_closed(self):
        """The same in a whole look, also if the session hangs then: a report, no more questions, and what to do."""
        kept, read, free = w.Bytes.close, w.Bytes.read_exact, threading.Event()
        self.addCleanup(setattr, w.Bytes, "close", kept)
        self.addCleanup(setattr, w.Bytes, "read_exact", read)
        self.addCleanup(free.set)
        w.Bytes.read_exact = lambda c, n, timeout: free.wait(20) and b"" if c.device.wire[-1][1] == probe.LOOKUP else read(c, n, timeout)
        w.Bytes.close = lambda c: free.wait(20) if c.device.wire[-1][1] == probe.LOOKUP else None
        w.Session.close = lambda s: free.wait(20)
        self.short(EACH=0.2, GRACE=0.05, CLOSE=0.05)
        start = time.monotonic()
        r = self.report("here")
        self.assertLess(time.monotonic() - start, 3)
        states = self.states(r)
        self.assertEqual((states["app_fields"][0], states["every_kind"][2], states["parts"][2], states["profiles"][2]), ("PASS", "timeout", "not_reached", "not_reached"))
        self.assertEqual((states["counts"][0], r["counts"]["apps"]["count"]), ("PASS", 1))
        self.assertEqual(self.w.device.wire[-1][1], probe.LOOKUP)
        self.assertTrue([x for x in self.said if "Close a-Shell in the app switcher" in x])

    def test_late_counts_change_nothing(self):
        free, late, kept = threading.Event(), threading.Event(), probe.own_apps
        self.addCleanup(free.set)
        self.addCleanup(setattr, probe, "own_apps", kept)

        def slow(*more):
            free.wait(20)
            late.set()
            return kept(*more)
        probe.own_apps = slow
        self.short(EACH=0.3, GRACE=0.05)
        r = probe.Report(self.said.append)
        self.assertTrue(probe.connect(r, lambda: None))
        told = probe.look(r, "salt")
        self.assertEqual((told["counts"], r.checks["counts"]["error"], r.checks["parts_and_permissions"]["error"]), (None, "timeout", "not_reached"))
        free.set()
        self.assertTrue(late.wait(5))
        time.sleep(0.05)
        self.assertEqual(told["counts"], None)

    def test_its_own_folder(self):
        # The first look's files stay as they are.
        os.makedirs(os.path.join(self.w.home, ".continuum-diagnostic"), mode=0o700)
        first = os.path.join(self.w.home, ".continuum-diagnostic", "continuum-report.json")
        files.write(first, b"the first one")
        program.folder = lambda: os.path.join(self.w.home, ".continuum-setup")
        probe.folder = FOLDER
        probe.main(["here"])
        own = os.path.join(self.w.home, ".continuum-diagnostic")
        self.assertEqual(os.environ["BARISTORE_HOME"], os.path.join(own, "tools"))
        self.assertEqual(sorted(f for f in os.listdir(own) if f.endswith(".json")), ["continuum-report-2.json", "continuum-report.json"])
        self.assertEqual(files.read(first), b"the first one")
        self.assertFalse(os.path.exists(program.folder()))
        self.assertEqual(os.stat(own).st_mode & 0o777, 0o700)

    def test_only_our_words_leave(self):
        good = self.report()
        probe.only_words(good)
        for key, value in (("os", "27.2 x"), ("build", "Ann"), ("way", "Ann's iPhone"), ("way", "wifi"), ("Ann", 1), ("counts", {"apps": {"b.c": 1}}), ("checks", [{"Ann": None}]), (1, 1), ("revision", "x"), ("counts", {"a": ["b.c"]}), ("overall", b"PASS"), ("x", 1.5)):
            self.stops("doesn't belong", probe.only_words, {**good, key: value})

        kept = probe.capabilities
        self.addCleanup(setattr, probe, "capabilities", kept)
        probe.capabilities = lambda r: {"x": "Ann"}
        path, said = os.path.join(self.w.home, probe.REPORT), len(self.said)
        before = files.read(path)
        os.remove(os.path.join(self.w.home, probe.ONCE))
        self.stops("doesn't belong", probe.main, ["here"])
        self.assertEqual(files.read(path), before)
        self.assertNotIn("Ann", "".join(self.said[said:]))

    def test_evidence_has_to_be_there_for_all(self):
        """Apps and parts are told apart, one that lacks it is enough, and the same permissions have to come each time."""
        d = self.w.device
        for some, name, other in ((list(d.apps.values()), "may_prove_code", "may_prove_code_of_parts"), (d.extensions, "may_prove_code_of_parts", "may_prove_code")):
            for a in some:
                a["CDHash"] = b"1"
            told = self.report()["capabilities"]
            self.assertEqual((told[name], told[other]), (True, False))
            for a in some:
                del a["CDHash"]
        d.apps["b.c"], d.apps[HOST]["CDHash"] = {"CFBundleIdentifier": "b.c"}, b"1"
        d.extensions[0]["CDHash"] = b"1"
        told = self.report()
        self.assertFalse(told["capabilities"]["may_prove_code"] or told["capabilities"]["may_prove_code_of_parts"])
        self.assertIn({"field": "CDHash", "all": 1, "developer_signed": 1, "types": ["data"]}, told["counts"]["app_fields"]["known"])

    def test_which_program_it_was(self):
        r, folder = self.report(), os.path.dirname(probe.__file__)
        self.assertEqual(r["revision"], None)
        self.assertRegex(r["program"], "^[0-9a-f]{64}$")
        path = os.path.join(folder, "REVISION")
        self.addCleanup(os.remove, path)
        for said, known in (("a" * 40, "a" * 40), ("Ann", None)):
            files.write(path, said.encode())
            self.assertEqual((self.report()["revision"], self.report()["program"]), (known, r["program"]))

    def test_it_never_pairs(self):
        """Neither a new pairing nor a file, whether there is a pairing, none, or a damaged one."""
        self.addCleanup(setattr, flow, "run", flow.run)
        self.addCleanup(setattr, link, "pair_with_file", link.pair_with_file)
        flow.run = link.pair_with_file = lambda *a: self.fail("paired")
        read, path = link.record, flow.record_path()
        os.makedirs(os.path.dirname(path), exist_ok=True)
        for kept in (None, b"?"):
            if kept:
                files.write(path, kept)
            for words in (["pair"], ["pair", "file"], ["pair", "a", "b"]):
                self.stops("makes no pairing", probe.main, words)
            link.record = REAL_RECORD                       # Then the look stops, too, before the iPhone is contacted.
            r = self.report("here")
            link.record = read
            self.assertEqual((self.states(r)["pairing_file"][2], files.read(path)), ("not_paired", kept))
            self.assertFalse(os.path.exists(os.path.join(self.w.home, probe.ONCE)))
        self.assertEqual((self.asked, self.opened), ([], []))
        for words in (["install"], ["here", "x"], ["wifi"]):
            self.stops("probe", probe.main, words)

    def pairing(self, during, shell=True):
        """link.pair with the real audio thread around a pairing that does `during`: (what was said, how it ended)."""
        said, playing, closed = [], [], []

        class Silence:
            def check(self):
                pass

            def close(self):
                closed.append(True)

        def run(event, limit):
            playing.append(awake._holders)
            during(event, limit)
        for thing, name, value in ((awake, "Silence", Silence), (flow, "run", run), (ashell, "is_ashell", lambda: shell)):
            self.addCleanup(setattr, thing, name, getattr(thing, name))
            setattr(thing, name, value)
        try:
            link.pair(said.append, "27.2")
            end = None
        except BaseException as e:
            end = e
        self.assertEqual(playing, [1 if shell else 0])
        self.assertEqual((awake._holders, closed), (0, [True] if shell else []))
        self.assertFalse(shell and awake._thread.is_alive())
        return said, end

    def test_silence_ends_with_the_pairing(self):
        def fail(error):
            def during(event, limit):
                raise error
            return during
        said, end = self.pairing(lambda event, limit: event("suspended", None))
        self.assertIsNone(end)
        self.assertIn("paused a-Shell", said[-1])
        self.assertIn("plays silence", said[0])
        self.assertIsInstance(self.pairing(fail(flow.Failed("three tries")))[1], Stop)
        self.assertIsInstance(self.pairing(fail(KeyboardInterrupt()))[1], KeyboardInterrupt)
        self.assertIsInstance(self.pairing(fail(OSError("lost")))[1], OSError)
        said, end = self.pairing(lambda event, limit: None, shell=False)
        self.assertIsNone(end)
        self.assertNotIn("silence", said[0])

    def test_pairing_takes_no_longer_than_it_may(self):
        def during(event, limit):
            self.assertFalse(limit.is_set())
            Clock.shift += link.PAIR - 5
            self.assertFalse(limit.is_set())
            Clock.shift += 6
            self.assertTrue(limit.is_set())
            raise flow.Failed(flow.CANCELLED)
        self.assertIn("took it is unknown", str(self.pairing(during)[1]))
        limit = link.Limit(300)
        Clock.shift -= 3600                 # The clock was set back.
        self.assertTrue(limit.is_set())

    def test_the_real_pairing_asks_for_the_limit(self):
        """Also while a code is shown, where BariStore itself waits without an end."""
        stopped = []

        class Announcer:
            state, error, record, ways, tries = "code", None, None, [], 1

            def __init__(self, *_, **more):
                self.tell = more["on_state"]

            def start(self):
                self.tell("code", "123456")
                Clock.shift += link.PAIR
                return True

            def stop(self):
                stopped.append(True)
        self.addCleanup(setattr, flow.announcer, "Announcer", flow.announcer.Announcer)
        flow.announcer.Announcer = Announcer
        said = []
        self.stops("took it is unknown", link.pair, said.append, "27.2")
        self.assertEqual(stopped, [True])
        self.assertIn("123456", said[-1])
        self.assertIsNone(flow.load_record())

    def test_off(self):
        continuum_setup.PROBE = False
        for words in ([], ["here"], ["pair"]):
            self.stops("test build", probe.main, words)
        self.stops("test build", self.look)
        # And it opens nothing else.
        continuum_setup.PROBE, continuum_setup.LIVE = True, False
        try:
            self.stops("test build", lambda: self.w.phone)
            self.stops("test build", program.main, ["install"])
        finally:
            continuum_setup.LIVE = True


if __name__ == "__main__":
    unittest.main()

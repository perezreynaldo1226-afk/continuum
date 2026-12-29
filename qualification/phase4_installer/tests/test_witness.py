"""What the first launch can show, on the pretend iPhone and account of world.py. Nothing of it is connected to Setup."""

import base64
import hashlib
import json
import os
import subprocess
import sys
import unittest

import world as w

from continuum_setup import Stop, files, phone, setup, witness

HOST = "%s.%s" % (w.BASE, w.TEAM)
UNRESOLVED, CONTRADICTED, CORROBORATED = witness.UNRESOLVED, witness.CONTRADICTED, witness.CORROBORATED


class Launched:
    """An installation after its restart, with a marker as it would be if this was connected."""

    def __init__(self):
        self.world = w.World()
        self.world.begin()
        self.world.run()
        self.world.device.restart()
        self.attempt = json.loads(json.dumps(self.world.setup.journal.attempt))
        self.device, self.count = self.world.device, 0
        self.plain = dict(self.device.apps[HOST][phone.MARKER])
        self.fresh()

    def fresh(self):
        self.count += 1
        if self.count > 1:
            self.launch.close()
        self.path = os.path.join(self.world.home, "first-launch-%d.json" % self.count)
        self.launch, before = witness.FirstLaunch(self.path), dict(self.attempt, dispatched=False)
        self.marker = dict(self.plain, firstLaunch=self.launch.prepare(before))
        self.signer = self.device.apps[HOST]["SignerIdentity"]
        self.launch.bind(before, (3, "b" * 64), self.marker, self.signer)
        self.device.apps[HOST][phone.MARKER] = self.marker

    def again(self):
        """As if the program was opened again."""
        self.launch.close()
        self.launch = witness.FirstLaunch(self.path)

    def reading(self):
        return self.world.phone.read()

    def app(self):
        """What the app finds in itself, by its own code. Only the device is asked here, not what Setup expects."""
        d, parts = self.device, {}
        for role, identifier in self.attempt["target"]["bundles"].items():
            a = next(x for x in list(d.apps.values()) + d.extensions if x["CFBundleIdentifier"] == identifier)
            q = next(p for p in map(lambda data: (data, w.apple.read_profile(data)), d.profiles) if p[1]["identifier"] == identifier)
            parts[role] = {"identifier": identifier, "team": w.TEAM, "certificate": d.code[identifier]["certificate"], "code": d.code[identifier]["cdhash"],
                           "groups": a["Entitlements"][w.apple.GROUPS], "profile": hashlib.sha256(q[0]).hexdigest(), "until": int(q[1]["until"])}
        return {"identifier": HOST, "sequence": self.plain["sequence"], "release": self.plain["digest"], "os": d.os, "build": d.build,
                "boot": d.properties()["BootSessionUUID"], "parts": parts}

    def answer(self, question, **changes):
        payload = base64.b64decode(json.loads(question)["payload"])
        q = json.loads(payload)
        return {"schema": 1, "attempt": q["attempt"], "nonce": q["nonce"], "challenge": hashlib.sha256(payload).hexdigest(), **self.app(), **changes}

    def accept(self, answer):
        return self.launch.accept(self.attempt, answer if answer is None or isinstance(answer, bytes) else json.dumps(answer).encode(), self.reading())

    def asked(self, **changes):
        return self.accept(self.answer(self.launch.challenge(self.attempt), **changes))


class Witness(unittest.TestCase):
    def setUp(self):
        self.x = Launched()
        self.addCleanup(lambda: (self.x.world.setup.close(), self.x.launch.close()))

    def stops(self, text, what, *args):
        with self.assertRaises(Stop) as e:
            what(*args)
        self.assertIn(text, str(e.exception))

    def test_all_of_it_fits(self):
        x = self.x
        verdict, found = x.asked()
        self.assertEqual((verdict, set(found), set(found.values())), (CORROBORATED, set(witness.FROM_IOS + witness.FROM_APP), {"fits"}))
        # It opens nothing: Setup knows nothing of it, and still can't settle this.
        self.assertEqual((setup.REPAIR_IS_DESIGNED, w.REAL_IDENTITIES(None)), (True, {}))      # The first one is only opened for the tests.
        phone.code_identities, kept = w.REAL_IDENTITIES, phone.code_identities
        try:
            self.assertIn("can't be proven", x.world.run())
        finally:
            phone.code_identities = kept
        a = x.world.setup.journal.attempt
        self.assertEqual((a["phase"], x.device.installs), ("installing", 1))
        self.stops("already", x.launch.challenge, x.attempt)
        self.assertEqual(x.accept(None)[0], CORROBORATED)

    def test_the_apps_word_alone_is_not_enough(self):
        """Without what iOS says it stays open, however good the answer is; and without an answer, too."""
        x = self.x
        kept = dict(x.device.apps[HOST])
        for lost, names in ((phone.MARKER, {"marker"}), ("SignerIdentity", {"signer_name"}), ("Entitlements", {"name", "team", "storage"}), ("GroupContainers", {"storage"}), ("Path", {"app"}), ("Container", {"app"})):
            x.fresh()
            question = x.launch.challenge(x.attempt)
            answer = x.answer(question)
            del x.device.apps[HOST][lost]
            verdict, found = x.accept(answer)
            x.device.apps[HOST] = dict(kept)
            self.assertEqual((verdict, {k for k, v in found.items() if v != "fits"}), (UNRESOLVED, names))
        x.fresh()
        answer = x.answer(x.launch.challenge(x.attempt))
        app = x.device.apps.pop(HOST)
        verdict, found = x.accept(answer)
        self.assertEqual((verdict, found["app"], found["marker"]), (UNRESOLVED, "missing", "missing"))
        x.device.apps[HOST] = app
        verdict, found = x.accept(None)
        self.assertEqual((verdict, {k for k, v in found.items() if v == "missing"}), (UNRESOLVED, set(witness.FROM_APP)))
        self.assertEqual(x.asked()[0], CORROBORATED)        # Later, with a new question.

    def test_what_iOS_says_differs(self):
        x = self.x
        kept = dict(x.device.apps[HOST])
        e = kept["Entitlements"]
        for change, name in (({phone.MARKER: x.plain}, "marker"), ({phone.MARKER: dict(x.plain, digest="0")}, "marker"), ({"SignerIdentity": "Someone"}, "signer_name"),
                             ({"Entitlements": dict(e, **{"com.apple.developer.team-identifier": "OTHERTEAM1"})}, "team"),
                             ({"Entitlements": dict(e, **{"application-identifier": "OTHERTEAM1." + HOST})}, "name"),
                             ({"Entitlements": dict(e, **{w.apple.GROUPS: ["group.other"]})}, "storage"), ({"GroupContainers": {"group.other": "/x"}}, "storage")):
            x.fresh()
            answer = x.answer(x.launch.challenge(x.attempt))
            x.device.apps[HOST].update(change)
            verdict, found = x.accept(answer)
            x.device.apps[HOST] = dict(kept)
            self.assertEqual((verdict, [k for k, v in found.items() if v == "differs"]), (CONTRADICTED, [name]))

    def test_what_the_app_says_differs(self):
        x = self.x
        good = x.app()["parts"]
        one = lambda **change: {"parts": {**good, "liveProcess": {**good["liveProcess"], **change}}}
        for change, names in (({"sequence": 6}, {"app_release"}), ({"release": "0" * 64}, {"app_release"}), (one(code="0" * 40), {"app_code"}), (one(certificate="0" * 64), {"app_certificates"}),
                              (one(team="OTHERTEAM1"), {"app_teams"}), (one(identifier="com.other"), {"app_names"}), (one(profile="0" * 64), {"app_permissions"}),
                              (one(until=1), {"app_permissions"}), (one(groups=[]), {"app_storage"}), (one(groups=["group.other"]), {"app_storage"})):
            x.fresh()
            verdict, found = x.asked(**change)
            self.assertEqual((verdict, {k for k, v in found.items() if v != "fits"}), (CONTRADICTED, names))
            # That stays, and nobody is asked again.
            self.stops("already", x.launch.challenge, x.attempt)
            x.again()
            self.assertEqual(x.accept(None)[0], CONTRADICTED)
        for parts in ({r: p for r, p in good.items() if r != "share"}, {**good, "widget": good["share"]}, {}):
            x.fresh()
            verdict, found = x.asked(parts=parts)
            self.assertEqual((verdict, found["app_parts"], found["app_code"]), (CONTRADICTED, "differs", "differs"))
        x.fresh()
        self.assertEqual(x.asked(identifier="com.other")[1]["app_parts"], "differs")

    def test_what_changes_by_itself_is_no_contradiction(self):
        x = self.x
        self.assertEqual(x.asked(boot="another")[0], UNRESOLVED)
        self.assertEqual(x.asked(os="28.0")[0], UNRESOLVED)
        x.device.os = "28.0"
        verdict, found = x.asked()
        self.assertEqual((verdict, found["ios"], found["app_ios"]), (UNRESOLVED, "missing", "fits"))
        x.device.os = "27.2"
        x.device.boots -= 1                                 # The same start as when it was installed.
        verdict, found = x.asked()
        self.assertEqual((verdict, found["restarted"]), (UNRESOLVED, "missing"))
        x.device.boots += 1
        question = x.launch.challenge(x.attempt)
        answer = x.answer(question)
        x.device.restart()                                  # Between the answer and the look.
        self.assertEqual(x.accept(answer)[1]["app_boot"], "missing")
        self.assertEqual(x.asked()[0], CORROBORATED)

    def test_a_permission_that_ran_out(self):
        x = self.x
        w.Clock.shift = 8 * w.DAY
        verdict, found = x.asked()
        self.assertEqual((verdict, {k for k, v in found.items() if v != "fits"}), (UNRESOLVED, {"app_still_valid"}))

    def test_a_question_counts_once(self):
        x = self.x
        first = x.launch.challenge(x.attempt)
        x.again()                                           # After a crash it is the same one.
        self.assertEqual(x.launch.challenge(x.attempt), first)
        answer = x.answer(first, boot="another")
        self.assertEqual((x.accept(answer)[0], x.launch.record["open"]), (UNRESOLVED, None))
        good = x.answer(first)
        verdict, found = x.accept(good)                     # A replay, also a better one.
        self.assertEqual((verdict, found["app_code"]), (UNRESOLVED, "missing"))
        second = x.launch.challenge(x.attempt)
        self.assertNotEqual(json.loads(second)["payload"], json.loads(first)["payload"])
        self.assertEqual(x.accept(good)[1]["app_code"], "missing")
        # Neither with the new number in the old one.
        self.assertEqual(x.accept(dict(good, nonce=x.answer(second)["nonce"]))[1]["app_code"], "missing")
        self.assertEqual(x.accept(x.answer(second))[0], CORROBORATED)

    def test_a_question_ends(self):
        x = self.x
        first = x.launch.challenge(x.attempt)
        answer = x.answer(first)
        w.Clock.shift = witness.OPEN_FOR + 1
        self.assertEqual(x.accept(answer)[1]["app_code"], "missing")
        second = x.launch.challenge(x.attempt)
        self.assertNotEqual(second, first)
        w.Clock.shift = 0                                   # A clock that was set back.
        self.assertEqual(x.accept(x.answer(second))[1]["app_code"], "missing")
        self.assertEqual(x.asked()[0], CORROBORATED)

    def test_a_crash_after_the_answer(self):
        """The question is used up on disk before the answer is judged."""
        x = self.x
        answer = x.answer(x.launch.challenge(x.attempt))
        kept = witness.from_ios
        witness.from_ios = lambda *a: (_ for _ in ()).throw(KeyboardInterrupt())
        try:
            with self.assertRaises(KeyboardInterrupt):
                x.accept(answer)
        finally:
            witness.from_ios = kept
        x.again()
        self.assertEqual((x.launch.record["open"], x.launch.record["verdict"]), (None, None))
        self.assertEqual(x.accept(answer)[0], UNRESOLVED)
        self.assertEqual(x.asked()[0], CORROBORATED)

    def test_other_files_say_nothing(self):
        """Also not against the app, and they don't use the question up."""
        x = self.x
        question = x.launch.challenge(x.attempt)
        good = x.answer(question)
        part = good["parts"]["host"]
        bad = [b"", b"{", b"[]", b"null", json.dumps(good).encode() + b" " * witness.MOST, json.dumps(good).encode().replace(b'"schema": 1', b'"schema": 1, "schema": 1'), b"[" * 60000]
        bad += [dict(good, more=1), {k: v for k, v in good.items() if k != "boot"}, dict(good, schema=2), dict(good, attempt="x"), dict(good, challenge="0" * 64), dict(good, sequence="7"),
                dict(good, os=27), dict(good, parts=[]), dict(good, parts={"host": 1})]
        bad += [dict(good, parts={"host": p}) for p in (dict(part, more=1), dict(part, code="X" * 40), dict(part, code="a" * 64), dict(part, certificate=1), dict(part, until=1.5), dict(part, until=True),
                                                        dict(part, groups="group"), dict(part, groups=[1]), dict(part, team=1), dict(part, profile="private text"))]
        for data in bad:
            verdict, found = x.accept(data)
            self.assertEqual((verdict, {found[k] for k in witness.FROM_APP}), (UNRESOLVED, {"missing"}), str(data)[:80])
        self.assertEqual(x.launch.challenge(x.attempt), question)
        self.assertEqual(x.accept(good)[0], CORROBORATED)

    def test_only_for_its_own_attempt(self):
        x, other = self.x, "11111111-1111-4111-8111-111111111111"
        before = dict(x.attempt, dispatched=False)
        for attempt in (dict(x.attempt, id=other), before):
            self.stops("could be asked", x.launch.challenge, attempt)
            self.stops("could be asked", x.launch.accept, attempt, None, x.reading())
        x.device.udid = "ANOTHER"
        question = x.launch.record["open"]
        self.stops("another iPhone", x.accept, None)
        self.assertEqual((x.launch.record["open"], x.launch.record["verdict"]), (question, None))
        new = witness.FirstLaunch(os.path.join(x.world.home, "new.json"))
        self.addCleanup(new.close)
        for attempt in (dict(before, kind="repair"), dict(before, kind="renew"), x.attempt):
            self.stops("only for a first installation", new.prepare, attempt)
        self.stops("could be asked", new.challenge, x.attempt)
        self.stops("can't be prepared", new.bind, before, (3, "b" * 64), x.marker, x.signer)
        said = new.prepare(before)
        self.assertEqual(new.prepare(before), said)         # Again after a crash: the same key.
        self.stops("another first launch", new.prepare, dict(before, id=other))
        marker = dict(x.plain, firstLaunch=said)
        for change in (((3, "b"), marker, x.signer), ((None, "b" * 64), marker, x.signer), ((3, "b" * 64), x.plain, x.signer), ((3, "b" * 64), x.marker, x.signer), ((3, "b" * 64), marker, "")):
            self.stops("Not everything", new.bind, before, *change)
        for change in ({"certificate": None}, {"code": {r: [] for r in x.attempt["code"]}}):
            self.stops("Not everything", new.bind, dict(before, **change), (3, "b" * 64), marker, x.signer)
        self.stops("could be asked", new.challenge, x.attempt)
        new.bind(before, (3, "b" * 64), marker, x.signer)
        self.stops("can't be prepared", new.bind, before, (3, "b" * 64), marker, x.signer)
        self.stops("prepared already", new.prepare, before)

    def test_one_owner(self):
        """At every step: no second one while it is open, also from another program, and nothing by one that was closed."""
        x, path = self.x, os.path.join(self.x.world.home, "owned.json")
        before = dict(x.attempt, dispatched=False)
        other = "import sys; from continuum_setup import witness, Stop\ntry:\n    witness.FirstLaunch(sys.argv[1])\nexcept Stop as e:\n    print('stopped' if 'already running' in str(e) else e)"

        def alone(kept):
            self.stops("already running", witness.FirstLaunch, path)
            r = subprocess.run([sys.executable, "-B", "-c", other, path], capture_output=True, text=True, timeout=60)
            self.assertEqual(r.stdout, "stopped\n", r.stderr[-300:])
            self.assertEqual(files.read(path), kept)

        def closed(old):
            """The one before can't do anything with what it knew."""
            kept = files.read(path)
            for step in (lambda: old.prepare(before), lambda: old.bind(before, (3, "b" * 64), x.marker, x.signer), lambda: old.challenge(x.attempt),
                         lambda: old.accept(x.attempt, None, x.reading()), lambda: old._save(verdict=None)):
                self.stops("not open any more", step)
            self.assertEqual(files.read(path), kept)
        one = witness.FirstLaunch(path)
        alone(None)
        marker = dict(x.plain, firstLaunch=one.prepare(before))
        alone(files.read(path))
        one.close()
        two = witness.FirstLaunch(path)                     # It has the same key, and goes on.
        self.assertEqual(two.prepare(before), marker["firstLaunch"])
        closed(one)
        two.bind(before, (3, "b" * 64), marker, x.signer)
        alone(files.read(path))
        two.close()
        three = witness.FirstLaunch(path)
        self.stops("can't be prepared", three.bind, before, (3, "b" * 64), marker, x.signer)
        x.device.apps[HOST][phone.MARKER] = marker
        question = three.challenge(x.attempt)
        good, bad = x.answer(question), x.answer(question, release="0" * 64)
        three.close()
        four = witness.FirstLaunch(path)
        self.assertEqual(four.accept(x.attempt, json.dumps(bad).encode(), x.reading())[0], CONTRADICTED)
        closed(three)                                       # It still has the question as open.
        self.assertIsNotNone(three.record["open"])
        self.stops("not open any more", three.accept, x.attempt, json.dumps(good).encode(), x.reading())
        four.close()
        five = witness.FirstLaunch(path)
        self.assertEqual(five.accept(x.attempt, json.dumps(good).encode(), x.reading())[0], CONTRADICTED)
        five.close()
        # It is read only once the lock is held: what was written right before that is seen.
        ended, kept = files.read(path), files.Lock
        files.write(path, json.dumps(dict(json.loads(ended), verdict=None)).encode())
        files.Lock = lambda name: (kept(name), files.write(path, ended))[0]
        try:
            six = witness.FirstLaunch(path)
        finally:
            files.Lock = kept
        self.assertEqual(six.record["verdict"], CONTRADICTED)
        six.close()
        # A damaged record doesn't keep the lock.
        files.write(path, b"{")
        for _ in range(2):
            self.stops("damaged", witness.FirstLaunch, path)

    def test_no_secret_leaves(self):
        """The question and the marker have the public half only, and say nothing about what is expected."""
        x = self.x
        question = x.launch.challenge(x.attempt)
        out = question + base64.b64decode(json.loads(question)["payload"]) + json.dumps(x.marker).encode()
        self.assertNotIn(x.launch.record["key"].encode(), out)
        asked = json.loads(base64.b64decode(json.loads(question)["payload"]))
        self.assertEqual(set(asked), {"schema", "attempt", "nonce", "identifier", "issued", "until"})
        self.assertEqual(os.stat(x.path).st_mode & 0o777, 0o600)
        one, two = x.marker["firstLaunch"], (x.fresh(), x.marker["firstLaunch"])[1]
        self.assertNotEqual(one["key"], two["key"])

    def test_a_damaged_record(self):
        x = self.x
        x.launch.challenge(x.attempt)
        good = json.loads(files.read(x.path))
        for bad in (b"", b"[]", b"null", *(json.dumps(dict(good, **c)).encode() for c in (
                {"schema": 2}, {"key": "AA=="}, {"attempt": "x"}, {"verdict": "proven"}, {"intent": 1}, {"open": {}}, {"open": dict(good["open"], nonce="AA==")}, {"open": dict(good["open"], until="x")}))):
            files.write(x.path, bad)
            self.stops("damaged", x.again)


if __name__ == "__main__":
    unittest.main()

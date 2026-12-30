"""Sign-in failures, offline: BariStore's own gsa.login and Apple's error codes (gsa.check), with pretend anisette servers and a
pretend Apple. What the terminal says afterwards (apple.Attempts) is only Continuum's words and numbers. Nothing reaches a server."""

import json
import os
import tempfile
import threading
import unittest

from baristore.apple import anisette, gsa

from continuum_setup import Stop, __main__ as program, apple

EMAIL, DUMMY = "someone@example.com", "not-a-real-password-7"
MAC = {"client_info": anisette.CURRENT_MAC_CLIENT_INFO, "user_agent": "akd/1.0"}


class Identity:
    def __init__(self, server):
        self.server, self.serial, self.forgotten = server, anisette.SERIAL, []

    def forget(self, serial=anisette.SERIAL):
        self.forgotten.append(serial)
        self.serial = serial


class Session:
    """What gsa.login needs of a GrandSlam."""

    def __init__(self, server, adv, how):
        self.anisette, self.anisette_lock = Identity(server), threading.Lock()
        self.info = anisette.claim_info(how, adv)


class Apple:
    """Answers each password step as told: an Apple error code (with words that must never be shown), 503, or signed in."""

    def __init__(self, *answers, servers=None):
        self.answers, self.asked, self.servers = list(answers), [], servers or {}

    def advertised(self, client, server):
        self.asked.append(("advertised", server))
        fault = self.servers.get(server)
        if fault:
            raise fault
        return dict(MAC)

    def srp_login(self, gs, email, password):
        self.asked.append(("password", gs.anisette.server))
        answer = self.answers.pop(0) if len(self.answers) > 1 else self.answers[0]
        if answer == "ok":
            return ("logged_in", {})
        if answer == 503:
            raise gsa.ServiceRefused("HTTP 503 for %s" % email)
        gsa.check({"Status": {"ec": answer, "em": "Apple's words: %s %s" % (email, password)}})


class Case(unittest.TestCase):
    def setUp(self):
        home = self.enterContext(tempfile.TemporaryDirectory())
        kept_env = os.environ.get("BARISTORE_HOME")
        os.environ["BARISTORE_HOME"] = home
        self.addCleanup(lambda: os.environ.__setitem__("BARISTORE_HOME", kept_env) if kept_env else os.environ.pop("BARISTORE_HOME"))
        kept = (dict(apple.REAL), apple.CHOSEN, apple.ANISETTE)
        self.addCleanup(self.restore, kept)

    def restore(self, kept):
        apple.REAL.clear()
        apple.REAL.update(kept[0])
        apple.CHOSEN, apple.ANISETTE = kept[1], kept[2]
        apple.restrict()

    def sign_in(self, fake):
        apple.REAL.update(advertised=fake.advertised, srp_login=fake.srp_login, GrandSlam=Session, app_token=lambda gs, a: None)
        apple.restrict()
        try:
            gsa.login(EMAIL, DUMMY, lambda p: None, lambda *a: None)
        except gsa.LoginError as e:
            return e
        return None

    def said(self):
        text = "\n".join(apple.record.lines())
        for secret in (EMAIL, DUMMY, "Apple's words", "example.com", "sidestore"):
            self.assertNotIn(secret, text)
        return text


class Refusals(Case):
    def test_environment_mismatch_on_both_servers(self):
        fake = Apple(gsa.MISMATCH)
        self.assertIsInstance(self.sign_in(fake), gsa.IdentityRefused)
        servers = {s for _, s in fake.asked}
        self.assertEqual(servers, {"https://new.ani.sidestore.io", "https://ani.sidestore.io"})       # The two chosen, no other.
        tries = [a for a in fake.asked if a[0] == "password"]
        self.assertLessEqual(len(tries), 2 * gsa.IDENTITIES)                                          # No larger budget.
        self.assertEqual(len(apple.record.tries), len(tries))
        text = self.said()
        self.assertIn("%d attempt(s), ended at: the password step (SRP)" % len(tries), text)
        self.assertIn("server new as current-mac: IdentityRefused, Apple code -29004 (identity refused (environment mismatch))", text)
        self.assertIn("server io as current-mac", text)
        self.assertIn("isn't about your password", text)
        self.assertIn("Don't sign in again for now", text)

    def test_new_identities_carry_the_serial_then_none(self):
        """BariStore 1.7.5: a server's first identity is made with anisette.SERIAL; once gsa.SERIAL_TRIES made with it were refused
        (counted over the whole sign-in), new ones are made without."""
        fake = Apple(gsa.MISMATCH)
        used = []
        real = fake.srp_login
        fake.srp_login = lambda gs, email, password: used.append(gs.anisette.serial) or real(gs, email, password)
        self.sign_in(fake)
        used = [(a, serial == anisette.SERIAL) for (_, a), serial in zip([x for x in fake.asked if x[0] == "password"], used)]
        new, io = "https://new.ani.sidestore.io", "https://ani.sidestore.io"
        self.assertEqual(used, [(new, True), (new, True)] + [(new, False)] * 3 + [(io, True)] + [(io, False)] * 4)

    def test_other_identity_refusals(self):
        for code in (-80045, -80046, -23782, -22410):
            fake = Apple(code)
            self.assertIsInstance(self.sign_in(fake), gsa.IdentityRefused)
            self.assertIn("Apple code %d" % code, self.said())

    def test_wrong_password_stops_at_once(self):
        for code in (-20101, -22406):
            fake = Apple(code)
            self.assertIsInstance(self.sign_in(fake), gsa.WrongPassword)
            self.assertEqual(len([a for a in fake.asked if a[0] == "password"]), 1)
            text = self.said()
            self.assertIn("1 attempt(s), ended at: the password step (SRP)", text)
            self.assertIn("WrongPassword, Apple code %d (wrong password)" % code, text)
            self.assertIn("appleid.apple.com", text)

    def test_locked_stops_at_once(self):
        fake = Apple(-20209)
        self.assertIsInstance(self.sign_in(fake), gsa.Stop)
        self.assertEqual(len([a for a in fake.asked if a[0] == "password"]), 1)
        self.assertIn("Apple asked to stop for now", self.said())

    def test_a_code_not_on_the_list_isnt_shown(self):
        self.sign_in(Apple(-12345))
        text = self.said()
        self.assertIn("Apple code not on the known list", text)
        self.assertNotIn("12345", text)

    def test_apple_503(self):
        self.assertIsInstance(self.sign_in(Apple(503)), gsa.ServiceRefused)
        text = self.said()
        self.assertIn("ServiceRefused", text)
        self.assertIn("HTTP 503", text)

    def test_no_anisette_server_answers(self):
        fault = anisette.Unanswered("%s did not answer for %s" % ("server", EMAIL))
        fake = Apple("ok", servers={"https://new.ani.sidestore.io": fault, "https://ani.sidestore.io": fault})
        self.sign_in(fake)
        self.assertEqual([a for a in fake.asked if a[0] == "password"], [])
        text = self.said()
        self.assertIn("server new: Unanswered", text)
        self.assertIn("server io: Unanswered", text)
        self.assertIn("Check Wi-Fi and the VPN", text)

    def test_the_second_server_signs_in(self):
        fault = anisette.Unanswered("x")
        self.assertIsNone(self.sign_in(Apple("ok", servers={"https://new.ani.sidestore.io": fault})))
        self.assertEqual(apple.record.tries[-1], ("io", anisette.CURRENT_MAC, "signed in", None))


class Servers(Case):
    def test_only_the_named_servers(self):
        apple.choose_servers("io,app")
        fake = Apple(gsa.MISMATCH)
        self.sign_in(fake)
        self.assertEqual({s for _, s in fake.asked}, {"https://ani.sidestore.io", "https://ani.sidestore.app"})
        self.assertIn("server app", self.said())

    def test_one_server(self):
        apple.choose_servers("new")
        fake = Apple(gsa.MISMATCH)
        self.sign_in(fake)
        self.assertEqual({s for _, s in fake.asked}, {"https://new.ani.sidestore.io"})

    def test_names_from_the_list_only(self):
        for text in ("", "new,io,app", "io,io", "evil", "https://evil.example", "new, evil", "IO"):
            with self.assertRaisesRegex(Stop, "one or two: new, io, app"):
                apple.choose_servers(text)
        self.assertEqual(apple.CHOSEN, ("new", "io"))

    def test_a_server_not_chosen_is_refused(self):
        apple.choose_servers("io")
        apple.restrict()
        from baristore import http
        with self.assertRaisesRegex(http.HttpError, "not allowed"):
            gsa.http_client().request("GET", "https://ani.sidestore.app/v3/client_info")
        with self.assertRaisesRegex(http.HttpError, "not allowed"):
            gsa.http_client().request("GET", "https://ani.sidestore.zip/v3/client_info")      # SideStore's, but not approved.

    def test_the_default_and_no_list_from_the_web(self):
        apple.restrict()
        self.assertEqual(anisette.servers(), ["https://new.ani.sidestore.io", "https://ani.sidestore.io"])
        self.assertEqual(anisette.policy(), (None, True))
        self.assertIsNone(anisette.refresh(failed=True))
        self.assertEqual(gsa.IDENTITIES, 5)


class Pin(unittest.TestCase):
    def test_new_identities_send_the_serial(self):
        """The change of BariStore 1.7.5 that the pin is moved for."""
        a = anisette.Anisette("https://new.ani.sidestore.io", dict(MAC))
        self.assertEqual(a.serial, anisette.SERIAL)
        pairs = dict(anisette.Headers("m", "o", "r", "d", a.serial).pairs())
        self.assertEqual(pairs["X-Apple-I-SRL-NO"], "C02000000000")
        self.assertEqual(gsa.SERIAL_TRIES, 2)



class Slam:
    """A GrandSlam for BariStore's real srp_login: the anisette headers and Apple's two steps each answer as told. `http.written`
    counts what left, as Continuum's Client does."""
    told = {}

    def __init__(self, server, adv, how):
        self.anisette, self.anisette_lock = Identity(server), threading.Lock()
        self.info = anisette.claim_info(how, adv)
        self.http = type("Sent", (), {})()
        self.http.written = {}

    def url(self, key):
        return "https://gsa.apple.com/grandslam/GsService2"

    def headers(self):
        fault = self.told.get("headers")
        if fault:
            raise fault
        return type("H", (), {"cpd": lambda self: {}})()

    def plist_post(self, url, body, extra=None):
        step = body["Request"]["o"]
        answer = self.told.get(step)
        if isinstance(answer, tuple):                           # (bytes left first?, the fault)
            if answer[0]:
                self.http.written["GsService2"] = self.http.written.get("GsService2", 0) + 1
            raise answer[1]
        self.http.written["GsService2"] = self.http.written.get("GsService2", 0) + 1
        if step == "init":
            return {"s": b"salt-salt-salt-1", "B": (7).to_bytes(256, "big"), "i": 1000, "c": "c", "sp": "s2k"}
        return answer


def caused(outer, inner):
    try:
        raise inner
    except BaseException as e:
        try:
            raise outer from e
        except BaseException as o:
            return o


class Beneath(Case):
    """What was under a plain Other at the password step (seen on the owner's iPhone on 1888563: four attempts, all "Other")."""

    def sign_in_with(self, **told):
        Slam.told = told
        apple.REAL.update(advertised=Apple("ok").advertised, GrandSlam=Slam, app_token=lambda gs, a: None)
        apple.restrict()
        try:
            gsa.login(EMAIL, DUMMY, lambda p: None, lambda *a: None)
        except gsa.LoginError as e:
            return e
        raise AssertionError("signed in")

    def test_the_anisette_headers(self):
        for fault, words in ((anisette.Unusable("https://new.ani.sidestore.io: Apple's words"), "the anisette server couldn't be used"),
                             (anisette.Unanswered("https://ani.sidestore.io did not answer"), "the anisette server didn't answer")):
            e = self.sign_in_with(headers=fault)
            self.assertEqual(apple.outcome(e), "Other")                       # What the terminal said before: nothing more.
            text = self.said()
            self.assertIn("server new as current-mac: while getting the anisette headers (%s)" % words, text)
            self.assertIn("The password proof reached Apple in 0 of", text)

    def test_apple_s_first_step(self):
        cases = ((caused(RuntimeError("HTTP 502 from Apple: <html>Apple's words someone@example.com</html>"), ValueError("x")), "HTTP 502 from Apple"),
                 (caused(RuntimeError("the answer broke off: reset"), gsa.http.HttpError("the answer broke off: reset")), "the connection failed"),
                 (caused(RuntimeError("this address is not allowed"), gsa.http.HttpError("this address is not allowed")), "an address Continuum doesn't allow"),
                 (RuntimeError("Apple answered with something that is not a plist: <html>Apple's words</html>"), "Apple's answer wasn't readable"))
        for fault, words in cases:
            self.sign_in_with(init=(False, fault))
            text = self.said()
            self.assertIn("at Apple's first step (the name) (%s)" % words, text)
            self.assertIn("The password proof reached Apple in 0 of", text)
            self.assertNotIn("<html>", text)

    def test_apple_s_second_step(self):
        self.sign_in_with(complete=(True, caused(RuntimeError("the answer broke off: timed out"),
                                                 gsa.http.HttpError("the answer broke off: timed out", True))))
        text = self.said()
        self.assertIn("at Apple's second step (the password proof) (no answer in time)", text)
        tries = len(apple.record.tries)
        self.assertIn("The password proof reached Apple in %d of %d attempt(s)." % (tries, tries), text)

    def test_the_proof_not_sent(self):
        self.sign_in_with(complete=(False, caused(RuntimeError("no answer"), gsa.http.HttpError("no answer"))))
        self.assertIn("The password proof reached Apple in 0 of", self.said())

    def test_apple_s_proof_doesnt_match(self):
        self.sign_in_with(complete={"M2": b"\0" * 32, "spd": b"x"})
        self.assertIn("at Apple's second step (the password proof) (Apple's proof didn't match)", self.said())

    def test_a_wrong_password_still_says_so(self):
        e = self.sign_in_with(complete={"Status": {"ec": -20101, "em": "Apple's words"}})
        self.assertIsInstance(e, gsa.WrongPassword)
        text = self.said()
        self.assertIn("WrongPassword, Apple code -20101 (wrong password)", text)
        self.assertIn("The password proof reached Apple in 1 of 1 attempt(s).", text)

    def test_apple_s_words_and_the_servers_are_never_shown(self):
        self.sign_in_with(headers=RuntimeError("https://new.ani.sidestore.io: Apple's words someone@example.com"))
        text = self.said()
        self.assertIn("while getting the anisette headers", text)
        self.assertNotIn("(", text.split("headers")[-1].split("\n")[0])        # Nothing known beneath: no words for it.


class Terminal(unittest.TestCase):
    def test_the_lines_follow_a_failed_sign_in_on_the_terminal_only(self):
        said, kept = [], (program.say, apple.Attempts)

        class Failed:
            def __init__(self, *a, **k):
                pass

            def run(self):
                apple.record.tries.append(("new", anisette.CURRENT_MAC, "IdentityRefused", gsa.MISMATCH))
                apple.record.failed = "password"
                raise Stop("The sign-in stopped (IdentityRefused).")
        from continuum_setup import signin
        real = signin.SignIn
        signin.SignIn, program.say = Failed, said.append
        try:
            with self.assertRaisesRegex(Stop, "IdentityRefused"):
                program.sign_in(lambda *a: None)
        finally:
            signin.SignIn, program.say = real, kept[0]
        self.assertTrue(said[0].startswith("Sign-in diagnostic"))
        self.assertIn("Apple code -29004", "\n".join(said))

    def test_nothing_when_nothing_was_attempted(self):
        self.assertEqual(apple.Attempts().lines(), [])


if __name__ == "__main__":
    unittest.main()

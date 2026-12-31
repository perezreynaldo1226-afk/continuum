"""Sign-in failures, offline: BariStore's own gsa.login and Apple's error codes (gsa.check), with pretend anisette servers and a
pretend Apple. What the terminal says afterwards (apple.Attempts) is only Continuum's words and numbers. Nothing reaches a server."""

import json
import os
import tempfile
import threading
import unittest

from baristore.apple import anisette, gsa, portal

from continuum_setup import Stop, __main__ as program, apple

EMAIL, DUMMY = "someone@example.com", "not-a-real-password-7"
GRAND_SLAM = apple.REAL["GrandSlam"]           # BariStore's own, before any test puts a pretend one in its place.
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
        except (gsa.LoginError, apple.AuthStopped) as e:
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
        self.assertIsInstance(self.sign_in(fake), apple.AuthStopped)
        servers = {s for _, s in fake.asked}
        self.assertEqual(servers, {"https://new.ani.sidestore.io"})
        tries = [a for a in fake.asked if a[0] == "password"]
        self.assertEqual(len(tries), 1)  # No fallback after the first failed login.
        self.assertEqual(len(apple.record.tries), len(tries))
        text = self.said()
        self.assertIn("%d attempt(s), ended at: the password step (SRP)" % len(tries), text)
        self.assertIn("server new as current-mac: IdentityRefused, Apple code -29004 (identity refused (environment mismatch))", text)
        self.assertNotIn("server io as current-mac", text)
        self.assertIn("does not confirm a wrong password", text)
        self.assertIn("Don't sign in again for now", text)

    def test_identity_refusal_does_not_replace_the_identity(self):
        fake = Apple(gsa.MISMATCH)
        used = []
        real = fake.srp_login
        fake.srp_login = lambda gs, email, password: used.append(gs.anisette) or real(gs, email, password)
        self.assertIsInstance(self.sign_in(fake), apple.AuthStopped)
        self.assertEqual(len(used), 1)
        self.assertEqual(used[0].serial, anisette.SERIAL)
        self.assertEqual(used[0].forgotten, [])

    def test_other_identity_refusals(self):
        for code in (-80045, -80046, -23782, -22410):
            fake = Apple(code)
            self.assertIsInstance(self.sign_in(fake), apple.AuthStopped)
            self.assertIn("Apple code %d" % code, self.said())

    def test_wrong_password_stops_at_once(self):
        for code in (-20101, -22406):
            fake = Apple(code)
            self.assertIsInstance(self.sign_in(fake), gsa.WrongPassword)
            self.assertEqual(len([a for a in fake.asked if a[0] == "password"]), 1)
            text = self.said()
            self.assertIn("1 attempt(s), ended at: the password step (SRP)", text)
            self.assertIn("WrongPassword, Apple code %d (%s)" % (code, apple.CODES[code]), text)
            self.assertIn("Apple Settings", text)

    def test_locked_stops_at_once(self):
        fake = Apple(-20209)
        self.assertIsInstance(self.sign_in(fake), gsa.Stop)
        self.assertEqual(len([a for a in fake.asked if a[0] == "password"]), 1)
        self.assertIn("Apple asked to stop for now", self.said())

    def test_a_code_not_on_the_list_isnt_shown(self):
        # This fake session can't be followed, so whether a proof left can't be told: a plain Refused then stops, no other server.
        self.assertIsInstance(self.sign_in(Apple(-12345)), apple.ProofUnclear)
        self.assertEqual(len(apple.record.tries), 1)
        text = self.said()
        self.assertIn("Apple code not on the known list", text)
        self.assertNotIn("12345", text)

    def test_apple_503(self):
        self.assertIsInstance(self.sign_in(Apple(503)), apple.AuthStopped)
        self.assertEqual(len(apple.record.tries), 1)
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
        fake = Apple(gsa.MISMATCH, servers={apple.SERVERS["io"]: anisette.Unanswered("offline")})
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
    told, counter = {}, True

    def __init__(self, server, adv, how):
        self.anisette, self.anisette_lock = Identity(server), threading.Lock()
        self.info = anisette.claim_info(how, adv)
        self.http = type("Sent", (), {})()
        if self.counter is True:
            self.http.written = {}
        elif self.counter is not False:                         # A count that isn't BariStore's: as it is, a copy each time, never added to
            self.http.written = __import__("copy").deepcopy(self.counter)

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
        if step == "complete" and self.told.get("during"):
            self.told["during"](self.http)                      # Something done to the count while the proof is posted
        written = getattr(self.http, "written", None) if self.counter is True else None
        if not isinstance(written, dict):
            written = None
        if isinstance(answer, tuple):                           # (bytes left first?, the fault)
            if answer[0] and written is not None:
                written["GsService2"] = written.get("GsService2", 0) + 1
            raise answer[1]
        if written is not None:
            written["GsService2"] = written.get("GsService2", 0) + 1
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

    def setUp(self):
        super().setUp()
        Slam.told, Slam.counter = {}, True

    def sign_in_with(self, counter=True, **told):
        Slam.told = told
        Slam.counter = counter
        apple.REAL.update(advertised=Apple("ok").advertised, GrandSlam=Slam, app_token=lambda gs, a: None)
        apple.restrict()
        try:
            gsa.login(EMAIL, DUMMY, lambda p: None, lambda *a: None)
        except (gsa.LoginError, apple.AuthStopped) as e:
            return e
        raise AssertionError("signed in")

    def test_the_anisette_headers(self):
        for fault, words in ((anisette.Unusable("https://new.ani.sidestore.io: Apple's words"), "the anisette server couldn't be used"),
                             (anisette.Unanswered("https://ani.sidestore.io did not answer"), "the anisette server didn't answer")):
            e = self.sign_in_with(headers=fault)
            self.assertIsInstance(e, apple.AuthStopped)
            self.assertEqual(apple.record.tries[-1][2], "Other")
            text = self.said()
            self.assertIn("server new as current-mac: while getting the anisette headers (%s)" % words, text)
            self.assertNotIn("password-proof request", text)                  # Never reached.
            self.assertEqual(len(apple.record.tries), 1)

    def test_apple_s_first_step(self):
        cases = ((caused(RuntimeError("HTTP 502 from Apple: <html>Apple's words someone@example.com</html>"), ValueError("x")), "HTTP 502 from Apple"),
                 (caused(RuntimeError("the answer broke off: reset"), gsa.http.HttpError("the answer broke off: reset")), "the connection failed"),
                 (caused(RuntimeError("this address is not allowed"), gsa.http.HttpError("this address is not allowed")), "an address Continuum doesn't allow"),
                 (RuntimeError("Apple answered with something that is not a plist: <html>Apple's words</html>"), "Apple's answer wasn't readable"))
        for fault, words in cases:
            self.sign_in_with(init=(False, fault))
            text = self.said()
            self.assertIn("at Apple's first step (the name) (%s)" % words, text)
            self.assertNotIn("password-proof request", text)
            self.assertNotIn("<html>", text)

    def test_a_proof_that_may_have_left_stops_the_sign_in(self):
        """Some of it was written (the headers, or part of the body) and then the answer was lost: it may have been sent. No other server or
        identity is tried, so no proof is sent again."""
        e = self.sign_in_with(complete=(True, caused(RuntimeError("the answer broke off: timed out"),
                                                     gsa.http.HttpError("the answer broke off: timed out", True))))
        self.assertIsInstance(e, apple.ProofUnclear)
        self.assertEqual(len(apple.record.tries), 1)
        text = self.said()
        self.assertIn("at Apple's second step (the password proof) (no answer in time)", text)
        self.assertIn("The password-proof request may have been sent in 1 attempt(s). Whether Apple received it isn't known.", text)
        self.assertIn("no proof was sent again", text)
        self.assertNotIn("reached Apple", text)

    def test_503_after_possible_proof_never_retries(self):
        e = self.sign_in_with(complete=(True, RuntimeError("HTTP 503 from Apple")))
        self.assertIsInstance(e, apple.AuthStopped)
        self.assertEqual(len(apple.record.tries), 1)
        self.assertEqual(apple.record.proof, "sent")
        self.assertIn("ServiceRefused", self.said())

    def test_mismatch_after_possible_proof_never_retries(self):
        e = self.sign_in_with(complete={"Status": {"ec": gsa.MISMATCH}})
        self.assertIsInstance(e, apple.AuthStopped)
        self.assertEqual(len(apple.record.tries), 1)
        self.assertEqual(apple.record.proof, "sent")

    def test_503_after_account_name_never_retries(self):
        e = self.sign_in_with(init=(True, RuntimeError("HTTP 503 from Apple")))
        self.assertIsInstance(e, apple.AuthStopped)
        self.assertEqual(len(apple.record.tries), 1)
        self.assertIsNone(apple.record.proof)

    def test_no_code_cannot_retry_the_full_login(self):
        def login_on(gs, email, password, ask):
            gsa.second_factor(gs, {}, False, False, ask)
        apple.REAL.update(advertised=Apple("ok").advertised, GrandSlam=Slam, login_on=login_on,
                          second_factor=lambda *a: (_ for _ in ()).throw(gsa.NoCode("no code")))
        apple.restrict()
        with self.assertRaises(apple.AuthStopped):
            gsa.login(EMAIL, DUMMY, lambda p: None, lambda *a: None)
        self.assertEqual(len(apple.record.tries), 1)
        self.assertIn("NoCode", self.said())

    def test_a_proof_that_never_left(self):
        """The proof broke before it was written, but the account-bearing init already ran. Do not retry."""
        self.sign_in_with(complete=(False, caused(RuntimeError("no answer"), gsa.http.HttpError("no answer"))))
        tries = len(apple.record.tries)
        self.assertEqual(tries, 1)
        text = self.said()
        self.assertIn("The password-proof request wasn't sent in %d attempt(s)." % tries, text)
        self.assertIn("no proof was sent again", text)

    def test_no_counter_is_unknown_and_stops(self):
        e = self.sign_in_with(counter=False, complete=(True, caused(RuntimeError("no answer"), gsa.http.HttpError("no answer"))))
        self.assertIsInstance(e, apple.ProofUnclear)
        self.assertIn("The password-proof request can't be told in 1 attempt(s).", self.said())

    def test_a_count_that_can_t_be_read_is_unknown_and_stops(self):
        """Not a dict, or a value that isn't a whole number at or above zero: even a proof that would read "wasn't sent" is unknown."""
        for counter in ("not a count", ["GsService2"], {"GsService2": -1}, {"GsService2": True}, {"GsService2": 1.0}, {"x": "1"},
                        type("NotBariStores", (dict,), {})(GsService2=0)):
            with self.subTest(counter=counter):
                e = self.sign_in_with(counter=counter, complete=(False, caused(RuntimeError("no answer"), gsa.http.HttpError("no answer"))))
                self.assertIsInstance(e, apple.ProofUnclear)
                self.assertEqual(len(apple.record.tries), 1)
                self.assertIn("The password-proof request can't be told in 1 attempt(s).", self.said())

    def test_a_count_reset_or_replaced_while_the_proof_is_posted(self):
        for during in (lambda http: http.written.clear(),                               # Reset: lower than before.
                       lambda http: setattr(http, "written", {"GsService2": 9}),        # Replaced, even if higher.
                       lambda http: setattr(http, "written", dict(http.written)),       # Replaced, even if equal.
                       lambda http: delattr(http, "written"),
                       lambda http: http.written.update(GsService2=-5)):
            with self.subTest():
                e = self.sign_in_with(complete=(False, caused(RuntimeError("no answer"), gsa.http.HttpError("no answer"))), during=during)
                self.assertIsInstance(e, apple.ProofUnclear)
                self.assertEqual(len(apple.record.tries), 1)
                self.assertIn("can't be told in 1 attempt(s)", self.said())
        with self.subTest("unreadable before, readable after"):
            e = self.sign_in_with(counter={"GsService2": -1}, during=lambda http: http.written.update(GsService2=5),
                                  complete=(False, caused(RuntimeError("no answer"), gsa.http.HttpError("no answer"))))
            self.assertIsInstance(e, apple.ProofUnclear)
            self.assertEqual(len(apple.record.tries), 1)
            self.assertIn("can't be told in 1 attempt(s)", self.said())

    def test_a_valid_count_without_the_target_yet_is_zero(self):
        record = apple.Attempts()
        gs = Slam("https://new.ani.sidestore.io", dict(MAC), anisette.CURRENT_MAC)
        gs.http.written = {"midStartProvisioning": 2}                         # Valid, and no proof counted yet.
        Slam.told = {"complete": (False, RuntimeError("no answer"))}
        record.follow(gs)
        record.phase = "password"
        with self.assertRaises(RuntimeError):
            gs.plist_post("https://gsa.apple.com/grandslam/GsService2", {"Request": {"o": "complete"}})
        self.assertEqual(record.proof, "not")

    def test_a_session_that_can_t_be_followed_is_unknown_and_stops(self):
        class Blind(Slam):
            plist_post = None
        def login_on(gs, email, password, ask):
            raise gsa.Other("Apple's words")
        apple.REAL.update(advertised=Apple("ok").advertised, GrandSlam=Blind, login_on=login_on)
        apple.restrict()
        with self.assertRaises(apple.ProofUnclear):
            gsa.login(EMAIL, DUMMY, lambda p: None, lambda *a: None)
        self.assertEqual(len(apple.record.tries), 1)
        self.assertTrue(apple.record.blind)

    def test_apple_s_proof_doesnt_match(self):
        e = self.sign_in_with(complete={"M2": b"\0" * 32, "spd": b"x"})
        self.assertIsInstance(e, apple.ProofUnclear)                          # It was sent, and the end is unclear.
        self.assertIn("at Apple's second step (the password proof) (Apple's proof didn't match)", self.said())

    def test_a_wrong_password_still_says_so(self):
        e = self.sign_in_with(complete={"Status": {"ec": -20101, "em": "Apple's words"}})
        self.assertIsInstance(e, gsa.WrongPassword)                           # A clear answer: as before, not ProofUnclear.
        text = self.said()
        self.assertIn("WrongPassword, Apple code -20101 (wrong password)", text)
        self.assertIn("The password-proof request may have been sent in 1 attempt(s).", text)

    def test_a_sent_proof_is_counted_on_success_too(self):
        record = apple.Attempts()
        gs = Slam("https://new.ani.sidestore.io", dict(MAC), anisette.CURRENT_MAC)
        Slam.told, Slam.counter = {"complete": {"ok": True}}, True
        record.follow(gs)
        record.phase = "password"
        gs.plist_post("https://gsa.apple.com/grandslam/GsService2", {"Request": {"o": "complete"}})
        self.assertEqual((record.part, record.proof), ("proof", "sent"))
        gs.http.written["Other"] = 9                                          # Another request's count is not this one's.
        gs.plist_post("https://gsa.apple.com/grandslam/GsService2", {"Request": {"o": "init"}})
        self.assertEqual(record.proof, "sent")

    def test_only_the_proof_request_s_own_count(self):
        """Bytes of another request (provisioning, say) during the proof don't make it sent; two proofs in one attempt keep the stronger."""
        record = apple.Attempts()
        gs = Slam("https://new.ani.sidestore.io", dict(MAC), anisette.CURRENT_MAC)
        real = gs.plist_post

        def elsewhere(url, body, extra=None):
            gs.http.written["midStartProvisioning"] = gs.http.written.get("midStartProvisioning", 0) + 1
            raise RuntimeError("no answer")
        gs.plist_post = elsewhere
        record.follow(gs)
        record.phase = "password"
        with self.assertRaises(RuntimeError):
            gs.plist_post("https://gsa.apple.com/grandslam/GsService2", {"Request": {"o": "complete"}})
        self.assertEqual(record.proof, "not")
        gs.plist_post = real
        Slam.told = {"complete": {"ok": True}}
        record.follow(gs)
        gs.plist_post("https://gsa.apple.com/grandslam/GsService2", {"Request": {"o": "complete"}})
        self.assertEqual(record.proof, "sent")
        gs.plist_post = elsewhere
        record.follow(gs)
        with self.assertRaises(RuntimeError):
            gs.plist_post("https://gsa.apple.com/grandslam/GsService2", {"Request": {"o": "complete"}})
        self.assertEqual(record.proof, "sent")                                # The stronger of the two stays.

    def test_the_page_doesn_t_say_apple_refused(self):
        from continuum_setup import signin
        page = signin.SignIn.__new__(signin.SignIn)
        page.cancelled = threading.Event()
        self.assertEqual(page.explain(apple.ProofUnclear()), signin.FAILED % "ProofUnclear")
        self.assertNotIsInstance(apple.ProofUnclear(), (gsa.LoginError,))     # So gsa.login doesn't catch it and try again.

    def test_the_code_and_token_steps_keep_their_names(self):
        def login_on(gs, email, password, ask):
            gsa.second_factor(gs, {}, False, False, ask)
        apple.REAL.update(advertised=Apple("ok").advertised, GrandSlam=Slam, login_on=login_on,
                          second_factor=lambda *a: (_ for _ in ()).throw(gsa.Other("Apple's words")))
        apple.restrict()
        Slam.told = {}
        with self.assertRaises(apple.AuthStopped):
            gsa.login(EMAIL, DUMMY, lambda p: None, lambda *a: None)
        text = self.said()
        self.assertIn("at the verification code", text)
        self.assertNotIn("before the password step", text)
        self.assertNotIn("password-proof request", text)

    def test_apple_s_words_and_the_servers_are_never_shown(self):
        self.sign_in_with(headers=RuntimeError("https://new.ani.sidestore.io: Apple's words someone@example.com"))
        text = self.said()
        self.assertIn("while getting the anisette headers", text)
        self.assertNotIn("(", text.split("headers")[-1].split("\n")[0])        # Nothing known beneath: no words for it.

class Answer:
    def __init__(self, status, body=None):
        self.status, self.body = status, body

    @property
    def ok(self):
        return 200 <= self.status < 300

    def close(self):
        pass

    def read(self):
        return b""

    def json(self):
        if isinstance(self.body, Exception):
            raise self.body
        return self.body


class HeaderServers:
    """Each anisette server's answer to /v3/get_headers: a status, "timeout", "dns", "unreadable" or "no headers"."""

    def __init__(self, **answers):
        self.answers, self.asked = answers, []

    def post(self, url, json=None, timeout=None, redirects=0):
        server = apple.alias(url.rsplit("/v3/", 1)[0])
        self.asked.append(server)
        answer = self.answers[server]
        if answer == "timeout":
            raise caused(gsa.http.HttpError("it did not answer in time", True), TimeoutError("timed out"))
        if answer == "dns":
            raise caused(gsa.http.HttpError("DNS lookup failed (nodename nor servname provided)"), apple.socket.gaierror(8, "x"))
        if answer == "unreadable":
            return Answer(200, ValueError("Expecting value: line 1 column 1 (char 0)"))
        if answer == "no headers":
            return Answer(200, {"result": "GetHeadersError", "message": "Apple's words someone@example.com"})
        return Answer(answer)


class AnisetteSlam(Slam):
    """Use pinned Anisette.headers and provisioning, but every wire action is a fake."""
    def __init__(self, server, adv, how):
        super().__init__(server, adv, how)
        self.anisette = anisette.Anisette(server, self.info)
        self.anisette.adi_pb = b"test-only" if self.told.get("existing") else None
        self.http = HeaderServers(**self.told["headers"])
        self.http.written = {}

    def headers(self):
        return GRAND_SLAM.headers(self)

    def url(self, key):
        return "https://gsa.apple.com/" + key

    def plist_post(self, url, body, extra=None):
        assert body["Request"].get("o") is None, "SRP must not run in these failed-header fixtures"
        if self.told.get("exchange"):
            raise self.told["exchange"]
        return {"spim": "dummy", "ptm": "dummy", "tk": "dummy"}


class ProvisionSocket:
    def __init__(self, messages):
        self.messages, self.sent, self.closed = iter(messages), 0, False

    def next_text(self, timeout):
        item = next(self.messages)
        return None if item is None else json.dumps(item)

    def send_text(self, text):
        self.sent += 1

    def close(self):
        self.closed = True


class DuringSignIn(Case):
    def run_fault(self, *, existing=False, headers=None, socket_fault=None, messages=(), exchange=None, advertised_fault=None):
        sockets, opened = [], []
        AnisetteSlam.told = {"existing": existing, "headers": headers or {"new": 503, "io": "timeout"}, "exchange": exchange}

        def socket_(url, timeout):
            opened.append(apple.alias("https" + url[3:].split("/v3/")[0]))
            if socket_fault:
                raise socket_fault
            sock = ProvisionSocket(messages)
            sockets.append(sock)
            return sock

        advertised = Apple("ok", servers=advertised_fault).advertised
        apple.REAL.update(advertised=advertised, GrandSlam=AnisetteSlam, websocket=socket_)
        apple.restrict()
        with self.assertRaises(apple.AuthStopped):
            gsa.login(EMAIL, DUMMY, lambda p: self.fail("asked for verification"), lambda *a: None)
        self.assertTrue(all(sock.closed for sock in sockets))
        self.assertIsNone(apple.record.provisioning)
        return self.said(), opened

    def test_fetch_errors_from_each_actual_server_before_srp(self):
        text, opened = self.run_fault(existing=True)
        self.assertEqual(opened, [])
        self.assertEqual(len(apple.record.anisette_failures), 1)
        for _, server, claim_, proof, events in apple.record.anisette_failures:
            self.assertIsNone(proof)
            self.assertEqual(len(events), 2)
            self.assertEqual({e[2]: e[3] for e in events}, {"new": "HTTP 503", "io": "no answer in time"})
            self.assertIn("server %s as %s), anisette details:" % (server, claim_), text)
        self.assertIn("header request, server new: HTTP 503", text)
        self.assertIn("header request, server io: no answer in time", text)
        self.assertIn("Password proof: proof stage not recorded.", text)

    def test_websocket_refusal_is_distinguished_and_redacted(self):
        text, opened = self.run_fault(socket_fault=gsa.http.HttpError("no WebSocket: HTTP/1.1 503 Apple's words " + EMAIL))
        self.assertEqual(len(opened), 1)
        self.assertIn("provisioning WebSocket, server new: WebSocket HTTP 503", text)
        self.assertIn("identity provisioning, server new: WebSocket HTTP 503", text)
        self.assertNotIn("header request", text)
        self.assertNotIn("HTTP/1.1", text)

    def test_websocket_opened_then_provisioning_failed(self):
        text, _ = self.run_fault(messages=[None])
        self.assertIn("provisioning WebSocket, server new: opened", text)
        self.assertIn("identity provisioning, server new: an answer that couldn't be used", text)
        self.assertNotIn("header request", text)

    def test_apple_provisioning_error_not_mistaken_for_header_http(self):
        text, _ = self.run_fault(messages=[{"result": "GiveStartProvisioningData"}],
                                 exchange=RuntimeError("HTTP 429 from Apple: " + DUMMY))
        self.assertIn("Apple provisioning exchange, server new: HTTP 429 from Apple", text)
        self.assertIn("identity provisioning, server new: HTTP 429 from Apple", text)
        self.assertNotIn("header request", text)

    def test_provisioning_success_then_header_failure(self):
        text, _ = self.run_fault(messages=[{"result": "GiveIdentifier"}, {"result": "ProvisioningSuccess", "adi_pb": "ZHVtbXk="}])
        self.assertIn("identity provisioning, server new: completed", text)
        self.assertIn("header request, server new: HTTP 503", text)
        self.assertNotIn("ZHVtbXk", text)

    def test_advertise_failure_does_not_shift_password_diagnostic(self):
        text, _ = self.run_fault(existing=True, advertised_fault={apple.SERVERS["new"]: anisette.Unanswered(DUMMY)})
        self.assertIn("server new: asking the anisette server", text)
        self.assertIn("server io as current-mac: while getting the anisette headers", text)
        self.assertIn("Attempt 2 (server io as current-mac), anisette details:", text)


class AfterSignIn(Case):
    """The sign-in finished, and the team list's anisette data couldn't be had (the owner's run on 4f70f37: "signed in", then
    HeadersUnavailable, said as "ended at: the developer token"). BariStore's own Portal, GrandSlam.portal_headers and Anisette,
    with pretend anisette servers."""

    def teams(self, earlier=(), **answers):
        self.assertIsNone(self.sign_in(Apple("ok")))
        self.assertEqual(apple.record.tries[-1][2], "signed in")
        apple.record.asked.extend(earlier)                                     # Asked during the sign-in itself.
        identity = anisette.Anisette.__new__(anisette.Anisette)
        identity.server = identity.via = "https://new.ani.sidestore.io"
        identity.info, identity.keychain_id, identity.adi_pb, identity.serial = dict(MAC), b"k" * 16, b"adi", ""
        servers = HeaderServers(**answers)
        gs = type("Fresh", (), {"portal_headers": GRAND_SLAM.portal_headers})()
        gs.anisette_lock, gs.recent, gs.failed_headers, gs.anisette, gs.http = threading.Lock(), None, None, identity, servers
        account = type("Account", (), {"xcode_token": "t", "adsid": "a", "ended": False})()
        with self.assertRaises(portal.PortalError) as caught:
            portal.Portal(gs, account).call("listTeams")
        return caught.exception, servers

    def test_no_anisette_data_for_the_team_list(self):
        e, servers = self.teams(earlier=[("password", "new", "HTTP 502")], new=503, io="timeout")
        self.assertIsInstance(e, portal.HeadersUnavailable)
        self.assertEqual(servers.asked, ["new", "io"])                       # BariStore's own order: no other server.
        text = self.said()
        self.assertIn("ended at: the team list", text)
        self.assertNotIn("developer token", text)
        self.assertIn("After the sign-in: at the team list, HeadersUnavailable (the anisette server couldn't be used).", text)
        self.assertIn("Anisette data for it: server new: HTTP 503; server io: no answer in time.", text)
        self.assertNotIn("502", text)
        self.assertIn(apple.ADVICE_AFTER["HeadersUnavailable"], text)
        with self.assertRaises(portal.PortalError):                           # A later failure doesn't take its place.
            portal.Portal(type("Gone", (), {"portal_headers": lambda self: (_ for _ in ()).throw(RuntimeError("x")),
                                            "http": HeaderServers()})(), None).call("listAppIds", "T")
        later = self.said()
        self.assertIn("ended at: the team list", later)
        self.assertIn("After the sign-in: at the team list, HeadersUnavailable", later)
        self.assertNotIn("developer services", later)

    def test_an_unreadable_answer_and_no_name(self):
        e, _ = self.teams(new="unreadable", io="dns")
        self.assertIsInstance(e, portal.HeadersUnavailable)
        self.assertIn("Anisette data for it: server new: an answer that couldn't be used; server io: the name wasn't found (DNS).",
                      self.said())

    def test_a_server_that_doesn_t_take_the_identity(self):
        e, _ = self.teams(new=503, io="no headers")
        self.assertIsInstance(e, portal.SessionEnded)
        text = self.said()
        self.assertIn("After the sign-in: at the team list, SessionEnded", text)
        self.assertIn("server io: no headers", text)
        self.assertIn(apple.ADVICE_AFTER["SessionEnded"], text)

    def test_later_requests_are_the_developer_services(self):
        self.assertIsNone(self.sign_in(Apple("ok")))
        portal_ = portal.Portal(type("Gone", (), {"portal_headers": lambda self: (_ for _ in ()).throw(RuntimeError("x")), "http": HeaderServers()})(), None)
        with self.assertRaises(portal.HeadersUnavailable):
            portal_.call("listAppIds", "T")
        self.assertIn("After the sign-in: at the developer services, HeadersUnavailable.", self.said())

    def test_the_page_still_says_only_the_type(self):
        from continuum_setup import signin
        page = signin.SignIn.__new__(signin.SignIn)
        page.cancelled = threading.Event()
        self.assertEqual(page.explain(portal.HeadersUnavailable("https://new.ani.sidestore.io: HTTP 503")),
                         signin.FAILED % "HeadersUnavailable")


class Front:
    """Continuum's client for the preflight: each host's answer to HEAD /, each anisette server's to client_info."""
    told = {}

    def __init__(self, timeout=None, fresh=None):
        self.asked = []

    def _answer(self, url):
        host = url.split("/")[2]
        self.asked.append(host)
        answer = self.told.get(host, 200)
        if isinstance(answer, BaseException):
            raise answer
        if answer == "dns":
            raise caused(gsa.http.HttpError("DNS lookup failed (nodename nor servname provided)"), apple.socket.gaierror(8, "x"))
        if answer == "tls":
            raise caused(gsa.http.HttpError("TLS certificate not trusted (self-signed certificate in certificate chain)"),
                         apple.ssl.SSLCertVerificationError("self-signed certificate in certificate chain"))
        return Answer(answer, dict(MAC))

    def head(self, url, **more):
        return self._answer(url)

    def get(self, url, **more):
        return self._answer(url)


class Found:
    closed = False

    def close(self):
        self.closed = True


class Preflight(Case):
    """Before the sign-in, with no Apple ID: Apple, the anisette servers, the network and the iPhone, in fixed words."""

    def pretend(self, told=None, wifi=True):
        from baristore.pairing import netinfo
        Front.told = dict(told or {})
        kept = (apple.Client, netinfo.wifi_joined, netinfo.cellular_up)
        self.addCleanup(lambda: (setattr(apple, "Client", kept[0]), setattr(netinfo, "wifi_joined", kept[1]),
                                 setattr(netinfo, "cellular_up", kept[2])))
        apple.Client, netinfo.wifi_joined, netinfo.cellular_up = Front, lambda: wifi, lambda: None

    def run_it(self, told=None, wifi=True, phone=None):
        from continuum_setup import trial
        self.pretend(told, wifi)
        found = Found()
        self.looked = 0

        def find(status):
            self.looked += 1
            if phone:
                raise phone
            return found
        lines, ready = trial.preflight(lambda *a: None, find)
        text = "\n".join(lines)
        for secret in ("Apple's words", "sidestore", "self-signed", "nodename", EMAIL):
            self.assertNotIn(secret, text)
        return text, ready, found

    def test_all_answer(self):
        text, ready, found = self.run_it({"gsa.apple.com": 404, "developerservices2.apple.com": 401})
        self.assertTrue(ready)
        self.assertTrue(found.closed)                                         # Let go at once: the inventory finds it again.
        self.assertIn("client-info only; actual cached headers are checked before the sign-in page", text)
        for line in ("gsa.apple.com: reached (HTTP 404)", "developerservices2.apple.com: reached (HTTP 401)", "anisette new: answered",
                     "anisette io: answered", "Wi-Fi: yes; mobile data: can't be told", "iPhone: found", "Network checks passed; cached-header readiness still required."):
            self.assertIn(line, text)

    def test_the_name_and_tls_apart(self):
        text, ready, _ = self.run_it({"gsa.apple.com": "dns", "developerservices2.apple.com": "tls"})
        self.assertFalse(ready)
        self.assertIn("gsa.apple.com: not reached (the name wasn't found (DNS))", text)
        self.assertIn("developerservices2.apple.com: not reached (TLS: the certificate wasn't trusted)", text)
        self.assertIn("Not ready: nothing was signed in.", text)

    def test_one_anisette_server_is_enough(self):
        text, ready, _ = self.run_it({"new.ani.sidestore.io": 503})
        self.assertTrue(ready)
        self.assertIn("anisette new: HTTP 503", text)
        text, ready, _ = self.run_it({"new.ani.sidestore.io": 503, "ani.sidestore.io": "dns"})
        self.assertFalse(ready)
        self.assertIn("anisette io: the name wasn't found (DNS)", text)

    def test_the_iphone(self):
        from baristore.device import session
        for wifi, fault, words in ((True, session.NoRoute(""), "the loopback VPN didn't answer: is LocalDevVPN on?"),
                                   (None, session.NoRoute(""), "the loopback VPN didn't answer: is LocalDevVPN on?"),
                                   (True, session.OpenError(""), "its pairing service didn't answer"),
                                   (True, TimeoutError(), "no answer in time"),
                                   (True, Stop("There is no pairing of the diagnostics here."), "There is no pairing of the diagnostics here."),
                                   (True, OSError("someone@example.com"), "OSError")):
            with self.subTest(words=words):
                text, ready, _ = self.run_it(wifi=wifi, phone=fault)
                self.assertFalse(ready)
                self.assertIn("iPhone: not found (%s)" % words, text)

    def test_apple_unavailable_or_busy_isnt_ready(self):
        for status, words in ((503, "unavailable"), (500, "unavailable"), (429, "too many requests"), (302, "redirected")):
            for host in ("gsa.apple.com", "developerservices2.apple.com"):
                with self.subTest(host=host, status=status):
                    text, ready, _ = self.run_it({host: status})
                    self.assertFalse(ready)
                    self.assertIn("%s: reached, but not ready (HTTP %d: %s)" % (host, status, words), text)
                    self.assertIn("Not ready", text)

    def test_no_wi_fi_isnt_ready_and_the_iphone_isnt_tried(self):
        text, ready, found = self.run_it(wifi=False)                         # The iPhone would have been found.
        self.assertFalse(ready)
        self.assertEqual(self.looked, 0)
        self.assertFalse(found.closed)
        self.assertIn("Wi-Fi: no", text)
        self.assertIn("iPhone: not tried (not on Wi-Fi: the iPhone takes no connection on mobile data alone)", text)
        text, ready, _ = self.run_it(wifi=None)                              # Unknown: the iPhone itself is asked.
        self.assertTrue(ready)
        self.assertEqual(self.looked, 1)
        self.assertIn("Wi-Fi: can't be told", text)

    def test_the_real_preflight_stops_the_inventory_before_any_question(self):
        import continuum_setup
        from continuum_setup import trial
        home = self.enterContext(tempfile.TemporaryDirectory())
        kept = (continuum_setup.TRIAL_INVENTORY, program.folder, program.yes, program.sign_in, program.say, trial.connect,
                os.environ.get("BARISTORE_HOME"))

        def back():
            (continuum_setup.TRIAL_INVENTORY, program.folder, program.yes, program.sign_in, program.say, trial.connect) = kept[:6]
            os.environ.pop("BARISTORE_HOME", None) if kept[6] is None else os.environ.__setitem__("BARISTORE_HOME", kept[6])
        self.addCleanup(back)
        asked, said = [], []
        continuum_setup.TRIAL_INVENTORY = True
        program.folder, program.say = lambda: home, said.append
        program.yes = lambda q: asked.append(q) or True
        program.sign_in = lambda *a: (_ for _ in ()).throw(AssertionError("signed in"))
        trial.connect = lambda status: Found()
        for told, wifi in (({"gsa.apple.com": 503}, True), ({"developerservices2.apple.com": 429}, True), ({}, False)):
            with self.subTest(told=told, wifi=wifi):
                self.pretend(told, wifi)
                with self.assertRaisesRegex(Stop, "Not ready. Nothing was signed in."):
                    trial.main(["inventory"])
        self.assertEqual(asked, [])

    def test_nothing_is_signed_in_unless_ready_and_agreed(self):
        import continuum_setup
        from continuum_setup import trial
        home = self.enterContext(tempfile.TemporaryDirectory())
        kept = (continuum_setup.TRIAL_INVENTORY, trial.preflight, program.folder, program.yes, program.sign_in, program.say,
                os.environ.get("BARISTORE_HOME"))

        def back():
            (continuum_setup.TRIAL_INVENTORY, trial.preflight, program.folder, program.yes, program.sign_in, program.say) = kept[:6]
            os.environ.pop("BARISTORE_HOME", None) if kept[6] is None else os.environ.__setitem__("BARISTORE_HOME", kept[6])
        self.addCleanup(back)
        said, signed, asked = [], [], []
        continuum_setup.TRIAL_INVENTORY = True
        program.folder, program.say = lambda: home, said.append
        program.sign_in = lambda *a: signed.append(a) or (_ for _ in ()).throw(AssertionError("signed in"))
        from unittest.mock import patch
        self.enterContext(patch.object(apple, "prepare_sign_in", return_value=([], True)))
        for ready, agreed, words, end in ((False, True, "inventory", "Not ready. Nothing was signed in."),
                                          (True, False, "inventory", "Nothing was signed in."),
                                          (False, True, "preflight", "Not ready. Nothing was signed in."),
                                          (True, True, "preflight", None)):
            with self.subTest(ready=ready, agreed=agreed, words=words):
                trial.preflight = lambda status, ready=ready: (["  line"], ready)
                program.yes = lambda q, agreed=agreed: asked.append(q) or agreed
                if end is None:
                    self.assertIsNone(trial.main([words]))
                else:
                    with self.assertRaises(Stop) as e:
                        trial.main([words])
                    self.assertEqual(str(e.exception), end)
        self.assertEqual(signed, [])
        self.assertEqual(asked, ["Sign in to Apple now, once, to read the account?"])   # Only once ready, and never for preflight.
        continuum_setup.TRIAL_INVENTORY = False
        kept_trial, continuum_setup.TRIAL = continuum_setup.TRIAL, False       # On in this disposable head.
        self.addCleanup(setattr, continuum_setup, "TRIAL", kept_trial)
        with self.assertRaisesRegex(Stop, "test build"):
            trial.main(["preflight"])


class CachedReadiness(Case):
    def setUp(self):
        super().setUp()
        from unittest.mock import patch
        self.patch = patch
        self.asked = []
        self.responses = {}
        self.enterContext(patch.object(apple, "Client", return_value=self))
        apple.REAL["advertised"] = lambda client, server: dict(MAC)
        self.addCleanup(setattr, apple, "prepared", None)

    def cache(self, name, value):
        a = anisette.Anisette.for_claim(apple.SERVERS[name], MAC, anisette.CURRENT_MAC)
        a.keychain_id, a.adi_pb = b"x" * 16, value
        a._save()
        return a

    def post(self, url, json=None, **kw):
        self.asked.append((url, json))
        return self.responses[url.split("/v3/")[0]]

    def ready(self):
        return apple.prepare_sign_in(lambda *a: None)

    def good(self, name):
        self.responses[apple.SERVERS[name]] = Answer(200, {"result": "Headers", "X-Apple-I-MD": "dummy", "X-Apple-I-MD-M": "dummy"})

    def test_no_cached_identity_no_posts(self):
        lines, ready = self.ready()
        self.assertFalse(ready)
        self.assertEqual(self.asked, [])
        self.assertIsNone(apple.prepared)
        self.assertIn("No credentials were requested", lines[-1])

    def test_select_exact_origin_and_deduplicate_claims(self):
        import base64
        self.cache("new", b"new-only")
        a = self.cache("io", b"io-only")
        self.responses[apple.SERVERS["new"]] = Answer(503)
        self.good("io")
        lines, ready = self.ready()
        self.assertTrue(ready)
        self.assertEqual(apple.prepared, (apple.SERVERS["io"], MAC, anisette.CURRENT_MAC, apple.identity_stamp(a)))
        self.assertEqual([(u, base64.b64decode(b["adi_pb"])) for u, b in self.asked],
                         [(apple.SERVERS["new"] + "/v3/get_headers", b"new-only"),
                          (apple.SERVERS["io"] + "/v3/get_headers", b"io-only")])
        self.assertIn("HTTP 503", "\n".join(lines))

    def test_rejected_or_incomplete_headers_do_not_qualify(self):
        a = self.cache("new", b"test-only")
        with open(a.state_path(), "rb") as f:
            before = f.read()
        for reply in ({"result": "GetHeadersError", "message": DUMMY + " -45061"},
                      {"result": "Headers", "X-Apple-I-MD": "dummy"}):
            self.responses[apple.SERVERS["new"]] = Answer(200, reply)
            lines, ready = self.ready()
            self.assertFalse(ready)
            self.assertNotIn(DUMMY, "\n".join(lines))
            self.assertIsNone(apple.prepared)
        with open(a.state_path(), "rb") as f:
            self.assertEqual(f.read(), before)

    def test_bind_to_cached_route_and_consume_once(self):
        self.cache("io", b"io-only")
        self.good("io")
        self.assertTrue(self.ready()[1])
        calls = []
        from types import SimpleNamespace
        def slam(server, adv, how):
            calls.append((server, how))
            return SimpleNamespace(anisette=anisette.Anisette.for_claim(server, adv, how), headers=lambda: anisette.Headers("machine", "otp", "route", "device"))
        apple.REAL["GrandSlam"] = slam
        def login(gs, email, password, ask):
            self.assertEqual(anisette.routes(apple.SERVERS["new"]), [apple.SERVERS["io"]])
            with self.assertRaises(anisette.IdentityLost):
                gs.anisette.forget()
            with self.assertRaises(anisette.IdentityLost):
                gs.anisette._provision(gs)
            return "account"
        apple.REAL["login_on"] = login
        apple.restrict()
        self.assertEqual(apple.authenticate(EMAIL, DUMMY, None, lambda *a: None)[1], "account")
        self.assertEqual(calls, [(apple.SERVERS["io"], anisette.CURRENT_MAC)])
        with self.assertRaises(Stop):
            apple.authenticate(EMAIL, DUMMY, None, lambda *a: None)

    def test_replaced_cache_stops_before_srp(self):
        from types import SimpleNamespace
        self.cache("io", b"io-only")
        self.good("io")
        self.assertTrue(self.ready()[1])
        self.cache("io", b"changed")
        apple.REAL["GrandSlam"] = lambda s, a, h: SimpleNamespace(anisette=anisette.Anisette.for_claim(s, a, h))
        apple.REAL["login_on"] = lambda *a: self.fail("SRP after cache change")
        apple.restrict()
        with self.assertRaisesRegex(Stop, "identity changed"):
            apple.authenticate(EMAIL, DUMMY, None, lambda *a: None)

    def fake_sessions(self):
        """Pinned header code, fake wires. Apple account requests can only occur
        through the separately patched login_on boundary."""
        from types import SimpleNamespace
        sessions = []
        def slam(server, adv, how):
            a = anisette.Anisette.for_claim(server, adv, how)
            gs = SimpleNamespace(anisette=a, info=adv)
            gs.headers = lambda: a.headers(self, gs)
            sessions.append(server)
            return gs
        apple.REAL["GrandSlam"] = slam
        return sessions

    def test_header_503_after_form_selects_other_origin_before_login(self):
        self.cache("new", b"new-only")
        self.cache("io", b"io-only")
        self.good("new")
        self.good("io")
        self.assertTrue(self.ready()[1])
        self.responses[apple.SERVERS["new"]] = Answer(503)
        sessions = self.fake_sessions()
        calls = []
        def login(gs, email, password, ask):
            calls.append(gs.anisette.server)
            self.assertEqual(gs.headers().otp, "dummy")
            before = len(self.asked)
            self.assertEqual(gs.headers().otp, "dummy")
            self.assertEqual(len(self.asked), before + 1)
            return "account"
        apple.REAL["login_on"] = login
        apple.restrict()
        with self.patch.object(gsa.time, "sleep"):
            gs, account = apple.authenticate(EMAIL, DUMMY, None, lambda *a: None)
        self.assertEqual(account, "account")
        self.assertEqual(sessions, [apple.SERVERS["new"], apple.SERVERS["io"]])
        self.assertEqual(calls, [apple.SERVERS["io"]])
        self.assertIn(("new", "HTTP 503"), apple.record.route_checks)
        self.assertIn(("io", "fresh headers obtained"), apple.record.route_checks)
        import base64
        for url, body in self.asked:
            self.assertEqual(base64.b64decode(body["adi_pb"]), b"new-only" if url.startswith(apple.SERVERS["new"]) else b"io-only")

    def test_both_unavailable_before_account_request(self):
        for name in ("new", "io"):
            self.cache(name, name.encode())
            self.good(name)
        self.assertTrue(self.ready()[1])
        for name in ("new", "io"):
            self.responses[apple.SERVERS[name]] = Answer(503)
        sessions = self.fake_sessions()
        apple.REAL["login_on"] = lambda *a: self.fail("account request on unavailable headers")
        apple.restrict()
        with self.patch.object(gsa.time, "sleep"):
            with self.assertRaisesRegex(Stop, "both approved servers"):
                apple.authenticate(EMAIL, DUMMY, None, lambda *a: None)
        self.assertEqual(len(sessions), 2)
        self.assertIn("server new: HTTP 503", "\n".join(apple.record.lines()))
        self.assertIn("server io: HTTP 503", "\n".join(apple.record.lines()))

    def test_no_fallback_after_login_starts(self):
        for name in ("new", "io"):
            self.cache(name, name.encode())
            self.good(name)
        self.assertTrue(self.ready()[1])
        sessions = self.fake_sessions()
        def login(gs, *args):
            gs.headers()
            raise gsa.Other("after the Apple request")
        apple.REAL["login_on"] = login
        apple.restrict()
        with self.assertRaises(apple.AuthStopped):
            apple.authenticate(EMAIL, DUMMY, None, lambda *a: None)
        self.assertEqual(sessions, [apple.SERVERS["new"]])

    def test_header_rate_limit_and_identity_refusal_do_not_fallback(self):
        for response in (Answer(429), Answer(200, {"result": "GetHeadersError", "message": "-45061"})):
            with self.subTest(response=response.status):
                for name in ("new", "io"):
                    self.cache(name, name.encode())
                    self.good(name)
                self.assertTrue(self.ready()[1])
                self.responses[apple.SERVERS["new"]] = response
                sessions = self.fake_sessions()
                apple.REAL["login_on"] = lambda *a: self.fail("account request after refusal")
                apple.restrict()
                with self.assertRaises((anisette.Unusable, anisette.IdentityLost)):
                    apple.authenticate(EMAIL, DUMMY, None, lambda *a: None)
                self.assertEqual(sessions, [apple.SERVERS["new"]])
                self.assertFalse(apple.record.pre_account_unavailable)

    def test_stale_header_not_delivered(self):
        self.cache("new", b"new-only")
        self.good("new")
        self.assertTrue(self.ready()[1])
        self.fake_sessions()
        def login(gs, *args):
            with self.patch.object(apple.time, "monotonic", return_value=10**12):
                gs.headers()
        apple.REAL["login_on"] = login
        apple.restrict()
        with self.assertRaisesRegex(Stop, "stale"):
            apple.authenticate(EMAIL, DUMMY, None, lambda *a: None)

    def test_active_code_stage_503_recovers_without_another_login(self):
        for name in ("new", "io"):
            self.cache(name, name.encode())
            self.good(name)
        apple.choose_servers("io,new")
        self.assertTrue(self.ready()[1])
        sessions = self.fake_sessions()
        calls, status = [], []
        good = self.responses[apple.SERVERS["io"]]
        def login(gs, email, password, ask):
            calls.append(gs.anisette.server)
            gs.headers()  # first fresh handoff
            apple.record.phase, apple.record.proof = "code", "sent"
            self.assertEqual(gs.headers().otp, "dummy")
            outcomes = iter((Answer(503), Answer(503), good))
            original = self.post
            def post(url, **kw):
                self.asked.append((url, kw["json"]))
                return next(outcomes)
            self.post = post
            try:
                self.assertEqual(gs.headers().otp, "dummy")
            finally:
                self.post = original
            return "account"
        apple.REAL["login_on"] = login
        apple.restrict()
        with self.patch.object(gsa.time, "sleep"):
            self.assertEqual(apple.authenticate(EMAIL, DUMMY, None, status.append)[1], "account")
        self.assertEqual(sessions, [apple.SERVERS["io"]])
        self.assertEqual(calls, sessions)
        self.assertEqual(apple.record.proof, "sent")
        self.assertTrue(any("not signing in again" in x for x in status))
        self.assertEqual(len(self.asked), 6)
        self.assertTrue(all(url.startswith(apple.SERVERS["io"] + "/") for url, _ in self.asked))

    def test_active_header_outage_budget_and_no_new_route(self):
        self.cache("io", b"io")
        self.good("io")
        self.assertTrue(self.ready()[1])
        sessions = self.fake_sessions()
        calls = []
        def login(gs, *a):
            calls.append(1)
            gs.headers()
            apple.record.phase, apple.record.proof = "code", "sent"
            self.responses[apple.SERVERS["io"]] = Answer(503)
            gs.headers()
        apple.REAL["login_on"] = login
        apple.restrict()
        before = len(self.asked)
        with self.patch.object(gsa.time, "sleep"):
            with self.assertRaises(anisette.Unusable):
                apple.authenticate(EMAIL, DUMMY, None, lambda *a: None)
        self.assertEqual(calls, [1])
        self.assertEqual(sessions, [apple.SERVERS["io"]])
        self.assertEqual(len(self.asked) - before, 7)  # fresh initial + 3 pinned calls of 2 each

    def test_active_header_rate_limit_never_retried(self):
        self.cache("io", b"io")
        self.good("io")
        self.assertTrue(self.ready()[1])
        self.fake_sessions()
        def login(gs, *a):
            gs.headers()
            apple.record.phase, apple.record.proof = "code", "sent"
            before = len(self.asked)
            self.responses[apple.SERVERS["io"]] = Answer(429)
            with self.assertRaises(anisette.Unusable):
                gs.headers()
            self.assertEqual(len(self.asked), before + 1)
            return "account"
        apple.REAL["login_on"] = login
        apple.restrict()
        with self.patch.object(gsa.time, "sleep") as sleep:
            apple.authenticate(EMAIL, DUMMY, None, lambda *a: None)
        sleep.assert_not_called()

    def test_active_resync_request_is_not_retried_by_new_waiter(self):
        self.cache("io", b"io")
        self.good("io")
        self.assertTrue(self.ready()[1])
        self.fake_sessions()
        def login(gs, *a):
            gs.headers()
            apple.record.phase, apple.record.proof = "code", "sent"
            before = len(self.asked)
            self.responses[apple.SERVERS["io"]] = Answer(503)
            # A resync has extra payload; never add recovery retries to it.
            with self.assertRaises(anisette.Unusable):
                gs.anisette.headers(self, gs, sim="dummy")
            self.assertEqual(len(self.asked) - before, 2)  # pinned retry only
            return "account"
        apple.REAL["login_on"] = login
        apple.restrict()
        with self.patch.object(gsa.time, "sleep") as sleep:
            apple.authenticate(EMAIL, DUMMY, None, lambda *a: None)
        sleep.assert_called_once_with(1)

    def test_active_header_budget_shared_across_successive_requests(self):
        self.cache("io", b"io")
        self.good("io")
        self.assertTrue(self.ready()[1])
        self.fake_sessions()
        good = self.responses[apple.SERVERS["io"]]
        def login(gs, *a):
            gs.headers()
            apple.record.phase, apple.record.proof = "code", "sent"
            original = self.post
            for _ in range(2):
                outcomes = iter((Answer(503), Answer(503), good))
                def post(url, **kw):
                    self.asked.append((url, kw["json"]))
                    return next(outcomes)
                self.post = post
                self.assertEqual(gs.headers().otp, "dummy")
            self.post = original
            self.responses[apple.SERVERS["io"]] = Answer(503)
            before = len(self.asked)
            with self.assertRaises(anisette.Unusable):
                gs.headers()
            self.assertEqual(len(self.asked) - before, 2)
            return "account"
        apple.REAL["login_on"] = login
        apple.restrict()
        with self.patch.object(gsa.time, "sleep"):
            apple.authenticate(EMAIL, DUMMY, None, lambda *a: None)

    def test_cancel_during_extra_header_wait_no_next_request(self):
        from continuum_setup import signin
        self.cache("io", b"io")
        self.good("io")
        self.assertTrue(self.ready()[1])
        self.fake_sessions()
        def login(gs, *a):
            gs.headers()
            apple.record.phase, apple.record.proof = "code", "sent"
            self.responses[apple.SERVERS["io"]] = Answer(503)
            gs.headers()
        apple.REAL["login_on"] = login
        apple.restrict()
        before = len(self.asked)
        def gate():
            if len(self.asked) >= before + 3:
                raise signin.Refused("cancelled")
        from continuum_setup import GATES
        GATES.append(gate)
        try:
            with self.patch.object(gsa.time, "sleep"):
                with self.assertRaises(signin.Refused):
                    apple.authenticate(EMAIL, DUMMY, None, lambda *a: None)
            self.assertEqual(len(self.asked) - before, 3)
        finally:
            GATES.remove(gate)

    def test_no_form_no_attempt_record_on_readiness_failure(self):
        from continuum_setup import signin
        home = self.enterContext(tempfile.TemporaryDirectory())
        with self.patch.object(apple, "prepare_sign_in", return_value=([], False)), \
                self.patch.object(program, "folder", return_value=home), \
                self.patch.object(signin, "SignIn", side_effect=AssertionError("opened credentials page")):
            with self.assertRaisesRegex(Stop, "No Apple ID or password"):
                program.sign_in(lambda *a: None)
        self.assertFalse(os.path.exists(os.path.join(home, "auth-attempt.json")))


class RateLimitBoundary(Case):
    def test_real_upstream_does_not_retry_429(self):
        from unittest.mock import patch
        apple.restrict()
        apple.record.phase = "password"
        gs = GRAND_SLAM.__new__(GRAND_SLAM)
        gs.http = apple.Client()
        gs.info = MAC
        response = Answer(429)
        with patch.object(apple.http.Client, "request", return_value=response) as requests, \
                patch.object(response, "close") as closed, patch.object(gsa.time, "sleep") as sleep:
            with self.assertRaises(gsa.Stop):
                gs.plist_post("https://gsa.apple.com/grandslam/GsService2", {"Request": {"o": "complete"}})
        self.assertEqual(requests.call_count, 1)
        closed.assert_called_once()
        sleep.assert_not_called()


class Terminal(unittest.TestCase):
    def test_the_lines_follow_a_failed_sign_in_on_the_terminal_only(self):
        from unittest.mock import patch
        self.enterContext(patch.object(apple, "prepare_sign_in", return_value=([], True)))
        said, kept = [], (program.say, apple.Attempts)
        home = self.enterContext(tempfile.TemporaryDirectory())
        old_folder = program.folder
        program.folder = lambda: home
        self.addCleanup(setattr, program, "folder", old_folder)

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

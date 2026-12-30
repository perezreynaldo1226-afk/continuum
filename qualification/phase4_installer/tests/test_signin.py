"""The sign-in page (signin.py), over real HTTP on 127.0.0.1, with made-up credentials and a pretend sign-in. Nothing reaches Apple."""

import http.client
import json
import os
import pathlib
import re
import threading
import time
import types
import unittest
import tempfile

from baristore import http as bhttp
from baristore.apple import anisette, gsa, portal

import continuum_setup
from continuum_setup import Stop, __main__ as program, apple, prompt, signin

EMAIL, DUMMY = "someone@example.com", "not-a-real-password-7"


class Team:
    def __init__(self, name):
        self.name = name


class Pretend:
    """A sign-in that does what it is told: steps, a code, an error, a wait."""

    def __init__(self, steps=("Signing in to Apple",), code=False, error=None, hold=None):
        self.steps, self.code, self.error, self.hold = steps, code, error, hold
        self.calls, self.asked, self.done = [], [], threading.Event()

    def __call__(self, email, password, ask, status):
        self.calls.append((email, password))
        try:
            for text in self.steps:
                status(text)
                if self.hold is not None:
                    self.hold.wait(10)
            if self.code:
                answer = ask("Enter the code Apple sent to your Apple devices.", [("again", "Send the code again")])
                self.asked.append(answer)
                if answer is None:
                    raise gsa.Cancelled()
                status("Checking the code")
            if self.error is not None:
                raise self.error
            return "account"
        finally:
            self.done.set()


class Page(unittest.TestCase):
    def open(self, signer, choose=None, limit=None, **more):
        self.page = signin.SignIn(signer, choose, show=lambda url: True, say=lambda text: None, limit=limit, **more).start()
        self.addCleanup(self.page.close)
        return self.page

    def request(self, method, route, body=None, headers=None, host=None, key=None):
        p = self.page
        c = http.client.HTTPConnection("127.0.0.1", p.port, timeout=5)
        base = {"Host": host or "127.0.0.1:%d" % p.port}
        if method == "POST":
            base.update({"Origin": "http://" + base["Host"], "Content-Type": "application/json", "X-Continuum-Token": p.token})
        base.update(headers or {})
        base = {k: v for k, v in base.items() if v is not None}
        data = body if isinstance(body, (bytes, type(None))) else json.dumps(body).encode()
        c.request(method, "/%s/%s" % (key or p.key, route), body=data, headers=base)
        r = c.getresponse()
        out = (r.status, r.read(), dict(r.getheaders()))
        c.close()
        return out

    def state(self):
        return json.loads(self.request("GET", "state")[1])

    def until(self, phase, seconds=5):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            s = self.state()
            if s["phase"] == phase:
                return s
            time.sleep(0.02)
        self.fail("never %s: %s" % (phase, self.state()))

    def submit(self):
        return self.request("POST", "submit", {"email": EMAIL, "password": DUMMY})


class Flow(Page):
    def test_signed_in_once(self):
        signer = Pretend()
        self.open(signer)
        status, body, headers = self.request("GET", "")
        self.assertEqual(status, 200)
        page = body.decode()
        self.assertIn('type="password"', page)
        self.assertIn('autocomplete="current-password"', page)
        self.assertIn('id="toggle"', page)
        self.assertIn(self.page.token, page)
        self.assertIn(signin.PURPOSE, page)
        nonce = re.search(r"script-src 'nonce-([^']+)'", headers["Content-Security-Policy"]).group(1)
        self.assertIn('<script nonce="%s">' % nonce, page)
        self.assertEqual(self.submit()[0], 200)
        s = self.until("done")
        self.assertEqual(signer.calls, [(EMAIL, DUMMY)])
        self.assertEqual(self.page.result, ("account", None))
        self.assertEqual(self.submit()[0], 409)                         # Never a second sign-in.
        self.assertEqual(len(signer.calls), 1)
        self.assertNotIn(DUMMY, json.dumps(s))

    def test_the_purpose_is_text(self):
        self.open(Pretend(), purpose="<b>x</b> & y")
        page = self.request("GET", "")[1].decode()
        self.assertIn("&lt;b&gt;x&lt;/b&gt; &amp; y", page)
        self.assertNotIn("<b>x</b>", page)

    def test_the_code_and_the_clock(self):
        signer = Pretend(code=True)
        self.open(signer)
        self.submit()
        s = self.until("question")
        self.assertEqual((s["question"]["kind"], s["question"]["options"]), ("code", [["again", "Send the code again"]]))
        self.assertIn("seconds", s)
        self.assertEqual(self.request("POST", "answer", {"id": s["question"]["id"] + 1, "value": "1"})[0], 409)
        self.assertEqual(self.request("POST", "answer", {"id": s["question"]["id"], "value": "123456"})[0], 200)
        self.until("done")
        self.assertEqual(signer.asked, ["123456"])

    def test_the_clock_stands_while_apple_waits(self):
        clock = [0.0]
        signer = Pretend(code=True)
        self.open(signer, limit=60, clock=lambda: clock[0])
        self.submit()
        s = self.until("question")
        clock[0] = 500
        self.assertLess(self.state()["seconds"], 60)
        self.request("POST", "answer", {"id": s["question"]["id"], "value": "123456"})
        self.until("done")

    def test_the_team(self):
        teams = [Team("One"), Team("Two")]
        chosen = []

        def choose(account, pick):
            chosen.append(pick(teams))
            return chosen[-1]
        self.open(Pretend(), choose)
        self.submit()
        s = self.until("question")
        self.assertEqual((s["question"]["kind"], s["question"]["options"]), ("team", [["0", "One"], ["1", "Two"]]))
        self.request("POST", "answer", {"id": s["question"]["id"], "value": "1"})
        self.until("done")
        self.assertEqual(self.page.result, ("account", teams[1]))

    def test_progress_shows(self):
        hold = threading.Event()
        self.open(Pretend(steps=("Signing in to Apple (attempt 2)",), hold=hold))
        self.submit()
        s = self.until("working")
        for _ in range(50):
            if self.state()["text"].endswith("(attempt 2)"):
                break
            time.sleep(0.02)
        s = self.state()
        self.assertEqual((s["text"], s["limit"]), ("Signing in to Apple (attempt 2)", prompt.SIGN_IN))
        hold.set()
        self.until("done")


class Ends(Page):
    def ended(self, phase, *words):
        s = self.until(phase)
        for w in words:
            self.assertIn(w, s["message"])
        self.assertNotIn(DUMMY, s["message"])
        self.assertNotIn(EMAIL, s["message"])
        self.assertNotIn("again by itself", s["message"])
        return s

    def test_cancel_before_sending(self):
        signer = Pretend()
        self.open(signer)
        self.request("POST", "cancel", {})
        self.ended("cancelled", "Nothing was sent to Apple")
        self.assertEqual(self.submit()[0], 409)
        self.assertEqual(signer.calls, [])

    def test_cancel_while_signing_in(self):
        hold = threading.Event()
        signer = Pretend(steps=("Signing in to Apple", "Signing in to Apple (attempt 2)"), hold=hold)
        self.open(signer)
        self.submit()
        self.until("working")
        self.request("POST", "cancel", {})
        hold.set()
        self.ended("cancelled", "isn't known", "no certificate, App ID or device", "Don't sign in again")
        self.assertEqual(len(signer.calls), 1)

    def test_cancel_at_the_code(self):
        signer = Pretend(code=True)
        self.open(signer)
        self.submit()
        self.until("question")
        self.request("POST", "cancel", {})
        self.ended("cancelled", "isn't known")
        signer.done.wait(5)
        self.assertEqual(signer.asked, [None])

    def test_wrong_password(self):
        self.open(Pretend(error=gsa.WrongPassword("-20101 Your Apple ID or password was incorrect")))
        self.submit()
        self.ended("failed", "refused the credentials", "retry is only offered")

    def test_locked_or_throttled(self):
        self.open(Pretend(error=gsa.Stop("Too many attempts for %s; %s" % (EMAIL, DUMMY))))  # Apple's words never pass
        self.submit()
        self.ended("failed", "refused", "Don't try again now")

    def test_anything_else(self):
        self.open(Pretend(error=RuntimeError("socket said %s" % DUMMY)))
        self.submit()
        s = self.ended("failed", "RuntimeError", "isn't known")
        self.assertNotIn("socket said", s["message"])

    def test_too_long(self):
        steps = []

        def slow(email, password, ask, status):
            for n in range(1, 20):
                status("Signing in to Apple (attempt %d)" % n)
                steps.append(n)
                time.sleep(0.05)
        self.open(slow, limit=0.12)
        self.submit()
        self.ended("failed", "stopped after", "isn't known")
        self.assertLess(len(steps), 5)                                  # At its next step.


class Final(Page):
    """How it ended is said once. A cancel wins over a sign-in that succeeds late."""

    def test_a_late_success_after_cancel_hands_on_nothing(self):
        release, chosen = threading.Event(), []

        def late(email, password, ask, status):
            status("Signing in to Apple")
            release.wait(5)
            return "account"                        # Apple answered after the cancel.
        self.open(late, lambda account, pick: chosen.append(account))
        self.submit()
        self.until("working")
        self.request("POST", "cancel", {})
        release.set()
        s = self.until("cancelled")
        self.assertIn("isn't known", s["message"])
        time.sleep(0.2)
        self.assertEqual((chosen, self.page.result, self.page.phase), ([], None, "cancelled"))     # No team asked of Apple.

    def test_a_late_success_without_a_team_step(self):
        release = threading.Event()

        def late(email, password, ask, status):
            release.wait(5)
            return "account"
        self.open(late)
        self.submit()
        self.page.cancel()
        release.set()
        self.until("cancelled")
        time.sleep(0.2)
        self.assertIsNone(self.page.result)

    def test_no_step_after_the_cancel(self):
        release, after = threading.Event(), []

        def steps(email, password, ask, status):
            status("Signing in to Apple")
            release.wait(5)
            status("Signing in to Apple (attempt 2)")       # The next request would follow: it never does.
            after.append("asked Apple again")
            return "account"
        self.open(steps)
        self.submit()
        self.until("working")
        self.page.cancel()
        release.set()
        self.until("cancelled")
        time.sleep(0.2)
        self.assertEqual(after, [])

    def test_the_terminals_end_stays(self):
        release = threading.Event()

        def slow(email, password, ask, status):
            release.wait(5)
            return "account"
        self.open(slow)
        self.submit()
        with self.page.lock:
            self.assertTrue(self.page._end("cancelled", signin.CANCELLED))     # As run() does after ctrl-c and 5 s.
        release.set()
        time.sleep(0.3)
        self.assertEqual((self.page.phase, self.page.result, self.page.message), ("cancelled", None, signin.CANCELLED))
        with self.page.lock:
            self.assertFalse(self.page._end("done", "x", ("a", None)))
        self.page.cancel()
        self.assertEqual(self.page.message, signin.CANCELLED)


class Replies(Page):
    def test_one_reply_and_only_an_allowed_one(self):
        signer = Pretend(code=True)
        self.open(signer)
        self.submit()
        q = self.until("question")["question"]
        for value in ("12345", "1234567", "abc", "12 3456", "again!", "", 123456):
            self.assertEqual(self.request("POST", "answer", {"id": q["id"], "value": value})[0], 409, value)
        self.assertEqual(self.request("POST", "answer", {"id": q["id"], "value": "123456"})[0], 200)
        self.assertEqual(self.request("POST", "answer", {"id": q["id"], "value": "654321"})[0], 409)       # A second reply.
        self.until("done")
        self.assertEqual(self.request("POST", "answer", {"id": q["id"], "value": "123456"})[0], 409)       # A late one.
        self.assertEqual(signer.asked, ["123456"])

    def test_a_second_reply_before_the_first_is_taken(self):
        """The worker hasn't taken the first reply yet: the second is refused, the first stays."""
        self.open(Pretend())
        p, event = self.page, threading.Event()
        with p.lock:
            p.phase, p.question = "question", {"id": 1, "kind": "code", "message": "", "options": []}
            p.answers[1] = [event, None, False, {"again"}, True]
        self.assertTrue(p.answer(1, "123456"))
        self.assertFalse(p.answer(1, "654321"))
        self.assertFalse(p.answer(1, "again"))
        self.assertEqual(p.answers[1][1], "123456")

    def test_an_offered_way(self):
        signer = Pretend(code=True)
        self.open(signer)
        self.submit()
        q = self.until("question")["question"]
        self.assertEqual(self.request("POST", "answer", {"id": q["id"], "value": "again"})[0], 200)
        self.until("done")
        self.assertEqual(signer.asked, ["again"])

    def test_a_team_is_one_of_the_teams(self):
        teams = [Team("One"), Team("Two")]
        self.open(Pretend(), lambda account, pick: pick(teams))
        self.submit()
        q = self.until("question")["question"]
        for value in ("2", "-1", "123456", "One"):
            self.assertEqual(self.request("POST", "answer", {"id": q["id"], "value": value})[0], 409, value)
        self.assertEqual(self.request("POST", "answer", {"id": q["id"], "value": "0"})[0], 200)
        self.until("done")
        self.assertIs(self.page.result[1], teams[0])


class Words(Page):
    """Only the module's own words, never an error's, never what was typed."""

    def test_no_error_speaks_for_itself(self):
        class Other(Stop):
            pass
        for error in (Stop("Typed: %s" % DUMMY), Other(signin.CANCELLED), signin.Ended("a %s" % DUMMY), gsa.Other(DUMMY)):
            self.open(Pretend(error=error))
            self.submit()
            s = self.until("failed")
            self.assertNotIn(DUMMY, s["message"])
            self.assertIn(type(error).__name__, s["message"])
            self.page.close()

    def test_own_words_pass(self):
        self.open(Pretend(error=Stop(signin.TOO_LONG)))
        self.submit()
        self.assertEqual(self.until("failed")["message"], signin.TOO_LONG)

    def test_what_was_typed_never_reaches_the_page(self):
        def says(email, password, ask, status):
            status("Signing in as %s with %s" % (email, password))
            ask("Code for %s (%s)?" % (email, password), [("again", "Again for %s" % password)])
            return "account"
        self.open(says)
        self.submit()
        q = self.until("question")
        text = json.dumps(q) + json.dumps(self.state())
        for typed in (DUMMY, EMAIL):
            self.assertNotIn(typed, text)
        self.assertIn("your Apple ID", text)


class RetryLimit(unittest.TestCase):
    def setUp(self):
        self.home = self.enterContext(tempfile.TemporaryDirectory())
        self.path = pathlib.Path(self.home) / "auth-attempt.json"

    def open(self, yes=lambda _: True):
        guard = signin.AuthLimit(self.home)
        self.addCleanup(guard.close)
        guard.begin(yes)
        return guard

    def record(self, **changes):
        return types.SimpleNamespace(**dict(dict(code=-20101, failed="password", part="proof", proof="sent", srp_steps=1), **changes))

    def page(self, **changes):
        return types.SimpleNamespace(**dict(dict(sent=True, phase="failed", message=signin.WRONG), **changes))

    def test_one_explicit_correction_then_block_persists(self):
        first = self.open()
        self.assertEqual(first.finish(self.page(), self.record()), signin.RETRY)
        first.close()
        prompts = []
        second = self.open(lambda text: prompts.append(text) or True)
        self.assertEqual(len(prompts), 1)
        self.assertEqual(second.finish(self.page(), self.record()), signin.BLOCKED)
        second.close()
        with self.assertRaisesRegex(Stop, "blocked"):
            signin.AuthLimit(self.home)
        self.assertEqual(json.loads(self.path.read_text()), {"schema": 1, "state": "blocked"})

    def test_declined_retry_does_not_consume_it(self):
        first = self.open()
        first.finish(self.page(), self.record())
        first.close()
        with self.assertRaisesRegex(Stop, "retry remains available"):
            self.open(lambda _: False)
        self.assertEqual(json.loads(self.path.read_text()), {"schema": 1, "state": "retry"})

    def test_retry_success_resets_budget(self):
        first = self.open()
        first.finish(self.page(), self.record())
        first.close()
        second = self.open()
        second.finish(self.page(), self.record(), success=True)
        second.close()
        third = self.open(lambda _: self.fail("unexpected retry prompt"))
        self.assertEqual(third.previous, "ready")

    def test_uncertain_and_ambiguous_do_not_offer_retry(self):
        cases = [
            (self.page(), self.record(code=-22406)),
            (self.page(sent=None), self.record()),
            (self.page(), self.record(code=-20970)),
            (self.page(), self.record(code=-20209)),
            (self.page(), self.record(proof="unknown")),
            (self.page(), self.record(part="name")),
            (self.page(), self.record(srp_steps=2)),
            (self.page(message=signin.REFUSED), self.record()),
            (self.page(phase="cancelled"), self.record()),
            (self.page(message="HTTP 503"), self.record()),
        ]
        for page, record in cases:
            with self.subTest(record=record, page=page):
                with tempfile.TemporaryDirectory() as home:
                    guard = signin.AuthLimit(home)
                    guard.begin(lambda _: True)
                    self.assertEqual(guard.finish(page, record), signin.BLOCKED)
                    guard.close()
                    with self.assertRaises(Stop):
                        signin.AuthLimit(home)

    def test_proven_pre_account_outage_does_not_consume_budget(self):
        first = self.open()
        pre = self.record(pre_account_unavailable=True, tries=[], srp_steps=0, proof=None)
        page = self.page(message=signin.PRE_ACCOUNT)
        self.assertIsNone(first.finish(page, pre))
        first.close()
        second = self.open()
        self.assertEqual(second.previous, "ready")

    def test_pre_account_text_alone_cannot_clear_budget(self):
        page = self.page(message=signin.PRE_ACCOUNT)
        for change in ({"pre_account_unavailable": False}, {"tries": [1]}, {"srp_steps": 1}, {"proof": "unknown"}):
            with tempfile.TemporaryDirectory() as home:
                guard = signin.AuthLimit(home)
                guard.begin(lambda _: True)
                attrs = dict(pre_account_unavailable=True, tries=[], srp_steps=0, proof=None)
                attrs.update(change)
                self.assertEqual(guard.finish(page, self.record(**attrs)), signin.BLOCKED)
                guard.close()

    def allow_recovery_build(self):
        import continuum_setup as c
        from unittest.mock import patch
        for flag in ("LIVE", "PROBE", "TRIAL", "PREREQUISITE_DEVICE", "PREREQUISITE_CERTIFICATE", "PREREQUISITE_REVOKE"):
            self.enterContext(patch.object(c, flag, False))
        self.enterContext(patch.object(c, "TRIAL_INVENTORY", True))

    def blocked(self):
        self.path.write_text('{"schema":1,"state":"blocked"}')

    def test_recovery_only_blocked_and_owner_consent(self):
        self.allow_recovery_build()
        self.blocked()
        first = signin.AuthLimit(self.home, recovery=True)
        self.addCleanup(first.close)
        marker = pathlib.Path(first.recovery_path)
        with self.assertRaisesRegex(Stop, "declined"):
            first.begin(lambda _: False)
        self.assertFalse(marker.exists())
        self.assertEqual(json.loads(self.path.read_text())["state"], "blocked")
        prompts = []
        first.begin(lambda q: prompts.append(q) or True)
        self.assertEqual(prompts, [signin.RECOVERY_QUESTION])
        self.assertEqual(json.loads(marker.read_text())["previous"], {"schema":1,"state":"blocked"})
        self.assertEqual(json.loads(self.path.read_text())["state"], "pending")
        self.assertEqual(first.finish(self.page(), self.record()), signin.BLOCKED)
        first.close()
        with self.assertRaisesRegex(Stop, "unavailable"):
            signin.AuthLimit(self.home, recovery=True)
        with self.assertRaisesRegex(Stop, "blocked"):
            signin.AuthLimit(self.home)

    def test_recovery_never_opens_pending_or_invalid_or_ready(self):
        self.allow_recovery_build()
        for value in (None, "", '{"schema":1,"state":"pending"}', '{"schema":1,"state":"ready"}', '{"schema":1,"state":"retry"}', '{"schema":1,"state":"blocked","state":"blocked"}'):
            with self.subTest(record=value):
                if value is None:
                    self.path.unlink(missing_ok=True)
                else:
                    self.path.write_text(value)
                with self.assertRaises(Stop):
                    signin.AuthLimit(self.home, recovery=True)

    def test_recovery_success_releases_block_but_preserves_marker(self):
        self.allow_recovery_build()
        self.blocked()
        first = signin.AuthLimit(self.home, recovery=True)
        first.begin(lambda _: True)
        self.assertIsNone(first.finish(self.page(), self.record(), success=True))
        first.close()
        self.assertTrue(pathlib.Path(first.recovery_path).is_file())
        second = signin.AuthLimit(self.home)
        self.assertEqual(second.previous, "ready")
        second.close()
        self.blocked()
        with self.assertRaises(Stop):
            signin.AuthLimit(self.home, recovery=True)

    def test_recovery_readiness_failure_keeps_marker_unused(self):
        self.allow_recovery_build()
        self.blocked()
        from unittest.mock import patch
        with patch.object(program, "folder", return_value=self.home), \
                patch.object(apple, "prepare_sign_in", return_value=([], False)), \
                patch.object(signin, "SignIn") as page, patch.object(program, "yes") as yes:
            with self.assertRaisesRegex(Stop, "No Apple ID or password"):
                program.sign_in(lambda *a: None, recovery=True)
            page.assert_not_called()
            yes.assert_not_called()
        self.assertFalse(list(pathlib.Path(self.home).glob("auth-recovery-*.json")))
        self.assertEqual(json.loads(self.path.read_text())["state"], "blocked")

    def test_recovery_crash_consumes_marker_and_never_opens_pending(self):
        self.allow_recovery_build()
        self.blocked()
        first = signin.AuthLimit(self.home, recovery=True)
        first.begin(lambda _: True)
        first.close()
        with self.assertRaises(Stop):
            signin.AuthLimit(self.home, recovery=True)
        with self.assertRaises(Stop):
            signin.AuthLimit(self.home)

    def test_recovery_requires_inventory_only(self):
        self.allow_recovery_build()
        self.blocked()
        import continuum_setup as c
        from unittest.mock import patch
        for flag in ("LIVE", "PROBE", "TRIAL", "PREREQUISITE_DEVICE", "PREREQUISITE_CERTIFICATE", "PREREQUISITE_REVOKE", "TRIAL_INVENTORY"):
            with self.subTest(flag=flag), patch.object(c, flag, not getattr(c, flag)):
                with self.assertRaisesRegex(Stop, "cannot recover"):
                    signin.AuthLimit(self.home, recovery=True)

    def test_recovery_pre_account_failure_does_not_rearm_recovery(self):
        self.allow_recovery_build()
        self.blocked()
        first = signin.AuthLimit(self.home, recovery=True)
        first.begin(lambda _: True)
        self.assertEqual(first.finish(self.page(message=signin.PRE_ACCOUNT),
                         self.record(pre_account_unavailable=True, tries=[], srp_steps=0, proof=None)), signin.BLOCKED)
        first.close()
        with self.assertRaises(Stop):
            signin.AuthLimit(self.home, recovery=True)

    def test_cancel_before_credentials_does_not_consume_attempt(self):
        first = self.open()
        self.assertIsNone(first.finish(self.page(sent=False), self.record()))
        first.close()
        second = self.open()
        self.assertEqual(second.previous, "ready")

    def test_pending_and_concurrent_access_fail_closed(self):
        first = self.open()
        with self.assertRaises(Stop):
            signin.AuthLimit(self.home)
        first.close()
        with self.assertRaisesRegex(Stop, "blocked"):
            signin.AuthLimit(self.home)

    def test_terminal_enforces_retry_before_opening_page(self):
        from unittest.mock import patch
        created, prompts, said = [], [], []
        class WrongPage:
            def __init__(self, *a, **k):
                created.append(1)
                self.sent, self.phase, self.message = True, "failed", signin.WRONG
            def run(self):
                apple.record.code, apple.record.failed, apple.record.part = -20101, "password", "proof"
                apple.record.proof, apple.record.srp_steps = "sent", 1
                raise Stop(signin.WRONG)
        with patch.object(program, "folder", lambda: self.home), patch.object(program, "say", said.append), \
                patch.object(program, "yes", lambda text: prompts.append(text) or True), patch.object(signin, "SignIn", WrongPage), patch.object(apple, "prepare_sign_in", return_value=([], True)):
            for _ in range(2):
                with self.assertRaisesRegex(Stop, "refused the credentials"):
                    program.sign_in(lambda *a: None)
            with self.assertRaisesRegex(Stop, "blocked"):
                program.sign_in(lambda *a: None)
        self.assertEqual(len(created), 2)
        self.assertEqual(len(prompts), 1)
        self.assertIn(signin.RETRY, said)
        self.assertIn(signin.BLOCKED, said)

    def test_corrupt_record_stops_before_form(self):
        self.path.write_text('{"schema":1,"state":"ready","state":"blocked"}')
        with self.assertRaisesRegex(Stop, "blocked"):
            signin.AuthLimit(self.home)


class RehearsalPage(Page):
    def test_marked_and_offering_nothing_saved(self):
        self.open(signin.rehearsal, rehearsal=True)
        page = self.request("GET", "")[1].decode()
        self.assertIn("<title>REHEARSAL: nothing is sent</title>", page)
        self.assertIn('class="banner"', page)
        for word in ('type="password"', "current-password", "one-time-code", 'autocomplete="username"'):
            self.assertNotIn(word, page)
        self.assertIn('class="masked" autocomplete="off"', page)
        self.assertIn("REHEARSAL = true", page)

    def test_the_real_page_is_no_rehearsal(self):
        self.open(Pretend())
        page = self.request("GET", "")[1].decode()
        self.assertNotIn("REHEARSAL", page.replace("REHEARSAL ? ", "").replace("REHEARSAL)", "").replace("REHEARSAL = false", ""))
        self.assertIn('type="password" autocomplete="current-password"', page)

    def test_the_pretend_code_has_six_digits(self):
        asked = []

        def ask(message, ways):
            asked.append(message)
            return ["12", "again", "123456"][len(asked) - 1]
        self.addCleanup(setattr, signin.time, "sleep", signin.time.sleep)
        signin.time.sleep = lambda s: None
        self.assertEqual(signin.rehearsal("x", "y", ask, lambda *a: None), "rehearsal")
        self.assertEqual(len(asked), 3)
        self.assertIn("6 digits", asked[1])


class Gates(Page):
    """No new request leaves after a cancel or past the limit, wherever BariStore would send it. One on its way is not broken off."""

    def setUp(self):
        apple.restrict()
        self.sent, self.release = [], threading.Event()
        kept = bhttp.Client._send

        def send(client, *a):
            self.sent.append(a)
            if len(self.sent) == 1:
                self.release.wait(5)            # Apple's answer to the first is on its way.
            return types.SimpleNamespace(status=200, headers=bhttp.Headers({}), read=lambda: b"", close=lambda: None)
        bhttp.Client._send = send
        self.addCleanup(setattr, bhttp.Client, "_send", kept)
        self.addCleanup(self.assertEqual, continuum_setup.GATES, [])

    def two_requests(self, email, password, ask, status):
        c = gsa.http_client()
        status("Signing in to Apple")
        c.request("POST", "https://gsa.apple.com/grandslam/GsService2")
        self.answered = True
        c.request("POST", "https://gsa.apple.com/grandslam/GsService2")    # The next: SRP's second step, a code, the app token.
        return "account"

    def test_cancel_while_apple_answers_then_no_next_request(self):
        self.answered = False
        self.open(self.two_requests)
        self.submit()
        self.until("working")
        for _ in range(50):
            if self.sent:
                break
            time.sleep(0.05)
        self.request("POST", "cancel", {})
        self.release.set()
        s = self.until("cancelled")
        self.assertIn("isn't known", s["message"])          # Not "nothing was sent": the first was.
        time.sleep(0.2)
        self.assertTrue(self.answered)                      # The one on its way was not broken off ...
        self.assertEqual(len(self.sent), 1)                 # ... and none followed.
        self.assertIsNone(self.page.result)

    def test_past_the_limit_no_next_request(self):
        now = [0.0]
        self.release.set()

        def slow(email, password, ask, status):
            c = gsa.http_client()
            c.request("POST", "https://gsa.apple.com/grandslam/GsService2")
            now[0] = 301.0                                  # Apple took its time.
            c.request("POST", "https://gsa.apple.com/grandslam/GsService2")
            return "account"
        self.open(slow, limit=300, clock=lambda: now[0])
        self.submit()
        self.assertEqual(self.until("failed")["message"], signin.TOO_LONG)
        self.assertEqual(len(self.sent), 1)

    def test_not_taken_for_a_failed_request(self):
        """BariStore retries what fails with `except Exception`: the refusal isn't one, so it stops at the first."""
        tries = []

        def retrying(email, password, ask, status):
            c = gsa.http_client()
            for _ in range(5):
                try:
                    tries.append(1)
                    c.request("POST", "https://gsa.apple.com/grandslam/GsService2")
                except Exception:
                    continue
            return "account"
        self.open(retrying)
        self.submit()
        for _ in range(50):
            if self.sent:
                break
            time.sleep(0.05)
        self.page.cancel()
        self.release.set()
        self.until("cancelled")
        time.sleep(0.1)
        self.assertEqual((len(tries), len(self.sent)), (2, 1))        # The one on its way, then one refused, and no retry.

    def test_no_team_list_after_a_cancel(self):
        self.release.set()
        hold, listed = threading.Event(), []

        def signer(email, password, ask, status):
            hold.wait(5)
            return "account"

        def choose(account, pick):
            listed.append(gsa.http_client().request("POST", "https://developerservices2.apple.com/services/QH65B2/listTeams.action"))
        self.open(signer, choose)
        self.submit()
        self.page.cancel()
        hold.set()
        self.until("cancelled")
        time.sleep(0.2)
        self.assertEqual((listed, self.sent), ([], []))

    def test_no_new_connection_either(self):
        """Anisette's provisioning socket opens its own connection, not through apple.Client."""
        dialled = []
        kept = apple._dial
        apple._dial = lambda *a, **k: dialled.append(a) or (_ for _ in ()).throw(OSError("pretend"))
        self.addCleanup(setattr, apple, "_dial", kept)
        gate = lambda: (_ for _ in ()).throw(signin.Refused(signin.CANCELLED))
        continuum_setup.GATES.append(gate)
        try:
            with self.assertRaises(signin.Refused):
                bhttp.websocket("wss://ani.sidestore.io/v3/provisioning_session", timeout=1)
            with self.assertRaises(signin.Refused):
                bhttp.dial("gsa.apple.com", 443, 1, None)
        finally:
            continuum_setup.GATES.remove(gate)
        self.assertEqual(dialled, [])
        with self.assertRaises(OSError):
            bhttp.dial("gsa.apple.com", 443, 1, None)        # Open again once the gate is gone.
        self.assertEqual(len(dialled), 1)

    def test_lifted_after_success(self):
        self.release.set()
        self.open(self.two_requests)
        self.submit()
        self.until("done")
        self.assertEqual((continuum_setup.GATES, len(self.sent)), ([], 2))

    def test_lifted_before_it_says_done(self):
        """The inventory starts as soon as the page says done: by then this sign-in's gate is gone."""
        self.release.set()
        self.open(self.two_requests)
        end, seen = self.page._end, []
        self.page._end = lambda *a: seen.append(list(continuum_setup.GATES)) or end(*a)
        self.submit()
        self.until("done")
        self.assertEqual(seen, [[]])

    def test_baristore_keeps_no_log_of_it(self):
        for module in (gsa, anisette, portal):
            self.assertIs(module.log, apple._no_log)
        home = pathlib.Path(self.enterContext(__import__("tempfile").TemporaryDirectory()))
        self.addCleanup(os.environ.pop, "BARISTORE_HOME", None)
        os.environ["BARISTORE_HOME"] = str(home)
        gsa.log("gsa: %s as %s: %s" % ("host", "claim", DUMMY))
        self.assertEqual(list(home.iterdir()), [])


class CodeQuestion(unittest.TestCase):
    """Apple's question for the code, in the program's own words (apple.question)."""

    def test_fixed_words_and_masked_numbers(self):
        ways = gsa.Ways([(1, "+1 (•••) •••-••12", False), (2, "555 0100 %s" % DUMMY, True), (3, None, False)], False)
        why = "-28248 Apple says %s and %s Enter the code Apple texted to %s." % (EMAIL, DUMMY, DUMMY)
        p = gsa.prompt(("phone", 1, False), ways, "Apple did not send it that way (%s): choose another." % why)
        message, options = apple.question(p)
        self.assertEqual(message, "Apple didn't send the code that way: choose another. Enter the code Apple texted to +1 (•••) •••-••12.")
        self.assertEqual(options, [("text:1", "Text +1 (•••) •••-••12"), ("call:1", "Call +1 (•••) •••-••12"),
                                   ("call:2", "Call your trusted number"), ("text:3", "Text your trusted number"),
                                   ("call:3", "Call your trusted number"), ("devices", "Send it to my Apple devices"),
                                   ("again", "Send the code again")])
        text = json.dumps([message, options], ensure_ascii=False)
        for secret in (DUMMY, EMAIL, "-28248", "0100"):
            self.assertNotIn(secret, text)

    def test_both_sign_ins_ask_in_these_words(self):
        from continuum_setup import trial
        asked = []
        p = gsa.prompt(gsa.DEVICES, gsa.Ways([], False), "Apple did not send it that way (%s): choose another." % DUMMY)

        def login(email, password, ask, status):
            ask(p)
            raise gsa.Cancelled()
        for module, gate in ((apple, "check_live"), (trial, "check_trial")):
            kept, real = getattr(module, gate), apple.authenticate
            setattr(module, gate, lambda *a, **k: None)
            apple.authenticate = login
            try:
                with self.assertRaises(gsa.Cancelled):
                    module.sign_in(EMAIL, DUMMY, lambda message, ways: asked.append((message, ways)), lambda *a: None)
            finally:
                setattr(module, gate, kept)
                apple.authenticate = real
        self.assertEqual(len(asked), 2)
        for message, ways in asked:
            self.assertEqual(message, "Apple didn't send the code that way: choose another. Enter the code Apple sent to your Apple devices.")

    def test_each_of_gsas_questions(self):
        ways = gsa.Ways([(4, "+44 ••••• ••••89", False)], True)
        self.assertEqual(apple.question(gsa.prompt(("phone", 4, True), ways))[0],
                         "Apple is calling +44 ••••• ••••89: enter the code it reads out.")
        self.assertEqual(apple.question(gsa.prompt(gsa.DEVICES, ways, "That code was wrong. Try again."))[0],
                         "That code was wrong. Try again. Enter the code Apple sent to your Apple devices.")
        self.assertEqual(apple.question(gsa.prompt(gsa.DEVICES, ways, "The code has 6 digits."))[0],
                         "The code has 6 digits. Enter the code Apple sent to your Apple devices.")
        odd = gsa.CodePrompt("Something new from %s" % DUMMY, [("x:%s" % DUMMY, DUMMY), ("again", DUMMY)])
        self.assertEqual(apple.question(odd), ("Enter the code Apple sent you.", [("again", "Send the code again")]))


class Gatekeeping(Page):
    """Only the page, from its own address, with its token, may talk to it."""

    def test_reads_need_the_address(self):
        signer = Pretend()
        self.open(signer)
        self.assertEqual(self.request("GET", "", host="evil.example:%d" % self.page.port)[0], 403)
        self.assertEqual(self.request("GET", "", host="127.0.0.1:1")[0], 403)
        self.assertEqual(self.request("GET", "", key="0" * 32)[0], 404)
        self.assertEqual(self.request("GET", "state", key=self.page.key[:-1])[0], 404)
        self.assertEqual(self.request("GET", "nothing")[0], 404)
        self.assertEqual(self.request("GET", "state", headers={"Sec-Fetch-Site": "cross-site"})[0], 403)

    def test_sending_needs_everything(self):
        signer = Pretend()
        self.open(signer)
        for headers in ({"Origin": None}, {"Origin": "http://evil.example"}, {"Origin": "null"},
                        {"Content-Type": "text/plain"}, {"Content-Type": "application/x-www-form-urlencoded"},
                        {"X-Continuum-Token": None}, {"X-Continuum-Token": "0" * 32}, {"Sec-Fetch-Site": "cross-site"},
                        {"Sec-Fetch-Site": "same-site"}):
            self.assertEqual(self.request("POST", "submit", {"email": EMAIL, "password": DUMMY}, headers)[0], 403, headers)
        self.assertEqual(self.request("POST", "submit", b"x" * (signin.BODY + 1))[0], 413)
        self.assertEqual(self.request("POST", "submit", b"not json")[0], 400)
        self.assertEqual(self.request("POST", "submit", ["a"])[0], 400)
        self.assertEqual(self.request("POST", "submit", {"email": EMAIL})[0], 409)
        self.assertEqual(self.request("POST", "submit", {"email": EMAIL, "password": 7})[0], 409)
        self.assertEqual(self.request("POST", "cancel", {}, {"X-Continuum-Token": None})[0], 403)
        self.assertEqual(signer.calls, [])
        self.assertEqual(self.state()["phase"], "form")
        self.assertEqual(self.submit()[0], 200)

    def test_only_loopback(self):
        self.open(Pretend())
        self.assertEqual(self.page.server.server_address[0], "127.0.0.1")

    def test_answers_say_nothing_more(self):
        self.open(Pretend())
        _, _, headers = self.request("GET", "state")
        for name, value in (("Cache-Control", "no-store"), ("X-Frame-Options", "DENY"), ("Referrer-Policy", "no-referrer"),
                            ("X-Content-Type-Options", "nosniff")):
            self.assertEqual(headers[name], value)
        self.assertNotIn("Access-Control-Allow-Origin", headers)


class Run(unittest.TestCase):
    """SignIn.run, as the terminal uses it."""

    def test_run_returns_and_stops_serving(self):
        seen = {}

        def show(url):
            seen["url"] = url
            threading.Thread(target=self.drive, args=(url,), daemon=True).start()
            return True
        s = signin.SignIn(Pretend(), show=show, say=lambda text: None)
        self.assertEqual(s.run(), ("account", None))
        port = int(seen["url"].split(":")[2].split("/")[0])
        with self.assertRaises(OSError):
            http.client.HTTPConnection("127.0.0.1", port, timeout=1).request("GET", "/")

    def drive(self, url):
        host, key = url.split("/")[2], url.split("/")[3]
        token = None
        c = http.client.HTTPConnection(host, timeout=5)
        c.request("GET", "/%s/" % key, headers={"Host": host})
        token = re.search(r'const TOKEN = "([0-9a-f]+)"', c.getresponse().read().decode()).group(1)
        c.close()
        c = http.client.HTTPConnection(host, timeout=5)
        c.request("POST", "/%s/submit" % key, body=json.dumps({"email": EMAIL, "password": DUMMY}),
                  headers={"Host": host, "Origin": "http://" + host, "Content-Type": "application/json", "X-Continuum-Token": token})
        c.getresponse().read()
        c.close()
        for _ in range(100):
            c = http.client.HTTPConnection(host, timeout=5)
            c.request("GET", "/%s/state" % key, headers={"Host": host})
            if json.loads(c.getresponse().read())["phase"] == "done":
                return
            c.close()
            time.sleep(0.02)

    def test_control_c_before_sending(self):
        s = signin.SignIn(Pretend(), show=lambda url: True, say=lambda text: None)
        real = s.finished.wait
        s.finished.wait = lambda t=None: (_ for _ in ()).throw(KeyboardInterrupt()) if t == 0.5 else real(t)
        with self.assertRaisesRegex(Stop, "Nothing was sent to Apple"):
            s.run()

    def test_no_page_and_the_address_stays_private(self):
        said = []
        s = signin.SignIn(Pretend(), show=lambda url: False, say=said.append)
        with self.assertRaisesRegex(Stop, "couldn't be shown. Nothing was sent"):
            s.run()
        self.assertFalse(any(s.key in line for line in said))
        said.clear()
        s = signin.SignIn(Pretend(), show=lambda url: False, say=said.append, print_url=True)
        s.cancel()
        with self.assertRaises(Stop):
            s.run()
        self.assertTrue(any(line == s.url for line in said))            # Only when asked for: a computer's own browser.

    def test_setup_and_the_trial_sign_in_here(self):
        from unittest.mock import patch
        self.enterContext(patch.object(apple, "prepare_sign_in", return_value=([], True)))
        got = []
        home = self.enterContext(tempfile.TemporaryDirectory())
        old_folder = program.folder
        program.folder = lambda: home
        self.addCleanup(setattr, program, "folder", old_folder)
        real = signin.SignIn.run
        signin.SignIn.run = lambda self: (got.append((self.signer, self.choose)), ("account", "team"))[1]
        self.addCleanup(setattr, signin.SignIn, "run", real)
        self.assertEqual(program.sign_in(lambda *a: None), "account")
        self.assertEqual(program.sign_in(lambda *a: None, lambda a, p: None), ("account", "team"))
        self.assertEqual(len(got), 2)


class Rehearsal(Page):
    def test_the_rehearsal_reaches_only_this_device(self):
        import socket
        reached, real = [], socket.socket.connect

        def connect(sock, address):
            reached.append(address[0])
            return real(sock, address)
        socket.socket.connect = connect
        self.addCleanup(setattr, socket.socket, "connect", real)
        self.addCleanup(setattr, signin.time, "sleep", signin.time.sleep)
        signin.time.sleep = lambda s: None
        self.open(signin.rehearsal)
        self.submit()
        s = self.until("question")
        self.request("POST", "answer", {"id": s["question"]["id"], "value": "again"})
        s = self.until("question")
        self.assertIn("sent again", s["question"]["message"])
        self.request("POST", "answer", {"id": s["question"]["id"], "value": "111111"})
        self.until("done")
        self.assertEqual(set(reached), {"127.0.0.1"})

    def test_the_rehearsal_as_a_command_is_switched_on_by_nothing(self):
        text = pathlib.Path(signin.__file__).read_text().split('if __name__ == "__main__":')[1]
        self.assertIn("SignIn(rehearsal", text)
        for word in ("apple.sign_in", "trial.sign_in", "gsa.login", "TRIAL", "LIVE"):
            self.assertNotIn(word, text)


class Source(unittest.TestCase):
    def test_no_terminal_password_logging_or_clipboard(self):
        here = pathlib.Path(signin.__file__).parent
        for f in here.glob("*.py"):
            text = f.read_text()
            for word in ("getpass", "/dev/tty", "pbpaste", "pbcopy", "interrupt_main", "localStorage", "sessionStorage",
                         "log(password", "print(password", "say(password"):
                self.assertNotIn(word, text, f.name)
        import warnings
        with warnings.catch_warnings():
            warnings.simplefilter("error")
            compile(pathlib.Path(signin.__file__).read_text(), "signin.py", "exec")      # No escape Python would read itself.
        self.assertIn(r'replace(/\s+/g, "")', signin.PAGE)
        page = signin.PAGE
        self.assertNotIn("<form", page)                  # Nothing a browser could send elsewhere by itself.
        self.assertNotIn("http", page.split("<script")[1].split("</script>")[0])


if __name__ == "__main__":
    unittest.main()

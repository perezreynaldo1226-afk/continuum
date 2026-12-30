"""Signing in to Apple on a page, in a-Shell's own web view: the Apple ID, the password in a masked field, Apple's code, the team.

a-Shell's terminal can't hide typing (owner, offline test of prompt.py on the iPhone, 2026-12-29), so the password isn't typed
there. BariStore (pinned, 78c9da13) signs in the same way: its page is served by a small HTTP server on 127.0.0.1 under a random
path, shown with `internalbrowser` (ashell.show_page), and the sign-in runs on a thread of its own, which asks the page for the
code and waits for the answer (app.py, App.ask and App.login; web.py, Handler._route). This is a smaller page of the same kind,
for one sign-in, with stricter checks on what may talk to it:

* It listens on 127.0.0.1 only, on a port the system picks, under a random 128-bit path (the address is given to a-Shell's web
  view and to nobody else), and answers only a Host of 127.0.0.1 or localhost at that port (no DNS rebinding).
* A request that sends something needs, besides the path: JSON, the page's own Origin, no other site's fetch metadata, and a
  random token that only the page has. Other apps and websites can reach a loopback port, but not with all of these.
* Small bodies, short waits, no request logged, no caching, a strict Content-Security-Policy (only the page's own script and
  style, no frames, no forms sent elsewhere).
* One sign-in per run. No automatic second login after failure; the terminal guard preserves a failure across commands.
  Only an explicitly confirmed wrong-password response on the first proof may permit a separate, deliberate retry.
  The page has no retry button.
* The password goes from the page to gsa.login and nowhere else: not to the log, a file, the clipboard, a message or the page
  again. The page empties its field once it is sent.
* How it ended is said once and stays: a cancel wins over a sign-in that ends later, which then hands on no account and asks
  Apple for nothing more. A question takes one reply, and only one it allows. What reaches the page is only this module's own
  words, BariStore's fixed steps and Apple's question, with the Apple ID and password taken out should they be in them.
* The page's address is its key: given to a-Shell's web view only, never printed (unless `print_url`, for a computer).
* The rehearsal (python3 -m continuum_setup.signin, iPhone iOS 27.3.1 24C101: passed, owner, 2026-12-29) is marked as one on the
  page and offers no saved Apple ID, password or code.

The terminal says where to look and how to stop: Cancel on the page, or ctrl-c in a-Shell."""

import html
import json
import os
import re
import secrets
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from . import GATES, Stop, files, prompt

PURPOSE = "Continuum Setup signs in to your Apple developer account."
BODY = 4096             # bytes, the most a request may send
HEAD_WAIT = 15          # seconds for a request to arrive whole
LINGER = 30             # seconds the page is still answered after the end, so that it can show how it ended
POLL = 1.0              # seconds between the page's looks

NOT_SENT = "Cancelled before anything was sent. Nothing was sent to Apple."
UNSURE = ("Whether Apple finished its part isn't known: it may have counted the attempt, sent a code, or told your other devices "
          "about a sign-in. Nothing was asked of your developer account: no certificate, App ID or device was made or changed. "
          "Don't sign in again for now. Send this message, and wait.")
TOO_LONG = "The sign-in was stopped after %d minutes. " % (prompt.SIGN_IN // 60) + UNSURE
CANCELLED = "The sign-in was cancelled. " + UNSURE
WRONG = ("Apple refused the credentials. Nothing was asked of your developer account. See the terminal: a retry is only offered "
         "when the exact failure is confirmed and the sign-in guard allows it.")
REFUSED = ("Apple refused the sign-in for now (too many attempts, or the Apple ID is locked). Don't try again now. Nothing was asked "
           "of your developer account. Send this message.")
FAILED = "The sign-in didn't work (%s). " + UNSURE
NO_PAGE = "The sign-in page couldn't be shown. Nothing was sent to Apple. Send this message."
DONE = "Signed in. Go back to a-Shell's terminal: the rest shows there."
OWN = {NOT_SENT, TOO_LONG, CANCELLED}
FINAL = ("done", "failed", "cancelled")
CODE = re.compile(r"[0-9]{6}")


# The guard is deliberately shared by all Setup commands and accounts on this device.
# A crash, cancellation after submission, unreadable record, or uncertain outcome cannot reset it.
BLOCKED = "Sign-in is blocked after an earlier failure or unfinished attempt. Check Apple Settings and send the diagnostic. Do not sign in again."
PRE_ACCOUNT = "Authentication data was unavailable before any Apple account request. No Apple ID or password proof was sent to Apple. Check the network, and wait before signing in again."
RETRY = "Apple explicitly reported incorrect credentials. Check your Apple Account in Settings. One deliberate retry is available; a further failure blocks sign-in."


RECOVERY_INCIDENT = "f074f180d0a06b29a74fbb3a3b7e126e5f8dad1f"
RECOVERY_QUESTION = ("This is the one incident-specific recovery of Continuum's local block after the initial header HTTP 503 on inventory-11. "
                     "Confirm Apple Account Settings is usable, no Apple lock/security warning is present, and you approve one read-only sign-in. "
                     "A failure or interruption stops recovery permanently. No certificate, registration or installation is permitted. Continue?")


class AuthLimit:
    """No identifiers or credentials on disk. A single exclusive lock covers the form and the final outcome."""

    def __init__(self, home, recovery=False):
        self.recovery = recovery is True
        if self.recovery:
            from . import LIVE, PROBE, TRIAL, TRIAL_INVENTORY, PREREQUISITE_DEVICE, PREREQUISITE_CERTIFICATE, PREREQUISITE_REVOKE
            if TRIAL_INVENTORY is not True or any((LIVE, PROBE, TRIAL, PREREQUISITE_DEVICE, PREREQUISITE_CERTIFICATE, PREREQUISITE_REVOKE)):
                raise Stop("This build cannot recover a sign-in.")
        os.makedirs(home, mode=0o700, exist_ok=True)
        self.path = os.path.join(home, "auth-attempt.json")
        self.recovery_path = os.path.join(home, "auth-recovery-" + RECOVERY_INCIDENT + ".json")
        self.lock = files.Lock(os.path.join(home, "auth-attempt.lock"))
        try:
            data = files.read(self.path)
            entry = {"schema": 1, "state": "ready"} if data is None else files.loads(data)
            if type(entry) is not dict or set(entry) != {"schema", "state"} or type(entry["schema"]) is not int or entry["schema"] != 1 or entry["state"] not in (
                    "ready", "retry", "pending", "blocked"):
                raise ValueError("invalid")
            self.previous = entry["state"]
            if self.recovery:
                # Not an automatic unlock. Only the exact prior blocked schema;
                # pending/corrupt/missing records are never recoverable here.
                if self.previous != "blocked" or data is None or os.path.lexists(self.recovery_path):
                    raise Stop("This one-time incident recovery is unavailable. No sign-in was attempted.")
            elif self.previous not in ("ready", "retry"):
                raise Stop(BLOCKED)
        except (OSError, ValueError, TypeError, KeyError):
            self.close()
            raise Stop(BLOCKED) from None
        except BaseException:
            self.close()
            raise

    def put(self, state):
        files.write(self.path, json.dumps({"schema": 1, "state": state}).encode())

    def begin(self, yes):
        if self.recovery:
            if not yes(RECOVERY_QUESTION):
                raise Stop("Recovery declined. The existing block remains.")
            # The marker is consumed before a form is opened; preserve old
            # block evidence, even if publishing/pending or later work fails.
            files.publish(self.recovery_path, json.dumps({"schema": 1, "incident": RECOVERY_INCIDENT,
                "previous": {"schema": 1, "state": "blocked"}, "state": "consumed"}).encode())
        if self.previous == "retry" and not yes(RETRY + " Use your corrected credentials for that one attempt?"):
            raise Stop("No sign-in was attempted. The one retry remains available.")
        self.put("pending")  # durable before the page can ask for the password

    def finish(self, page, record, success=False):
        if success:
            state = "ready"
        elif self.recovery:
            state = "blocked"  # No second recovery even if no password was sent.
        elif getattr(page, "sent", None) is False:
            state = self.previous  # positively known: no credentials submitted
        elif getattr(page, "sent", None) is True and getattr(page, "phase", None) == "failed" and getattr(page, "message", None) == PRE_ACCOUNT and \
                getattr(record, "pre_account_unavailable", False) is True and getattr(record, "tries", None) == [] and \
                getattr(record, "srp_steps", None) == 0 and getattr(record, "proof", "unknown") is None:
            state = self.previous  # Positive evidence: route exhaustion before any login_on. Never clears an old blocked record.
        elif self.previous == "ready" and getattr(page, "sent", None) is True and getattr(page, "phase", None) == "failed" and getattr(page, "message", None) == WRONG and \
                record.code == -20101 and record.failed == "password" and record.part == "proof" and \
                record.proof == "sent" and record.srp_steps == 1:
            # -22406 is ambiguous in BariStore, -20970 is an unknown account. Neither qualifies.
            state = "retry"
        else:
            state = "blocked"
        self.put(state)
        return RETRY if state == "retry" else BLOCKED if state == "blocked" else None

    def close(self):
        self.lock.close()


class Ended(Exception):
    """The sign-in stopped where the page said so. The message is for the person."""


class Refused(BaseException):
    """No new request after a cancel or past the limit: raised where one would go out (continuum_setup.GATES). Not an Exception, so
    BariStore's `except Exception` doesn't take it for a failed request and try another. The message is for the person."""


class SignIn:
    """One sign-in through the page. `signer(email, password, ask, status)` is apple.sign_in (or trial.sign_in); `choose(account,
    pick)` chooses the team, `pick(teams)` asking the page. `show(url)` opens the page (ashell.show_page)."""

    def __init__(self, signer, choose=None, show=None, say=print, limit=None, clock=time.monotonic, purpose=PURPOSE, rehearsal=False,
                 print_url=False):
        self.signer, self.choose, self.say, self.clock, self.purpose = signer, choose, say, clock, purpose
        self.show = show
        self.limit = prompt.SIGN_IN if limit is None else limit
        self.key, self.token = secrets.token_hex(16), secrets.token_hex(16)
        self.lock, self.finished, self.cancelled = threading.Lock(), threading.Event(), threading.Event()
        self.phase, self.text, self.message, self.question, self.answers = "form", "", "", None, {}
        self.waiting, self.result, self.sent, self.next_id, self.seen_end = None, None, False, 0, threading.Event()
        self.secrets, self.rehearsal, self.print_url = [], rehearsal, print_url

    # The server.

    def start(self):
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        self.server.signin = self
        self.port = self.server.server_address[1]
        self.serving = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.2}, daemon=True, name="page")
        self.serving.start()
        return self

    @property
    def url(self):
        return "http://127.0.0.1:%d/%s/" % (self.port, self.key)

    def close(self):
        self.server.shutdown()
        self.server.server_close()

    # What the page sees.

    def state(self):
        with self.lock:
            out = {"phase": self.phase, "text": self.text, "message": self.message}
            w = self.waiting
            if w is not None and self.phase in ("working", "question"):
                with w.lock:
                    now = self.clock()
                    out["seconds"] = int((w.paused_at if w.paused else now) - w.started)
                out["limit"] = int(self.limit)
            if self.phase == "question" and self.question:
                out["question"] = self.question
            if self.phase in ("done", "failed", "cancelled"):
                self.seen_end.set()
            return out

    def submit(self, email, password):
        """The one sign-in. False when it isn't the time for it (sent before, cancelled, ended)."""
        if not (isinstance(email, str) and isinstance(password, str)) or not email.strip() or not password or len(email) > 320 \
                or len(password) > 1024:
            return False
        with self.lock:
            if self.phase != "form" or self.sent:
                return False
            self.sent, self.phase, self.text = True, "working", "Signing in to Apple"
        threading.Thread(target=self._work, args=(email.strip(), password), daemon=True, name="task").start()
        return True

    def answer(self, qid, value):
        """The page's reply to question `qid`: taken once, and only one the question allows (one of its options, or a code of 6
        digits). False for anything else: a second or late reply, another question's, another value."""
        with self.lock:
            slot = self.answers.get(qid)
            if slot is None or slot[2] or self.phase != "question" or not self.question or self.question["id"] != qid:
                return False
            if not isinstance(value, str) or not (value in slot[3] or slot[4] and CODE.fullmatch(value)):
                return False
            slot[1], slot[2] = value, True
            slot[0].set()
            return True

    def cancel(self):
        """Before sending: nothing was sent. After: stops at its next step; a question waiting is answered with nothing."""
        with self.lock:
            if self.phase in FINAL:
                return
            self.cancelled.set()
            if not self.sent:
                self._end("cancelled", NOT_SENT)
            for slot in self.answers.values():
                slot[0].set()

    # The sign-in, on its own thread.

    def _end(self, phase, message, result=None):
        """Under the lock. How it ended is said once: a later end (a worker after a cancel, a cancel after the end) changes nothing."""
        if self.phase in FINAL:
            return False
        self.phase, self.message, self.result, self.question = phase, message, result, None
        self.finished.set()
        return True

    def _status(self, text, percent=None):
        if self.cancelled.is_set():
            raise Ended(CANCELLED)
        with self.lock:
            if self.phase not in FINAL:
                self.text = self._scrub(text)[:200]

    def _ask(self, kind, message, options):
        """The page's answer, or None when cancelled. The clock stands meanwhile (prompt.Waiting.asking)."""
        if self.cancelled.is_set():
            return None
        event = threading.Event()
        options = [[str(v)[:64], self._scrub(str(label))[:80]] for v, label in options]
        with self.lock:
            if self.phase in FINAL:
                return None
            self.next_id += 1
            qid = self.next_id
            self.answers[qid] = [event, None, False, {v for v, _ in options}, kind == "code"]
            self.question = {"id": qid, "kind": kind, "message": self._scrub(message)[:300], "options": options}
            self.phase = "question"
            if self.cancelled.is_set():
                event.set()
        event.wait()
        with self.lock:
            value = self.answers.pop(qid)[1]
            self.question = None
            if self.phase == "question":
                self.phase = "working"
        return None if self.cancelled.is_set() else value

    def _scrub(self, text):
        """What BariStore says on its way (its steps, Apple's question and the ways to get a code) without the Apple ID or the
        password, should they ever be in it. Its steps are fixed words (gsa.login); a question names Apple's masked numbers."""
        for secret, instead in self.secrets:
            if secret:
                text = text.replace(secret, instead)
        return text

    def _admit(self):
        """The gate of this sign-in's requests (continuum_setup.GATES): none after a cancel or past the limit. A request already on
        its way isn't broken off: it ends by itself, and what Apple did with it isn't known (UNSURE)."""
        if self.cancelled.is_set():
            raise Refused(CANCELLED)
        w = self.waiting
        if w is not None and w.over():
            raise Refused(TOO_LONG)

    def _lift(self):
        try:
            GATES.remove(self._admit)
        except ValueError:
            pass

    def _work(self, email, password):
        self.secrets = [(password, "•••"), (email, "your Apple ID")]
        w = prompt.Waiting(self._status, "Signing in to Apple", self.limit, True, TOO_LONG, clock=self.clock, threaded=False)
        with self.lock:
            self.waiting = w
        GATES.append(self._admit)       # Until it ends: a worker left after ctrl-c sends nothing more.
        try:
            with w:
                def ask(message, ways):         # The shape of __main__.ask_code: what apple.sign_in passes on.
                    return w.asking(self._ask)("code", message, ways)
                account = self.signer(email, password, ask, w.status)
                self.secrets = [("", ""), (email, "your Apple ID")]
                del password
                team = None
                if self.choose is not None:
                    w.status("Loading your team")           # Stops here, before any further request, if cancelled.
                    self._admit()
                    team = self.choose(account, self._pick(w))
                w.check()
            with self.lock:
                # A cancel that came meanwhile wins: no account is handed on, and nothing more is asked of Apple.
                if self.cancelled.is_set():
                    self._end("cancelled", CANCELLED)
                else:
                    self._lift()                            # What comes next (the inventory) has its own limits.
                    self._end("done", DONE, (account, team))
        except BaseException as e:
            message = self.explain(e)
            with self.lock:
                self._end("cancelled" if self.cancelled.is_set() else "failed", message)
        finally:
            self.secrets = []
            self._lift()

    def _pick(self, w):
        def pick(teams):
            if len(teams) == 1:
                return teams[0]
            chosen = w.asking(self._ask)("team", "Which team?", [[str(n), t.name] for n, t in enumerate(teams)])
            if chosen is None or not chosen.isdigit() or not 0 <= int(chosen) < len(teams):
                raise Ended(CANCELLED)
            return teams[int(chosen)]
        return pick

    def explain(self, e):
        """The words for how it ended: only this module's own texts and an error's type. Never what an error says, from BariStore,
        Apple or this program (a Stop of any kind could carry other words): it could hold what was typed."""
        from baristore.apple import gsa
        from .apple import PreAccountUnavailable
        if type(e) is PreAccountUnavailable and not self.cancelled.is_set():
            return PRE_ACCOUNT
        if isinstance(e, (Ended, Refused)) and str(e) in OWN:
            return str(e)
        if type(e) is Stop and str(e) in OWN:
            return str(e)
        if self.cancelled.is_set() or isinstance(e, (gsa.Cancelled, KeyboardInterrupt)):
            return CANCELLED
        if isinstance(e, gsa.UnknownAccount):
            return FAILED % "UnknownAccount"
        if isinstance(e, gsa.WrongPassword):
            return WRONG
        if isinstance(e, gsa.Stop):
            return REFUSED
        return FAILED % type(e).__name__

    # The terminal's part.

    def run(self):
        """Shows the page and waits for its end: (account, team), or Stop with what happened."""
        self.start()
        try:
            shown = (self.show or _show)(self.url)
            if not shown:
                # The address is the page's key: it is never printed, unless asked for (a computer, with its own browser).
                if not self.print_url:
                    raise Stop(NO_PAGE)
                self.say("Open this address in a browser on this computer, and sign in there. Don't share it:")
                self.say(self.url)
            self.say("Sign in on the page. To stop: Cancel on the page, or ctrl, then c, here.")
            here = False
            try:
                while not self.finished.wait(0.5):
                    pass
            except KeyboardInterrupt:
                here = True
                self.cancel()
                self.finished.wait(5)
                if not self.finished.is_set():
                    with self.lock:
                        self._end("cancelled", CANCELLED)
            # Long enough for the page to show how it ended (it looks every POLL seconds), unless it ended here, in the terminal.
            self.seen_end.wait(2 if here or not shown else LINGER)
            with self.lock:
                phase, message, result = self.phase, self.message, self.result
            if phase != "done":
                raise Stop(message)
            return result
        finally:
            self.close()


def _show(url):
    from baristore import ashell
    return bool(ashell.show_page(url))


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"       # every answer closes its connection
    timeout = HEAD_WAIT

    def log_message(self, fmt, *args):  # Nothing of a request is written anywhere.
        pass

    def _send(self, code, body=b"", kind="text/plain; charset=utf-8", nonce=None):
        body = body.encode() if isinstance(body, str) else body
        try:
            self.send_response(code)
            self.send_header("Content-Type", kind)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Referrer-Policy", "no-referrer")
            self.send_header("X-Frame-Options", "DENY")
            self.send_header("Cross-Origin-Opener-Policy", "same-origin")
            self.send_header("Cross-Origin-Resource-Policy", "same-origin")
            self.send_header("Content-Security-Policy",
                             "default-src 'none'; script-src 'nonce-%s'; style-src 'nonce-%s'; connect-src 'self'; img-src 'none'; "
                             "form-action 'none'; frame-ancestors 'none'; base-uri 'none'" % (nonce, nonce) if nonce else
                             "default-src 'none'; frame-ancestors 'none'")
            self.end_headers()
            self.wfile.write(body)
        except OSError:
            pass

    def _route(self):
        """The route under the page's path, or None (and the refusal sent)."""
        s = self.server.signin
        host = self.headers.get("Host") or ""
        if host not in ("127.0.0.1:%d" % s.port, "localhost:%d" % s.port):
            self._send(403)
            return None
        key, slash, route = self.path.lstrip("/").partition("/")
        if not secrets.compare_digest(key.encode(), s.key.encode()) or not slash or "?" in route or "#" in route:
            self._send(404)
            return None
        fetched = self.headers.get("Sec-Fetch-Site")
        if fetched not in (None, "same-origin", "none"):
            self._send(403)
            return None
        return route

    def do_GET(self):
        route = self._route()
        if route is None:
            return
        s = self.server.signin
        if route == "":
            nonce = secrets.token_urlsafe(16)
            page = PAGE
            for name, value in ((REHEARSAL if s.rehearsal else REAL).items()):
                page = page.replace("{%s}" % name, value)
            page = page.replace("{PURPOSE}", html.escape(s.purpose)).replace("{NONCE}", nonce).replace("{TOKEN}", s.token) \
                .replace("{POLL}", str(int(POLL * 1000)))
            return self._send(200, page, "text/html; charset=utf-8", nonce)
        if route == "state":
            return self._send(200, json.dumps(s.state()), "application/json")
        self._send(404)

    def do_POST(self):
        route = self._route()
        if route is None:
            return
        s = self.server.signin
        origin = self.headers.get("Origin")
        host = self.headers.get("Host")
        if origin != "http://" + host or (self.headers.get("Content-Type") or "").split(";")[0].strip() != "application/json" or \
                not secrets.compare_digest((self.headers.get("X-Continuum-Token") or "").encode(), s.token.encode()):
            return self._send(403)
        try:
            n = int(self.headers.get("Content-Length") or "-1")
        except ValueError:
            n = -1
        if not 0 < n <= BODY:
            return self._send(413)
        try:
            body = json.loads(self.rfile.read(n))
        except (ValueError, OSError):
            return self._send(400)
        if not isinstance(body, dict):
            return self._send(400)
        if route == "submit":
            ok = s.submit(body.get("email"), body.get("password"))
            body = None
            return self._send(200 if ok else 409, json.dumps({"ok": ok}), "application/json")
        if route == "answer":
            ok = isinstance(body.get("id"), int) and s.answer(body["id"], body.get("value"))
            return self._send(200 if ok else 409, json.dumps({"ok": ok}), "application/json")
        if route == "cancel":
            s.cancel()
            return self._send(200, json.dumps({"ok": True}), "application/json")
        self._send(404)


# What differs on the rehearsal's page: marked as one everywhere, and nothing that would offer the person's saved Apple ID,
# password or a code from a message (a text field shown as dots instead of a password field, no autocomplete).
REAL = {"TITLE": "Sign in to Apple", "BANNER": "", "IS_REHEARSAL": "false",
        "EMAIL": 'type="email" inputmode="email" autocomplete="username"',
        "PASSWORD": 'type="password" autocomplete="current-password"',
        "CODE": 'autocomplete="one-time-code"'}
REHEARSAL = {"TITLE": "REHEARSAL: nothing is sent", "IS_REHEARSAL": "true",
             "BANNER": '<p class="banner" role="note">Rehearsal. Nothing is sent anywhere. Type made-up words, not your Apple ID or '
                       'password, and any 6 digits as the code.</p>',
             "EMAIL": 'type="text" autocomplete="off" name="rehearsal-name"',
             "PASSWORD": 'type="text" class="masked" autocomplete="off" name="rehearsal-word"',
             "CODE": 'autocomplete="off"'}

PAGE = """<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="referrer" content="no-referrer">
<title>{TITLE}</title>
<style nonce="{NONCE}">
:root { color-scheme: light dark; --fg: #1d1d1f; --muted: #6e6e73; --bg: #f5f5f7; --card: #fff; --line: #d2d2d7; --accent: #0071e3;
        --bad: #c9252d; }
@media (prefers-color-scheme: dark) { :root { --fg: #f5f5f7; --muted: #a1a1a6; --bg: #000; --card: #1c1c1e; --line: #3a3a3c;
        --accent: #2997ff; --bad: #ff6961; } }
* { box-sizing: border-box; }
body { margin: 0; font: 17px/1.4 -apple-system, system-ui, sans-serif; color: var(--fg); background: var(--bg); }
main { max-width: 26rem; margin: 0 auto; padding: 1.5rem 1rem 3rem; }
h1 { font-size: 1.5rem; margin: .5rem 0 .25rem; }
p { margin: .5rem 0; }
.muted { color: var(--muted); font-size: .9rem; }
.card { background: var(--card); border: 1px solid var(--line); border-radius: 12px; padding: 1rem; margin-top: 1rem; }
label { display: block; font-size: .9rem; color: var(--muted); margin: .75rem 0 .25rem; }
input { width: 100%; font: inherit; padding: .7rem .75rem; border: 1px solid var(--line); border-radius: 10px; background: transparent;
        color: inherit; }
.row { display: flex; gap: .5rem; }
.row input { flex: 1; }
button { font: inherit; border-radius: 10px; padding: .7rem 1rem; border: 1px solid var(--line); background: transparent; color: inherit; }
button.main { background: var(--accent); border-color: var(--accent); color: #fff; width: 100%; margin-top: 1rem; }
button.plain { width: 100%; margin-top: .5rem; }
button:disabled { opacity: .5; }
.options button { width: 100%; margin-top: .5rem; text-align: left; }
.spin { width: 1.2rem; height: 1.2rem; border: 3px solid var(--line); border-top-color: var(--accent); border-radius: 50%;
        display: inline-block; vertical-align: -.2rem; margin-right: .5rem; animation: turn 1s linear infinite; }
@keyframes turn { to { transform: rotate(360deg); } }
@media (prefers-reduced-motion: reduce) { .spin { animation: none; } }
.bad { color: var(--bad); }
.banner { background: #ffd60a; color: #1d1d1f; border-radius: 10px; padding: .6rem .8rem; font-weight: 600; }
.masked { -webkit-text-security: disc; }
[hidden] { display: none !important; }
</style>
</head>
<body>
<main>
<h1>{TITLE}</h1>
{BANNER}
<p class="muted">{PURPOSE} Your password goes to Apple only, as a proof that you know it. It is not saved, and this page forgets it
once it is sent.</p>

<section id="form" class="card">
  <label for="email">Apple ID</label>
  <input id="email" {EMAIL} autocapitalize="off" autocorrect="off" spellcheck="false">
  <label for="password">Password</label>
  <div class="row">
    <input id="password" {PASSWORD} autocapitalize="off" autocorrect="off" spellcheck="false">
    <button id="toggle" type="button" aria-controls="password" aria-pressed="false">Show</button>
  </div>
  <p id="formerror" class="bad" role="alert" hidden></p>
  <button id="send" class="main" type="button">Sign in</button>
  <button id="cancel0" class="plain" type="button">Cancel</button>
  <p class="muted">It signs in once. If anything goes wrong it stops and says why: it doesn't try again by itself.</p>
</section>

<section id="working" class="card" hidden aria-live="polite">
  <p><span class="spin" aria-hidden="true"></span><span id="text">Signing in to Apple</span></p>
  <p class="muted"><span id="seconds">0</span> s. After <span id="limit">300</span> s it stops at its next step.</p>
  <button id="cancel1" class="plain" type="button">Cancel</button>
</section>

<section id="question" class="card" hidden>
  <p id="qmessage"></p>
  <div id="code" hidden>
    <label for="codefield">Code</label>
    <input id="codefield" inputmode="numeric" {CODE} maxlength="6" pattern="[0-9]*">
    <p id="codehint" class="bad" role="alert" hidden>The code has 6 digits.</p>
    <button id="sendcode" class="main" type="button">Send the code</button>
  </div>
  <div id="options" class="options"></div>
  <p class="muted">The clock stands while Apple waits for you.</p>
  <button id="cancel2" class="plain" type="button">Cancel</button>
</section>

<section id="end" class="card" hidden role="status">
  <p id="endmessage"></p>
  <p class="muted">Nothing more happens here. You can close this page.</p>
</section>

<p id="lost" class="bad" hidden role="alert">No answer from a-Shell. Keep a-Shell in front. If this stays, go back to a-Shell's terminal.</p>
</main>
<script nonce="{NONCE}">
"use strict";
const TOKEN = "{TOKEN}", POLL = {POLL}, REHEARSAL = {IS_REHEARSAL};
const $ = id => document.getElementById(id);
let phase = "form", qid = null, seconds = null, at = 0, stopped = false;

async function post(route, body) {
  const r = await fetch(route, {method: "POST", headers: {"Content-Type": "application/json", "X-Continuum-Token": TOKEN},
                                body: JSON.stringify(body), cache: "no-store", credentials: "omit", redirect: "error"});
  return r.ok;
}

function show(id) {
  for (const s of ["form", "working", "question", "end"]) $(s).hidden = s !== id;
}

function masked() {
  return REHEARSAL ? $("password").classList.contains("masked") : $("password").type === "password";
}
function mask(on) {
  if (REHEARSAL) $("password").classList.toggle("masked", on);
  else $("password").type = on ? "password" : "text";
}
$("toggle").addEventListener("click", () => {
  const hidden = masked();
  mask(!hidden);
  $("toggle").textContent = hidden ? "Hide" : "Show";
  $("toggle").setAttribute("aria-pressed", String(hidden));
});

$("send").addEventListener("click", async () => {
  const email = $("email").value.trim(), password = $("password").value;
  if (!email || !password) {
    $("formerror").textContent = "Type your Apple ID and your password.";
    $("formerror").hidden = false;
    return;
  }
  $("send").disabled = true;
  $("password").value = "";
  mask(true);
  show("working");
  try { await post("submit", {email, password}); } catch (e) {}
  look();
});

for (const id of ["cancel0", "cancel1", "cancel2"]) {
  $(id).addEventListener("click", async () => {
    $(id).disabled = true;
    $("password").value = "";
    try { await post("cancel", {}); } catch (e) {}
    look();
  });
}

async function reply(value) {
  if (qid === null) return;
  const id = qid;
  qid = null;
  $("codefield").value = "";
  try { await post("answer", {id, value}); } catch (e) {}
  look();
}
$("sendcode").addEventListener("click", () => {
  const code = $("codefield").value.replace(/\\s+/g, "");
  if (!/^[0-9]{6}$/.test(code)) {
    $("codehint").hidden = false;
    return;
  }
  $("codehint").hidden = true;
  reply(code);
});

function render(s) {
  phase = s.phase;
  if (s.phase === "form") return;
  $("password").value = "";
  if (s.phase === "working" || s.phase === "question") {
    $("text").textContent = s.text || "Signing in to Apple";
    seconds = s.seconds || 0;
    at = Date.now();
    $("seconds").textContent = String(seconds);
    $("limit").textContent = String(s.limit || 300);
  }
  if (s.phase === "working") return show("working");
  if (s.phase === "question" && s.question) {
    if (qid !== s.question.id) {
      qid = s.question.id;
      $("qmessage").textContent = s.question.message;
      $("code").hidden = s.question.kind !== "code";
      const options = $("options");
      options.replaceChildren();
      for (const [value, label] of s.question.options) {
        const b = document.createElement("button");
        b.type = "button";
        b.textContent = label;
        b.addEventListener("click", () => reply(value));
        options.appendChild(b);
      }
    }
    return show("question");
  }
  stopped = true;
  $("endmessage").textContent = s.message;
  $("endmessage").className = s.phase === "done" ? "" : "bad";
  show("end");
}

async function look() {
  if (stopped) return;
  try {
    const r = await fetch("state", {cache: "no-store", credentials: "omit", redirect: "error"});
    if (!r.ok) throw new Error();
    $("lost").hidden = true;
    render(await r.json());
  } catch (e) {
    if (phase !== "form") $("lost").hidden = false;
  }
}

setInterval(() => {
  if (seconds !== null && (phase === "working")) $("seconds").textContent = String(seconds + Math.floor((Date.now() - at) / 1000));
}, 250);
setInterval(look, POLL);
look();
</script>
</body>
</html>
"""


def rehearsal(email, password, ask, status):
    """A sign-in that only pretends: the page, the progress, a code and the end, with nothing sent anywhere. Made-up words; the
    pretend code has 6 digits, like Apple's."""
    status("Pretending to sign in (nothing is sent)")
    time.sleep(2)
    message = "Pretend code: type any 6 digits. Nothing is sent."
    for _ in range(8):
        code = ask(message, [("again", "Send the code again (pretend)")])
        if code is None:
            from baristore.apple import gsa
            raise gsa.Cancelled()
        if CODE.fullmatch(code):
            status("Pretending to check the code")
            time.sleep(2)
            return "rehearsal"
        message = "Pretend code, sent again: type any 6 digits." if code == "again" else "A code has 6 digits. Type any 6 digits."
    raise Ended(CANCELLED)


if __name__ == "__main__":
    import sys
    # The page alone, with a pretend sign-in: no account, no phone, nothing sent anywhere. Type made-up words, not your own.
    try:
        SignIn(rehearsal, say=lambda text: print(text, flush=True), rehearsal=True,
               purpose="This page only rehearses the sign-in.").run()
        print("The rehearsal worked: the page showed, took the words and the code, and ended. Nothing was sent anywhere.")
    except Stop as e:
        sys.exit("The rehearsal ended: " + str(e).split(" Whether Apple")[0] + " (A rehearsal sends nothing anywhere.)")

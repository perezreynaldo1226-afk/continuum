"""The Apple account, through BariStore's sign-in and developer services.

Nothing is revoked, and nothing is made without the plan the user agreed to."""

import base64
import hashlib
from http.client import HTTPException
import os
import re
import socket
import ssl
import time
import urllib.parse

import threading

from baristore import crypto, der, http, state
from baristore.apple import anisette, gsa, portal
from baristore.sign import bundle, p12

from . import Stop, admit, check_live, files, ledger

# The anisette servers a sign-in may use: SideStore's own (SideStore/anisette-servers, servers.json, checked 2026-12-29:
# "SideStore (New)" is new.ani.sidestore.io, which SideStore's troubleshooting page names first for login errors). They see that
# someone signs in, but no name or password. Changed only with a new version of this program; no list from the web.
# jk and jk2: jkcoxson's, which advertise a current Mac (macOS 27): Apple issues the Xcode token to macOS-library identities, and
# since October 2026 not to Windows ones (-80046). Chosen by name only; the default stays SideStore's.
SERVERS = {"new": "https://new.ani.sidestore.io", "io": "https://ani.sidestore.io", "app": "https://ani.sidestore.app",
           "jk": "https://mac-ani.jkcoxson.com", "jk2": "https://ani.jkcoxson.com"}
# Two at most at a sign-in, as before (each gets up to gsa.IDENTITIES identities): the first, then the second.
CHOSEN = ("new", "io")
ANISETTE = tuple(SERVERS[a] for a in CHOSEN)


# The owner's own server (private_anisette.py) when it was chosen by name, alone: then the only one, never with SERVERS.
PRIVATE = None


def choose_servers(text):
    """The servers for the next sign-in, by name: "io,app". One or two of SERVERS, each once; or "private" alone, while
    PRIVATE_ANISETTE is on. Stop for anything else."""
    global CHOSEN, ANISETTE, PRIVATE
    names = tuple(n.strip() for n in str(text).split(","))
    if "private" in names:
        from . import PRIVATE_ANISETTE, private_anisette, __main__ as program
        if names != ("private",):
            raise Stop("The private anisette server is used alone, never with SideStore's. Nothing was asked.")
        if not PRIVATE_ANISETTE:
            raise Stop("This is a test build. It can't use a private anisette server yet. Nothing was asked.")
        PRIVATE = private_anisette.load(program.folder())
        CHOSEN, ANISETTE = names, (PRIVATE.origin,)
        return CHOSEN
    if not 1 <= len(names) <= 2 or len(set(names)) != len(names) or not all(n in SERVERS for n in names):
        raise Stop("The anisette servers are named from these, one or two: %s. Nothing was asked." % ", ".join(SERVERS))
    CHOSEN, ANISETTE, PRIVATE = names, tuple(SERVERS[n] for n in names), None
    return CHOSEN


def url(name):
    """The origin of a chosen server."""
    return PRIVATE.origin if name == "private" and PRIVATE is not None else SERVERS[name]


# BariStore's TLS context (Apple's roots) for everything, except while the private server's provisioning WebSocket opens, in the
# thread that opens it: then that server's own context. Nothing else ever gets the private CA.
_tls = http.tls_context
_scope = threading.local()


def _scoped_tls():
    return PRIVATE.context if PRIVATE is not None and getattr(_scope, "private", False) else _tls()
GROUPS = "com.apple.security.application-groups"
CERTIFICATE_REQUEST = "submitDevelopmentCSR"     # The one place a certificate is asked for (Account.certificate).
APP_GROUPS = "APG3427HIY"           # The App ID feature that lets it have app groups (BariStore's assign_groups).


class Client(http.Client):
    """Apple's tokens go to Apple only: no redirects, no other hosts, no plain http.
    Counts the requests of which at least one byte may have left, right before it does."""

    def __init__(self, *args, **more):
        super().__init__(*args, **more)
        self.written = {}

    def _connect(self, scheme, host, port, proxy, timeout):
        c = super()._connect(scheme, host, port, proxy, timeout)
        if PRIVATE is not None and scheme == "https" and (host, port) == (PRIVATE.host, PRIVATE.port):
            c._context = PRIVATE.context        # The owner's CA and this iPhone's certificate, for that origin only.
        send = c.send

        def counted(data):
            if c.sock is None:
                c.connect()             # Name, connection and TLS. Nothing of the request.
            self.written[c.asked] = self.written.get(c.asked, 0) + 1
            send(data)
        c.send = counted
        put = c.putrequest

        def named(method, target, **more):
            c.asked = target.split("?")[0].rsplit("/", 1)[-1].removesuffix(".action")
            put(method, target, **more)
        c.putrequest = named
        return c

    def request(self, method, url, headers=None, body=None, json=None, timeout=None, redirects=0):
        u = urllib.parse.urlsplit(url)
        host = u.hostname or ""
        own = "%s://%s" % (u.scheme, u.netloc)
        if u.scheme != "https" or not (host.endswith(".apple.com") and u.port in (None, 443) or own in ANISETTE):
            raise http.HttpError("this address is not allowed")
        if own in ANISETTE and any(http.Headers(headers or {}).get(n) for n in ("X-Apple-GS-Token", "X-Apple-Identity-Token")):
            raise http.HttpError("this address may not see the sign-in")
        admit()                         # Before any of it is sent. One already on its way is not broken off.
        result = super().request(method, url, headers=headers, body=body, json=json, timeout=timeout, redirects=0)
        # Pinned GrandSlam.plist_post otherwise retries HTTP 429 twice, even on
        # a credential-bearing request. Stop before that loop sees the response.
        if host.endswith(".apple.com") and record.phase in ("lookup", "password", "code", "token") and result.status == 429:
            result.close()
            raise gsa.Stop("Apple is limiting sign-ins. Do not try again.")
        return result


_dial = http.dial


def _admitted_dial(*a, **more):
    admit()
    return _dial(*a, **more)


def _no_log(text):
    """BariStore's sign-in and developer-service lines aren't kept: they carry Apple's and the servers' own words."""


def restrict():
    """Takes away what BariStore may change by itself: its list of servers comes from the web at every sign-in. And what it would
    say or do by itself: no log of the sign-in, and no connection the gates (continuum_setup.GATES) don't admit. Starts a new
    record of the sign-in (Attempts)."""
    http.dial = _admitted_dial
    gsa.log = anisette.log = portal.log = _no_log
    global record
    record = Attempts()
    record.watch()
    http.tls_context = _scoped_tls
    anisette.SERVERS = list(ANISETTE)
    anisette.refresh = lambda failed=False: None
    anisette.servers = lambda: list(ANISETTE)
    anisette.policy = lambda: (None, True)
    gsa.http_client = lambda: Client(timeout=60, fresh=True)
    gsa.IDENTITIES = 5              # New identities to try at a sign-in, instead of 20.
    http.DNS_SERVERS = ()           # No one else is asked where Apple is.
    portal.MACHINE_NAME = "Continuum"


# What a sign-in that failed may say about itself, in the terminal (Attempts.lines): only these words and numbers. Never what Apple or
# a server said, never a token, an identifier, a number, the Apple ID or anything typed.
CODES = {-20101: "wrong password", -22406: "credentials or sign-in environment refused", -20970: "unknown Apple ID", -20209: "account locked",
         -80045: "identity refused", -80046: "identity refused", -23782: "identity refused", -22410: "identity made for another client",
         gsa.MISMATCH: "identity refused (environment mismatch)", -21669: "wrong code", -22421: "anisette resync asked"}
PHASES = {"anisette": "asking the anisette server", "lookup": "Apple's lookup", "password": "the password step (SRP)",
          "code": "the verification code", "token": "the developer token", "teams": "the team list", "portal": "the developer services"}
# After a sign-in, what a developer-services request can end in (BariStore's portal errors), by name only.
AFTER = ("HeadersUnavailable", "SessionEnded", "PortalError")
OUTCOMES = ("ProofUnclear", "WrongPassword", "UnknownAccount", "IdentityRefused", "ServiceRefused", "NoCode", "Stop", "Cancelled", "IdentityLost",
            "Refused", "Other", "Unanswered", "Unusable")
ADVICE = {
    "IdentityRefused": "Apple turned down the sign-in identity the anisette server made. This does not confirm a wrong password. "
                       "Don't sign in again for now: send these lines, and wait.",
    "ServiceRefused": "Apple's sign-in service answered with an error (HTTP 503). Don't sign in again for now: send these lines, and "
                      "wait.",
    "Unanswered": "The anisette servers didn't answer. Check Wi-Fi and the VPN. Don't sign in again for now: send these lines, and wait.",
    "Unusable": "The anisette servers couldn't be used. Don't sign in again for now: send these lines, and wait.",
    "WrongPassword": "Apple refused the credentials. Check the account in Apple Settings. Only the persistent sign-in guard can allow one explicit retry.",
    "UnknownAccount": "Apple did not recognize the account. Check the address in Apple Settings; do not retry here.",
    "Stop": "Apple asked to stop for now (too many tries, or the account is locked). Do not sign in again here. Use Apple Settings or official account recovery.",
    "NoCode": "Apple didn't send a verification code. Don't sign in again for now: send these lines, and wait.",
    "ProofUnclear": "The password proof may have been sent, and what came back wasn't clear, so it wasn't sent again. Don't sign in "
                    "again for now: send these lines, and wait.",
}
OTHER_ADVICE = "Don't sign in again for now: send these lines, and wait."
ADVICE_AFTER = {
    "HeadersUnavailable": "The sign-in finished. Then the anisette data the next request needs couldn't be had, so that request "
                          "wasn't sent: nothing was asked of your developer account. Don't sign in again for now: send these lines, "
                          "and wait.",
    "SessionEnded": "The sign-in finished, and then the developer services didn't take it. Nothing was changed on your account. "
                    "Don't sign in again for now: send these lines, and wait.",
}
# Where in the password step an attempt was, in fixed words: the anisette headers come first, then Apple's two steps.
PARTS = {"headers": "while getting the anisette headers", "name": "at Apple's first step (the name)",
         "proof": "at Apple's second step (the password proof)", "lookup": "at Apple's lookup", "anisette": "asking the anisette server",
         "code": "at the verification code", "token": "at the developer token", "teams": "at the team list",
         "portal": "at the developer services"}
# Whether a password-proof request left, as Continuum's Client counts it: bytes of it may have gone, none went, or it can't be told.
# Never whether Apple received or read it.
PROOF = {"sent": "may have been sent", "not": "wasn't sent", "unknown": "can't be told"}


class AuthStopped(Exception):
    """A failed login_on must not enter BariStore's automatic fallback loop."""


class PreAccountUnavailable(Stop):
    """Only the explicit pre-account route selection failed; no login_on was entered."""


class ProofUnclear(AuthStopped):
    """A password proof that may have left, and an unclear end: BariStore's gsa.login doesn't catch it, so no other server or identity
    is tried, and no proof is sent again. Not a gsa.Stop: the page would say Apple refused."""
# What was underneath a plain Other, from the classes and BariStore 1.7.5's own fixed messages only; never Apple's or a server's words.
BENEATH = (("starts", "Apple's answer lacks", "a part missing from Apple's answer"), ("is", "no iteration count", "a part missing from Apple's answer"),
           ("is", "no c", "a part missing from Apple's answer"), ("starts", "Apple asked for an unsupported protocol", "a protocol Continuum doesn't know"),
           ("is", "Apple's server proof did not verify", "Apple's proof didn't match"),
           ("is", "cannot decrypt Apple's session data", "Apple's session data couldn't be opened"),
           ("starts", "Apple answered with something that is not a plist", "Apple's answer wasn't readable"),
           ("starts", "Apple's URL bag has no", "Apple's list of addresses lacks one"))


class Attempts:
    """Which step, which server and which of Apple's codes each attempt of one sign-in ended at, from fixed lists only."""

    def __init__(self):
        self.phase, self.code, self.tries, self.failed = None, None, [], None
        self.blind = False
        self.part, self.proof, self.more = None, None, []       # `more`: (part, proof, beneath) of each try; proof: PROOF or None.
        self.stopped = False                                    # No automatic new login after a failed login_on.
        self.unclear = False
        self.srp_steps = 0
        self.after = None                                       # (phase, AFTER name or "Other", fixed words): after signing in.
        self.asked = []                                         # (phase, server, fixed words): each server asked for anisette data.
        self.anisette_events = []                               # (phase, operation, server alias, fixed words)
        self.anisette_failures = []                             # Failed login_on attempt, with only its own events and proof state.
        self.provisioning = None                               # Alias during the existing provisioning call; no new request.
        self.route_checks = []                                # Only pre-account header checks, fixed words.
        self.pre_account_unavailable = False                  # Set only on explicit route exhaustion before login_on.

    def watch(self):
        """Around BariStore's own steps (the names gsa.login and gsa.login_on call): nothing else changes."""
        def step(name, phase, real):
            def stepped(*a, **more):
                self.phase = phase
                if phase == "password":
                    self.srp_steps += 1
                return real(*a, **more)
            setattr(gsa, name, stepped)
        for name, phase in (("srp_login", "password"), ("second_factor", "code"), ("app_token", "token")):
            step(name, phase, REAL[name])

        def call(portal_, endpoint, *a, **more):
            """A developer-services request, after the sign-in: the team list first. Its phase, and how it ended if it failed."""
            self.phase = "teams" if endpoint == "listTeams" else "portal"
            try:
                return REAL["call"](portal_, endpoint, *a, **more)
            except BaseException as e:
                if self.after is None:
                    self.after = (self.phase, next((c.__name__ for c in type(e).__mro__ if c.__name__ in AFTER), "Other"),
                                  beneath(e))
                    self.failed = self.phase
                raise
        portal.Portal.call = call

        def get_headers(anisette_, client, server, body):
            """Each server asked for anisette data, and what it gave, in fixed words."""
            phase = self.phase
            try:
                reply = REAL["_get_headers"](anisette_, client, server, body)
            except BaseException as e:
                words = headers_fault(e)
                self.asked.append((phase, alias(server), words))
                self.anisette_events.append((phase, "header request", alias(server), words))
                raise
            words = "headers" if reply.get("result") == "Headers" else "no headers"
            self.asked.append((phase, alias(server), words))
            self.anisette_events.append((phase, "header request", alias(server), words))
            return reply
        anisette.Anisette._get_headers = get_headers

        def provision(identity, gs):
            previous = self.provisioning
            server, phase = alias(identity.server), self.phase
            self.provisioning = server
            try:
                result = REAL["_provision"](identity, gs)
            except BaseException as e:
                self.anisette_events.append((phase, "identity provisioning", server, provisioning_fault(e)))
                raise
            else:
                self.anisette_events.append((phase, "identity provisioning", server, "completed"))
                return result
            finally:
                self.provisioning = previous
        anisette.Anisette._provision = provision

        def websocket(*a, **more):
            server, phase = self.provisioning, self.phase
            url_ = a[0] if a else more.get("url")
            _scope.private = PRIVATE is not None and url_ == PRIVATE.websocket
            try:
                result = REAL["websocket"](*a, **more)
            except BaseException as e:
                if server is not None:
                    self.anisette_events.append((phase, "provisioning WebSocket", server, provisioning_fault(e)))
                raise
            finally:
                _scope.private = False
            if server is not None:
                self.anisette_events.append((phase, "provisioning WebSocket", server, "opened"))
            return result
        http.websocket = websocket

        def grand_slam(server, adv, how):
            self.phase = "lookup"
            try:
                gs = REAL["GrandSlam"](server, adv, how)
            except BaseException as e:
                self.tries.append((alias(server), how if how in anisette.CLAIMS else None, outcome(e), None))
                self.more.append(("lookup", None, beneath(e)))
                self.failed = "lookup"
                raise
            self.follow(gs)
            return gs
        gsa.GrandSlam = grand_slam

        def checked(response):
            try:
                return REAL["check"](response)
            except gsa.LoginError:
                status = response.get("Status") if isinstance(response, dict) else None
                code = status.get("ec") if isinstance(status, dict) else None
                self.code = code if type(code) is int and code in CODES else "other"
                raise
        gsa.check = checked

        def advertised(client, server):
            self.phase = "anisette"
            try:
                return REAL["advertised"](client, server)
            except RuntimeError as e:
                self.tries.append((alias(server), None, outcome(e), None))
                self.more.append(("anisette", None, beneath(e)))
                raise
        anisette.advertised = advertised

        def login_on(gs, email, password, ask):
            self.code, self.part, self.proof = None, None, "unknown" if self.blind else None
            self.srp_steps = 0
            began = len(self.anisette_events)
            try:
                account = REAL["login_on"](gs, email, password, ask)
            except BaseException as e:
                self.tries.append((alias(gs.anisette.server), claim(gs), outcome(e), self.code))
                self.more.append((self.part if self.phase == "password" else self.phase, self.proof, beneath(e)))
                self.failed = self.phase
                events = tuple(self.anisette_events[began:])
                if events:
                    self.anisette_failures.append((len(self.tries), alias(gs.anisette.server), claim(gs), self.proof, events))
                # Upstream also retries ServiceRefused, IdentityRefused and NoCode, including
                # after the proof. Never allow another login_on within this submission.
                if isinstance(e, (gsa.Other, gsa.ServiceRefused, gsa.IdentityRefused, gsa.NoCode)):
                    self.stopped = True
                    self.unclear = isinstance(e, gsa.Other) and self.proof in ("sent", "unknown")
                    raise (ProofUnclear() if self.unclear else AuthStopped()) from e
                raise
            self.tries.append((alias(gs.anisette.server), claim(gs), "signed in", None))
            self.more.append((None, self.proof, None))
            return account
        gsa.login_on = login_on

    def follow(self, gs):
        """Which part of the password step an attempt is in, and whether the password proof left. A session without these (an
        offline test's) is left as it is."""
        headers, post = getattr(gs, "headers", None), getattr(gs, "plist_post", None)
        self.blind = headers is None or post is None
        if self.blind:                                          # Then whether a proof left can't be told: see login_on.
            return

        def headed(*a, **more):
            if self.phase == "password":
                self.part = "headers"
            return headers(*a, **more)

        def posted(url, body, extra=None):
            step = (body.get("Request") or {}).get("o") if isinstance(body, dict) else None
            if self.provisioning is not None and step not in ("init", "complete"):  # Existing provisioning exchange, no body or URL kept.
                server, phase = self.provisioning, self.phase
                try:
                    answer = post(url, body, extra)
                except BaseException as e:
                    self.anisette_events.append((phase, "Apple provisioning exchange", server, provisioning_fault(e)))
                    raise
                self.anisette_events.append((phase, "Apple provisioning exchange", server, "answered"))
                return answer
            if self.phase != "password" or step not in ("init", "complete"):
                return post(url, body, extra)
            self.part = "name" if step == "init" else "proof"
            if step == "init":
                return post(url, body, extra)
            target = url.split("?")[0].rsplit("/", 1)[-1].removesuffix(".action") if isinstance(url, str) else None
            http = getattr(gs, "http", None)
            written = getattr(http, "written", None)
            before = count(written, target)
            try:
                return post(url, body, extra)
            finally:
                now = getattr(http, "written", None)
                after = count(now, target) if now is written else None    # Replaced while the proof was posted: not the same count.
                if before is None or after is None or after < before:   # Missing, malformed, replaced or reset: it can't be told.
                    found = "unknown"
                else:
                    found = "sent" if after > before else "not"
                order = (None, "not", "unknown", "sent")               # Two proofs in one attempt (after a code): the stronger.
                self.proof = max(self.proof, found, key=order.index)
        gs.headers, gs.plist_post = headed, posted

    def lines(self):
        """The terminal's words for a sign-in that didn't end signed in. Empty when nothing was attempted."""
        checks = ["Pre-account authentication data: server %s: %s" % item for item in self.route_checks]
        if not self.tries:
            return checks
        last = self.tries[-1]
        counted = {}
        for t in self.tries:
            counted[t] = counted.get(t, 0) + 1
        said = ["Sign-in diagnostic (Continuum's own words, nothing of what was typed):",
                "  %d attempt(s), ended at: %s" % (len(self.tries), PHASES.get(self.failed or self.phase, "before Apple")),
                *["  %s× server %s%s: %s%s" % (n, server, " as %s" % how if how else "", what,
                                               ", Apple code %d (%s)" % (code, CODES[code]) if type(code) is int else
                                               ", Apple code not on the known list" if code == "other" else "")
                  for (server, how, what, code), n in counted.items()]]
        more = self.more + [(None, None, None)] * (len(self.tries) - len(self.more))
        parts = {}
        for (server, how, what, code), (part, _, under) in zip(self.tries, more):
            if what != "signed in" and (part or under):
                t = (server, how, part, under)
                parts[t] = parts.get(t, 0) + 1
        said += checks
        said += ["  %s× server %s%s: %s%s" % (n, server, " as %s" % how if how else "", PARTS.get(part, "at an unnamed step"),
                                              " (%s)" % under if under else "") for (server, how, part, under), n in parts.items()]
        for number, server, how, proof, events in self.anisette_failures:
            said.append("  Attempt %d (server %s as %s), anisette details:" % (number, server, how))
            for phase, operation, route, words in events:
                said.append("    %s, %s, server %s: %s" % (PHASES.get(phase, "unnamed step"), operation, route, words))
            said.append("    Password proof: %s." % (PROOF[proof] if proof in PROOF else "proof stage not recorded"))
        proofs = [proof for _, proof, _ in more]
        if any(proofs):
            said.append("  The password-proof request %s." % "; ".join(
                "%s in %d attempt(s)" % (PROOF[k], proofs.count(k)) for k in ("sent", "unknown", "not") if proofs.count(k)) +
                        " Whether Apple received it isn't known.")
        stopped = self.stopped
        if stopped:
            said.append("  It stopped there: no other server or identity was tried, so no proof was sent again.")
        if self.after:
            phase, name, under = self.after
            said.append("  After the sign-in: %s, %s%s." % (PARTS.get(phase, "at an unnamed step"), name, " (%s)" % under if under else ""))
            servers = ["server %s: %s" % (server, words) for at, server, words in self.asked if at == phase]
            if servers:
                said.append("  Anisette data for it: %s." % "; ".join(servers))
            return said + [ADVICE_AFTER.get(name, OTHER_ADVICE)]
        return said + [ADVICE["ProofUnclear"] if self.unclear else ADVICE.get(last[2], OTHER_ADVICE)]


REAL = {"srp_login": gsa.srp_login, "second_factor": gsa.second_factor, "app_token": gsa.app_token, "GrandSlam": gsa.GrandSlam,
        "check": gsa.check, "advertised": anisette.advertised, "login_on": gsa.login_on, "call": portal.Portal.call,
        "_get_headers": anisette.Anisette._get_headers, "_provision": anisette.Anisette._provision,
        "websocket": http.websocket}
record = Attempts()


def alias(server):
    if PRIVATE is not None and server == PRIVATE.origin:
        return "private"
    return next((n for n, url in SERVERS.items() if url == server), "other")


def claim(gs):
    """Which client the attempt told Apple it is: a current Mac, or what the server advertised."""
    told = (getattr(gs, "info", None) or {}).get("client_info")
    return anisette.CURRENT_MAC if told == anisette.CURRENT_MAC_CLIENT_INFO else anisette.ADVERTISED


def outcome(e):
    return next((c.__name__ for c in type(e).__mro__ if c.__name__ in OUTCOMES), "Other")


def chain(e):
    seen = []
    while e is not None and all(e is not s for s in seen) and len(seen) < 8:
        seen.append(e)
        e = e.__cause__ or e.__context__
    return seen


def count(written, target):
    """The bytes counted for one request's target, or None when that can't be read: the count must be BariStore's own dict, its
    values whole numbers not below zero. A target not in it yet is 0."""
    if type(written) is not dict or not isinstance(target, str) or not target:
        return None
    if any(type(v) is not int or v < 0 for v in written.values()):
        return None
    return written.get(target, 0)


def network(e):
    """What kept a connection from being made or answered, in fixed words, or None: the name (DNS), TLS, time, the connection."""
    every = chain(e)
    for x in every:
        if isinstance(x, socket.gaierror) or isinstance(x, http.HttpError) and str(x).endswith(")") and " is not on the internet (" in str(x):
            return "the name wasn't found (DNS)"
        if isinstance(x, ssl.SSLCertVerificationError):
            return "TLS: the certificate wasn't trusted"
        if isinstance(x, ssl.SSLError):
            return "TLS failed"
    for x in every:
        if isinstance(x, (socket.timeout, TimeoutError)) or isinstance(x, http.HttpError) and x.timeout:
            return "no answer in time"
        if isinstance(x, http.HttpError) and str(x) in ("this address is not allowed", "this address may not see the sign-in"):
            return "an address Continuum doesn't allow"
    for x in every:
        if isinstance(x, (ConnectionError, HTTPException, http.HttpError, OSError)):
            return "the connection failed"
    return None


def headers_fault(e):
    """What one anisette server's answer for headers was, in fixed words: its HTTP status (only the number), no usable answer, or
    the network's part."""
    for x in chain(e):
        status = re.fullmatch(r"HTTP ([1-5][0-9][0-9])", str(x)) if isinstance(x, http.HttpError) else None
        if status:
            return "HTTP %s" % status.group(1)
    for x in chain(e):
        if isinstance(x, (ValueError, RecursionError)) or type(x) is RuntimeError and str(x).endswith(
                (": bad header response", ": incomplete headers")) or isinstance(x, http.HttpError) and str(x).startswith("the answer is not JSON"):
            return "an answer that couldn't be used"
    return network(e) or ("no answer" if any(isinstance(x, anisette.Unanswered) for x in chain(e)) else "an answer that couldn't be used")


def provisioning_fault(e):
    """Only fixed categories and typed HTTP status numbers, never the WebSocket reason phrase, URL, payload or Apple's words."""
    for x in chain(e):
        if isinstance(x, http.HttpError):
            status = re.match(r"^no WebSocket: HTTP/1\.[01] ([1-5][0-9][0-9])(?: |$)", str(x))
            if status:
                return "WebSocket HTTP %s" % status.group(1)
            if str(x) in ("the WebSocket closed", "the server closed the WebSocket before answering"):
                return "WebSocket closed"
        if isinstance(x, RuntimeError):
            status = re.match(r"^HTTP ([1-5][0-9][0-9]) from Apple(?:[.: ]|$)", str(x))
            if status:
                return "HTTP %s from Apple" % status.group(1)
    return headers_fault(e)


def beneath(e):
    """What a failure came from, in fixed words, or None: the anisette server, the connection, Apple's HTTP status (only its number),
    or one of BariStore's own checks of Apple's answer."""
    every = chain(e)
    for x in every:
        if isinstance(x, anisette.Unanswered):
            return "the anisette server didn't answer"
        if isinstance(x, anisette.Unusable):
            return "the anisette server couldn't be used"
        if isinstance(x, http.HttpError):
            if str(x) in ("this address is not allowed", "this address may not see the sign-in"):
                return "an address Continuum doesn't allow"
            return "no answer in time" if x.timeout else "the connection failed"
    for x in every:
        if not isinstance(x, (RuntimeError, gsa.LoginError)):
            continue
        text = str(x)
        status = re.match(r"HTTP ([1-5][0-9][0-9]) from Apple(?::|$)", text)
        if status:
            return "HTTP %s from Apple" % status.group(1)
        for how, said, words in BENEATH:
            if text == said if how == "is" else text.startswith(said):
                return words
    return None


# A readiness choice is memory-only, consumed once by the actual sign-in. No
# headers, identity blobs or credentials are printed or added to the gate record.
prepared = None


def identity_stamp(a):
    if not isinstance(a.keychain_id, bytes) or len(a.keychain_id) != 16 or not isinstance(a.adi_pb, bytes) or not a.adi_pb:
        return None
    return hashlib.sha256(a.keychain_id + a.adi_pb).digest(), a.serial


def prepare_sign_in(status):
    """Use pinned BariStore's exact claim/cache mapping and header parser.
    Only existing identities, only their original approved server, no
    provisioning, no Apple account request. Return fixed diagnostic lines."""
    global prepared
    prepared = None
    restrict()
    lines = ["Checking actual anisette headers before asking for credentials:"]
    client = Client(timeout=15, fresh=True)
    for name in CHOSEN:
        server = url(name)
        seen = set()
        status("Checking authentication data on " + name)
        try:
            adv = REAL["advertised"](client, server)
        except Exception as e:
            lines.append("  %s: client-info: %s" % (name, headers_fault(e)))
            continue
        for how in anisette.CLAIMS:
            try:
                a = anisette.Anisette.for_claim(server, adv, how)
                stamp = identity_stamp(a) if a is not None else None
                if stamp is None:
                    lines.append("  %s as %s: no usable cached identity" % (name, how))
                    continue
                if stamp in seen:
                    continue  # Both client claims can name the same cached identity.
                seen.add(stamp)
                body = {"identifier": base64.b64encode(a.keychain_id).decode(),
                        "adi_pb": base64.b64encode(a.adi_pb).decode()}
                reply = REAL["_get_headers"](a, client, server, body)
                if reply.get("result") != "Headers":
                    lines.append("  %s as %s: no usable headers (identity rejected or unavailable)" % (name, how))
                    continue
                # The pinned parser verifies the two required nonempty printable headers.
                prepared = (server, dict(adv), how, stamp)
                lines.append("  %s as %s: usable headers; selected for one sign-in" % (name, how))
                return lines, True
            except Exception as e:
                lines.append("  %s as %s: %s" % (name, how, headers_fault(e)))
    lines.append("No cached identity passed. No credentials were requested. New identity provisioning requires separate qualification.")
    return lines, False


def open_cached_route(route):
    """Only public discovery and the exact cached identity. No Apple account data."""
    server, adv, how, stamp = route
    if server not in ANISETTE:
        raise Stop("The selected authentication route changed. Nothing was signed in.")
    anisette.policy = lambda: (server, False)
    gs = gsa.GrandSlam(server, adv, how)
    if identity_stamp(gs.anisette) != stamp:
        raise Stop("The cached authentication identity changed. Nothing was signed in.")

    def no_identity_change(*a, **k):
        raise anisette.IdentityLost("The prepared identity is no longer usable.", True)

    gs.anisette.forget = gs.anisette._provision = no_identity_change
    return gs


def alternate_cached_route(original):
    """At most one other approved origin, with its own existing identity only."""
    for server in ANISETTE:
        if server == original:
            continue
        try:
            adv = REAL["advertised"](Client(timeout=15, fresh=True), server)
        except Exception as e:
            record.route_checks.append((alias(server), headers_fault(e)))
            return None
        for how in anisette.CLAIMS:
            a = anisette.Anisette.for_claim(server, adv, how)
            stamp = identity_stamp(a) if a is not None else None
            if stamp is not None:
                return server, dict(adv), how, stamp
        record.route_checks.append((alias(server), "no usable cached identity"))
    return None


def first_headers(gs, server):
    """Obtain the initial SRP headers just in time, before login_on is entered.
    Never reuse the earlier readiness response. Return False only for a
    transient HTTP outage, not identity refusal or any Apple response."""
    record.phase = "anisette"
    try:
        h = gs.headers()
    except (anisette.Unanswered, anisette.Unusable) as e:
        reason = headers_fault(e)
        record.route_checks.append((alias(server), reason))
        if reason in ("HTTP 502", "HTTP 503", "HTTP 504"):
            return False
        raise
    if not isinstance(h, anisette.Headers):
        record.route_checks.append((alias(server), "an answer that couldn't be used"))
        raise Stop("Authentication data was not usable.")
    record.route_checks.append((alias(server), "fresh headers obtained"))
    taken = time.monotonic()
    real = gs.headers
    def once():
        nonlocal h
        if h is None:
            return real()
        first, h = h, None
        if time.monotonic() - taken > 5:
            raise Stop("The initial authentication data became stale.")
        # A single transfer to the first SRP step. Later requests always fetch fresh.
        record.part = "headers"
        return first
    gs.headers = once
    return True


def keep_headers_available(gs, route, status):
    """For the active login only, wait for its original header service.
    No Apple requests, proof repeats, new identities, cross-origin fallback,
    resync replay, or retry of a 429/refusal. The pinned parser still owns
    every header response. Two extra calls across the entire session."""
    server, _, _, stamp = route
    a = gs.anisette
    real = a._get_headers
    delays = iter((5, 10))

    def fetch(client, origin, body):
        while True:
            try:
                return real(client, origin, body)
            except RuntimeError as e:
                if record.phase not in ("password", "code", "token", "teams") or origin != server or \
                        identity_stamp(a) != stamp or anisette.routes(server) != [server] or \
                        not isinstance(body, dict) or set(body) != {"identifier", "adi_pb"} or \
                        body != {"identifier": base64.b64encode(a.keychain_id).decode(),
                                 "adi_pb": base64.b64encode(a.adi_pb).decode()} or \
                        headers_fault(e) not in ("HTTP 502", "HTTP 503", "HTTP 504"):
                    raise
                delay = next(delays, None)
                if delay is None:
                    raise
                status("Authentication server is busy. Waiting for fresh data; not signing in again.")
                for _ in range(delay):
                    admit()
                    time.sleep(1)
                admit()
                # Recheck the binding after waiting; never send a different
                # cached identity or a new request after cancellation.
                if identity_stamp(a) != stamp or anisette.routes(server) != [server]:
                    raise Stop("The active authentication route changed.")
    a._get_headers = fetch


def authenticate(email, password, ask, status):
    """Select a fresh-header route before any account request. Once login_on
    starts, never change the route or repeat the sign-in automatically."""
    global prepared
    route, prepared = prepared, None
    if route is None:
        raise Stop("No authentication route was qualified. Nothing was signed in.")
    gs = open_cached_route(route)
    status("Getting fresh authentication data")
    if not first_headers(gs, route[0]):
        other = alternate_cached_route(route[0])
        if other is None:
            record.pre_account_unavailable = True
            raise PreAccountUnavailable("No alternate cached authentication route is ready.")
        route = other
        gs = open_cached_route(route)
        if not first_headers(gs, route[0]):
            record.pre_account_unavailable = True
            raise PreAccountUnavailable("Authentication data is unavailable on both approved servers.")
    server, adv, how, stamp = route
    keep_headers_available(gs, route, status)
    status("Signing in to Apple")
    account = gsa.login_on(gs, email.strip().lower(), password, ask)
    gs.route = (server, how, adv)
    return gs, account


def sign_in(email, password, ask, status):
    """`ask(message, ways)`: the code, or one of the other ways to get one."""
    check_live()
    restrict()
    gs, account = authenticate(email, password, lambda p: ask(*question(p)), status)
    return Account(portal.Portal(gs, account))


# Apple's question for the code, in this program's own words. gsa.second_factor puts Apple's reason for not sending a code into
# its question, and Apple's label of each trusted number into its options: of these only a masked number passes.
MASKED = re.compile(r"[+(]?[0-9 ()+\-•*·]{2,30}")
SENT = (("Enter the code Apple sent to your Apple devices.", None),
        ("Apple is calling ", "Apple is calling %s: enter the code it reads out."),
        ("Enter the code Apple texted to ", "Enter the code Apple texted to %s."))
HINTS = (("Apple did not send it that way", "Apple didn't send the code that way: choose another."),
         ("That code was wrong.", "That code was wrong. Try again."),
         ("The code has 6 digits.", "The code has 6 digits."))
WAY = re.compile(r"(text|call):[0-9]{1,4}|devices|again")


def number(label):
    """A trusted number as Apple shows it, masked (+1 (•••) •••-••12), else "your trusted number"."""
    label = label.strip() if isinstance(label, str) else ""
    return label if MASKED.fullmatch(label) and any(c in label for c in "•*·") else "your trusted number"


def question(p):
    """(message, options) for the page, from gsa's CodePrompt: fixed sentences, masked numbers, the ways gsa knows."""
    text = p.message if isinstance(p.message, str) else ""
    hint = next((own for start, own in HINTS if text.startswith(start)), None)
    sent = "Enter the code Apple sent you."
    for start, own in SENT:
        at = text.rfind(start)         # The last: Apple's reason, before it, could hold these words.
        if at >= 0:
            if own is None:
                sent = start
            else:
                end = text.rfind(":" if "calling" in start else ".")
                sent = own % number(text[at + len(start):end] if end > at else "")
            break
    options = []
    for value, label in p.options:
        if not (isinstance(value, str) and WAY.fullmatch(value)):
            continue
        if value == "devices":
            options.append((value, "Send it to my Apple devices"))
        elif value == "again":
            options.append((value, "Send the code again"))
        else:
            verb = "Text" if value.startswith("text") else "Call"
            options.append((value, "%s %s" % (verb, number(str(label)[len(verb) + 1:]))))
    return ("%s %s" % (hint, sent) if hint else sent), options


def certificate(content, spki_key):
    """What the plan compares, from the certificate itself."""
    info = der.cert_info(content)
    number = der.children(der.children(der.read(content)[0].content)[0].content)
    serial = next(t for t in number if t.tag == 0x02).content
    return {"serial": serial.hex().upper().lstrip("0"), "fingerprint": hashlib.sha256(content).hexdigest(), "from": info.not_before,
            "until": info.not_after, "has_key": portal.spki_matches(info.spki, crypto.rsa_public_pkcs1(spki_key)), "der": content}


class Account:
    def __init__(self, service):
        self.service = service

    def change(self, endpoint, team, body):
        """Asks for one change, once. NotSent only if this connection wrote nothing of it: which error it was, or a
        refusal, proves nothing."""
        client = self.service.gs.http
        before = client.written.get(endpoint, 0) if type(client) is Client and client.fresh else None
        try:
            return self.service.call(endpoint, team.id, body)
        except Exception as e:
            if before is not None and client.written.get(endpoint, 0) == before:
                raise ledger.NotSent("Apple couldn't be reached. Nothing was asked for.") from e
            raise

    def team(self, choose):
        teams = self.service.teams()
        if not teams:
            raise Stop("This Apple ID can't sign apps yet. Open developer.apple.com once and accept the terms.")
        return teams[0] if len(teams) == 1 else choose(teams)

    def app_ids(self, team):
        """(a Portal, the App IDs by identifier in lower case)"""
        taken = files.now()         # Before the list was asked for.
        listed = self.service.app_ids(team.id)
        remaining = max(0, portal.FREE_APP_IDS - len(listed)) if team.free else 1 << 30
        return ledger.Portal(team.id, taken, [a.identifier for a in listed], remaining), {a.identifier.lower(): a for a in listed}

    # BariStore's add_app_id and ensure_device send the same requests, but by themselves: run_installer_tests.py refuses them, so
    # every change goes through change() and the journal or ledger, once.
    def ask_app_id(self, team, identifier):
        """The App ID Apple says it made, read as BariStore's Portal.add_app_id reads it, or None when its answer doesn't say so
        for sure. Only this is proof that this attempt made it: one that is listed later may have come from anywhere."""
        r = self.change("addAppId", team, {"identifier": identifier, "name": portal.clean_name("Continuum " + identifier.rsplit(".", 1)[-1])})
        try:
            made = portal.to_app_id(r["appId"]) if isinstance(r, dict) and isinstance(r.get("appId"), dict) else None
        except (portal.PortalError, KeyError, TypeError, ValueError):
            made = None
        return made if made is not None and made.id and made.identifier == identifier else None

    def certificates(self, team):
        """{fingerprint: name} of those that still work, whoever has their key."""
        out = {}
        for c in self.service.certificates(team.id):
            content = portal._content(c)
            info = der.cert_info(content) if content else None
            if info and info.not_after > files.now():
                out[hashlib.sha256(content).hexdigest()] = der.name_value(info.subject, "2.5.4.3")
        return out

    # The signing key never leaves this device, except inside Continuum itself.

    def own_certificate(self, team):
        """The one in the account that belongs to the key kept here, or None."""
        key = portal.load_key()
        if key is None:
            return None
        for c in self.service.certificates(team.id):
            content = portal._content(c)
            if content:
                found = certificate(content, key)
                if found["has_key"] and found["until"] > files.now():
                    return dict(found, key=key, machine=portal._s(c, "machineId"), team=team.id)
        return None

    def certificate(self, team, journal):
        """That one, or a new one. The user agreed to it before."""
        key = portal.load_or_create_key()
        name = "certificate:" + hashlib.sha256(crypto.rsa_public_pkcs1(key)).hexdigest()

        def ask():
            self.change(CERTIFICATE_REQUEST, team, {
                "csrContent": portal.build_csr(key), "machineName": portal.MACHINE_NAME, "machineId": state_machine()})
        try:
            return journal.once(name, lambda: self.own_certificate(team), ask)
        except portal.PortalError as e:
            if e.code == portal.CERTS_FULL:
                raise Stop("Your Apple ID has no room for another certificate. This program never deletes one, because apps "
                           "signed with it would stop opening.") from e
            raise

    def device(self, team, udid, name, journal):
        """Registers this iPhone, once, if the team doesn't have it. journal.once reads the team's list right before (another
        device or tool may have registered it meanwhile), and after an unclear answer reads it again instead of asking again."""
        journal.once("device:" + hashlib.sha256(udid.encode()).hexdigest(), lambda: self.has_device(team, udid) or None,
                     lambda: self.change("addDevice", team, {"deviceNumber": udid, "name": name}))

    def group(self, team, identifier, journal):
        return journal.once("group:" + identifier, lambda: self.known_group(team, identifier), lambda: self.change(
            "addApplicationGroup", team, {"identifier": identifier, "name": "Continuum"}))

    def known_group(self, team, identifier):
        return self.listed_groups(team).get(identifier)

    def listed_groups(self, team):
        """{identifier: the portal's id} of the team's app groups. Only reads (BariStore's group_ids would make missing ones).
        Stops if a name or an id is there twice, or one is missing: then which is which can't be told."""
        pairs = [(portal._s(g, "identifier"), portal._s(g, "applicationGroup")) for g in portal._list(self.service.call(
            "listApplicationGroups", team.id), "applicationGroupList")]
        names, ids = [n for n, _ in pairs], [i for _, i in pairs]
        if not all(names) or not all(ids) or len(set(names)) != len(names) or len(set(ids)) != len(ids):
            raise Stop("Apple's list of app groups can't be read for sure. Nothing was changed. Send this message.")
        return dict(pairs)

    def has_device(self, team, udid):
        return has([portal._s(d, "deviceNumber") for d in portal._list(self.service.call("listDevices", team.id), "devices")], udid)

    def app_id(self, team, app):
        """The App ID as Apple lists it now, or None."""
        return next((a for a in self.service.app_ids(team.id) if a.id == app.id and a.identifier.lower() == app.identifier.lower()), None)

    def profile(self, team, app, group, group_id=None, journal=None, made_here=False):
        """The profile of an App ID that may use the group. With `group_id` and `journal` the group may be given to it, only to
        an App ID this attempt made (`made_here`: Apple's own answer to this attempt's addAppId, Setup.made): Apple gives an App ID the groups it is sent in place of
        those it has, and what an App ID has can't be read for sure, a profile may be out of date. Each of the two requests is
        asked once (journal.once), in the order BariStore's assign_groups sends them, and looked for again after an unclear
        answer instead of being sent again."""
        found = self.checked_profile(team, app)
        if group in found["groups"] or group_id is None:
            return found
        if not made_here:
            raise Stop("This App ID doesn't have the storage Continuum needs, and the app groups it has can't be read for sure. "
                       "Nothing was changed.")
        if found["groups"]:
            raise Stop("A new App ID has app groups already. Nothing was changed. Send this message.")
        if self.listed_groups(team).get(group) != group_id:
            raise Stop("Apple's app group isn't the one that was made. Nothing was changed. Send this message.")
        journal.once("features:" + app.id, lambda: True if (self.app_id(team, app) or app).features.get(APP_GROUPS) is True else None,
                     lambda: self.change("updateAppId", team, {APP_GROUPS: True, "appIdId": app.id}))
        journal.once("groups:" + app.id, lambda: (lambda now: now if group in now["groups"] else None)(self.checked_profile(team, app)),
                     lambda: self.change("assignApplicationGroupToAppId", team, {"appIdId": app.id, "applicationGroups": [group_id]}))
        found = self.checked_profile(team, app)
        if found["groups"] != [group]:
            raise Stop("Apple's answer has other app groups than the one asked for. Nothing else is asked. Send this message.")
        return found

    def checked_profile(self, team, app):
        found = read_profile(self.service.profile(team.id, app))
        if found["team"] != team.id or found["identifier"].lower() != app.identifier.lower() or not isinstance(found["groups"], list) or \
                not all(isinstance(g, str) for g in found["groups"]):
            raise Stop("Apple's permission is for another team or app. Nothing was changed. Send this message.")
        return found

    def import_certificate(self, team, p12_data, password):
        """A certificate the team still lists, from a .p12 exported where it was made, becomes the one Continuum signs with. Only
        reads at Apple. BariStore's open_p12 reads the file, and the checks are Portal.adopt's (the key is the certificate's, the
        team lists exactly this certificate), with more: Apple's own chain, valid now, listed once, with a machine id. Portal.adopt
        itself writes over a key that is there, so the key is published by files.publish: never over anything, also not over a
        damaged file or a link. Nothing is written until every check passed. The caller holds Setup's lock (Setup.import_certificate)."""
        check_live()
        path = state.mine("signing-key.der")
        if os.path.lexists(path):
            raise Stop("Continuum has a signing key here already. It is never replaced. Nothing was changed.")
        if not p12.is_p12(p12_data):
            raise Stop("That isn't a certificate file (.p12). Nothing was changed.")
        try:
            der_bytes, key = p12.open_p12(p12_data, password)
            info = der.cert_info(der_bytes)
        except (p12.P12Error, ValueError) as e:
            raise Stop("The certificate file couldn't be opened (%s). Nothing was changed." % type(e).__name__) from None
        if not portal.spki_matches(info.spki, crypto.rsa_public_pkcs1(key)):
            raise Stop("The key in the file doesn't belong to its certificate. Nothing was changed.")
        if not info.not_before <= files.now() < info.not_after:
            raise Stop("That certificate isn't valid now. Nothing was changed.")
        from . import package
        package.chain(info)                         # Signed by Apple, as one Continuum can be signed with.
        try:
            listed = [c for c in self.service.certificates(team.id) if portal._content(c) == der_bytes]
        except portal.PortalError as e:
            raise Stop("Apple's list of certificates couldn't be read (%s). Nothing was changed." % type(e).__name__) from None
        if len(listed) != 1 or not portal._s(listed[0], "machineId"):
            raise Stop("This Apple ID doesn't list that certificate as one that can be used. Nothing was changed.")
        os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
        try:
            files.publish(path, crypto.rsa_to_der(key))
        except FileExistsError:
            raise Stop("A signing key appeared here meanwhile. It is never replaced. Nothing was changed.") from None


def has(devices, udid):
    plain = lambda u: str(u).replace("-", "").lower()
    return plain(udid) in map(plain, devices)


def state_machine():
    """A name for this installation, the same at every try."""
    import uuid
    known = state.read_text("machine").strip()
    if not known:
        known = str(uuid.uuid4()).upper()
        state.write_private(state.path("machine"), known)
    return known


def read_profile(data):
    p = bundle.profile_plist(data)
    entitlements = p.get("Entitlements") if isinstance(p.get("Entitlements"), dict) else {}
    team = (p.get("TeamIdentifier") or [""])[0]
    name = entitlements.get("application-identifier") or ""
    return {"team": team, "identifier": name[len(team) + 1:] if team and name.startswith(team + ".") else "",
            "certificates": {hashlib.sha256(bytes(c)).hexdigest(): der.name_value(der.cert_info(bytes(c)).subject, "2.5.4.3")
                             for c in p.get("DeveloperCertificates") or []}, "digest": hashlib.sha256(data).hexdigest(),
            "devices": p.get("ProvisionedDevices") or [], "until": der.unix(p.get("ExpirationDate")) or 0,
            "groups": entitlements.get(GROUPS) or [], "entitlements": entitlements, "data": data}

"""The Apple account, through BariStore's sign-in and developer services.

Nothing is revoked, and nothing is made without the plan the user agreed to."""

import hashlib
import re
import urllib.parse

from baristore import crypto, der, http, state
from baristore.apple import anisette, gsa, portal
from baristore.sign import bundle

from . import Stop, admit, check_live, files, ledger

# They see that someone signs in, but no name or password. Changed only with a new version of this program.
ANISETTE = ("https://ani.sidestore.io", "https://ani.sidestore.app")
GROUPS = "com.apple.security.application-groups"


class Client(http.Client):
    """Apple's tokens go to Apple only: no redirects, no other hosts, no plain http.
    Counts the requests of which at least one byte may have left, right before it does."""

    def __init__(self, *args, **more):
        super().__init__(*args, **more)
        self.written = {}

    def _connect(self, scheme, host, port, proxy, timeout):
        c = super()._connect(scheme, host, port, proxy, timeout)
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
        return super().request(method, url, headers=headers, body=body, json=json, timeout=timeout, redirects=0)


_dial = http.dial


def _admitted_dial(*a, **more):
    admit()
    return _dial(*a, **more)


def _no_log(text):
    """BariStore's sign-in and developer-service lines aren't kept: they carry Apple's and the servers' own words."""


def restrict():
    """Takes away what BariStore may change by itself: its list of servers comes from the web at every sign-in. And what it would
    say or do by itself: no log of the sign-in, and no connection the gates (continuum_setup.GATES) don't admit."""
    http.dial = _admitted_dial
    gsa.log = anisette.log = portal.log = _no_log
    anisette.SERVERS = list(ANISETTE)
    anisette.refresh = lambda failed=False: None
    anisette.servers = lambda: list(ANISETTE)
    anisette.policy = lambda: (None, True)
    gsa.http_client = lambda: Client(timeout=60, fresh=True)
    gsa.IDENTITIES = 5              # New identities to try at a sign-in, instead of 20.
    http.DNS_SERVERS = ()           # No one else is asked where Apple is.
    portal.MACHINE_NAME = "Continuum"


def sign_in(email, password, ask, status):
    """`ask(message, ways)`: the code, or one of the other ways to get one."""
    check_live()
    restrict()
    gs, account = gsa.login(email, password, lambda p: ask(*question(p)), status)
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

    def ask_app_id(self, team, identifier):
        self.change("addAppId", team, {"identifier": identifier, "name": portal.clean_name("Continuum " + identifier.rsplit(".", 1)[-1])})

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
            self.change("submitDevelopmentCSR", team, {
                "csrContent": portal.build_csr(key), "machineName": portal.MACHINE_NAME, "machineId": state_machine()})
        try:
            return journal.once(name, lambda: self.own_certificate(team), ask)
        except portal.PortalError as e:
            if e.code == portal.CERTS_FULL:
                raise Stop("Your Apple ID has no room for another certificate. This program never deletes one, because apps "
                           "signed with it would stop opening.") from e
            raise

    def device(self, team, udid, name, journal):
        journal.once("device:" + hashlib.sha256(udid.encode()).hexdigest(), lambda: self.has_device(team, udid) or None,
                     lambda: self.change("addDevice", team, {"deviceNumber": udid, "name": name}))

    def group(self, team, identifier, journal):
        return journal.once("group:" + identifier, lambda: self.known_group(team, identifier), lambda: self.change(
            "addApplicationGroup", team, {"identifier": identifier, "name": "Continuum"}))

    def known_group(self, team, identifier):
        return next((portal._s(g, "applicationGroup") for g in portal._list(self.service.call(
            "listApplicationGroups", team.id), "applicationGroupList") if portal._s(g, "identifier") == identifier), None) or None

    def has_device(self, team, udid):
        return has([portal._s(d, "deviceNumber") for d in portal._list(self.service.call("listDevices", team.id), "devices")], udid)

    def profile(self, team, app, group, group_id=None):
        """The profile of an App ID that may use the group. With `group_id` that may be changed: twice changes nothing more."""
        found = read_profile(self.service.profile(team.id, app))
        if group not in found["groups"] and group_id is not None:
            if not self.service.assign_group(team.id, app, group_id):
                raise Stop("Apple didn't allow the shared storage that Continuum needs.")
            found = read_profile(self.service.profile(team.id, app))
        return found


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

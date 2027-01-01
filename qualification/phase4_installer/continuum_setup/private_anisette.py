"""python3 -m continuum_setup.private_anisette import [FILE] | check [--anisette=NAME]

The owner's own anisette server, on the home network, in place of SideStore's: one origin the owner wrote down, its own
certificate authority, and this iPhone's own certificate (mutual TLS). It is switched off by its own switch,
PRIVATE_ANISETTE, and nothing else opens it. A sign-in uses it only when asked by name (--anisette=private), alone: never
with SideStore's servers, and no fallback either way.

`check` signs in to nothing and asks for no Apple ID. If Setup has no identity from that server yet, it makes one: Apple's
lookup, then the start and finish of machine provisioning, through the server's provisioning WebSocket. Then it asks the
server for headers ten times. Every request is counted against a fixed list before it is sent. It prints fixed words and
numbers only: no header, identifier or answer.

`import` takes the one setup file the Mac made (qualification/private_anisette_mac.py; by default
Documents/private-anisette-setup.json), checks all of it, puts its four parts in Setup's folder, deletes the file (it holds
this iPhone's key), and runs `check`. Anything wrong in it changes nothing.

In Setup's folder (Documents/.continuum-setup):
  private-anisette.json         {"origin": "https://<private IPv4>:<port>", "ca_sha256": "<64 hex digits>"}
  private-anisette-ca.pem       the server's certificate authority; its SHA-256 must be ca_sha256
  private-anisette-device.pem   this iPhone's client certificate
  private-anisette-device.key   its private key, which stays here"""

import base64
import hashlib
import ipaddress
import json
import os
import re
import shutil
import ssl
import sys
import tempfile
import time
import urllib.parse

from . import Stop, files

NAME = "private"
CONFIG, CA, CERT, KEY = ("private-anisette.json", "private-anisette-ca.pem", "private-anisette-device.pem",
                         "private-anisette-device.key")
NETWORKS = tuple(ipaddress.ip_network(n) for n in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"))   # RFC 1918
BUNDLE = "private-anisette-setup.json"
PARTS = {"schema", "origin", "ca_sha256", "ca", "device", "device_key"}
HEADERS = 10
# Where machine provisioning is, as Apple's lookup names it today. Anything else isn't asked.
START = "https://gsa.apple.com/grandslam/MidService/startMachineProvisioning"
FINISH = "https://gsa.apple.com/grandslam/MidService/finishMachineProvisioning"


class Origin:
    """The one private origin: where it is, and the TLS context for it alone."""

    def __init__(self, origin, host, port, context):
        self.origin, self.host, self.port, self.context = origin, host, port, context
        self.websocket = "wss://%s:%d/v3/provisioning_session" % (host, port)


def bad(what):
    return Stop("private-anisette.json: %s. Nothing was asked." % what)


def parse_origin(text):
    """(origin, host, port) for exactly https://<RFC 1918 IPv4>:<port>, written one way only. No name, so no DNS."""
    if not isinstance(text, str) or not text.isascii() or not text.isprintable():
        raise bad("the origin isn't https://<private IPv4>:<port>")
    u = urllib.parse.urlsplit(text)
    try:
        ip = ipaddress.IPv4Address(u.hostname or "")
        port = u.port
    except ValueError:
        raise bad("the origin isn't https://<private IPv4>:<port>") from None
    if u.scheme != "https" or u.username is not None or u.password is not None or u.path or u.query or u.fragment or \
            port is None or not 1 <= port <= 65535 or not any(ip in n for n in NETWORKS) or text != "https://%s:%d" % (ip, port):
        raise bad("the origin isn't https://<private IPv4>:<port>")
    return text, str(ip), port


def load(folder):
    """The owner's private origin, or Stop. The CA is checked by its SHA-256, then trusted for that origin only."""
    data = files.read(os.path.join(folder, CONFIG))
    if data is None:
        raise Stop("There is no %s in Setup's folder. Nothing was asked." % CONFIG)
    try:
        d = json.loads(data)
    except ValueError:
        raise bad("it isn't JSON") from None
    if not isinstance(d, dict) or set(d) != {"origin", "ca_sha256"}:
        raise bad("it has exactly two entries, origin and ca_sha256")
    origin, host, port = parse_origin(d["origin"])
    if not isinstance(d["ca_sha256"], str) or not re.fullmatch(r"[0-9a-f]{64}", d["ca_sha256"]):
        raise bad("ca_sha256 is 64 lowercase hex digits")
    ca = files.read(os.path.join(folder, CA))
    if ca is None or hashlib.sha256(ca).hexdigest() != d["ca_sha256"]:
        raise Stop("The private server's certificate authority isn't the one written down. Nothing was asked.")
    cert, key = os.path.join(folder, CERT), os.path.join(folder, KEY)
    if not (os.path.isfile(cert) and os.path.isfile(key)):
        raise Stop("This iPhone's certificate for the private server isn't in Setup's folder. Nothing was asked.")
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)          # Verifies the server and its address. No system roots.
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    try:
        context.load_verify_locations(cadata=ca.decode("ascii"))    # The bytes just checked, not the file again.
        context.load_cert_chain(cert, key)
    except (ssl.SSLError, UnicodeDecodeError, ValueError, OSError):
        raise Stop("The private server's certificates can't be used. Nothing was asked.") from None
    return Origin(origin, host, port, context)


def take(path, folder):
    """The Mac's setup file into Setup's folder, all checked first (load), then the file deleted. Stop changes nothing."""
    data = files.read(path)
    if data is None:
        raise Stop("There is no %s here. AirDrop it from the Mac to a-Shell first. Nothing was changed." % os.path.basename(path))
    try:
        d = json.loads(data)
    except ValueError:
        d = None
    if not isinstance(d, dict) or set(d) != PARTS or d["schema"] != 1 or not all(isinstance(d[k], str) for k in PARTS - {"schema"}):
        raise Stop("That isn't a setup file from the Mac. Nothing was changed.")
    staging = tempfile.mkdtemp(prefix=".private-anisette-", dir=folder)
    try:
        parts = {CONFIG: json.dumps({"origin": d["origin"], "ca_sha256": d["ca_sha256"]}).encode(), CA: d["ca"].encode(),
                 CERT: d["device"].encode(), KEY: d["device_key"].encode()}
        for name, part in parts.items():
            files.write(os.path.join(staging, name), part)
        load(staging)                                   # The whole of it, before anything in Setup's folder changes.
        for name in parts:
            os.replace(os.path.join(staging, name), os.path.join(folder, name))
    finally:
        shutil.rmtree(staging, ignore_errors=True)
    os.remove(path)                                     # This iPhone's key is now only in Setup's folder.


def check(say, status=lambda text: None, name=NAME):
    """Make, if there is none, and test one identity with the private server, or with one of apple.SERVERS by `name`, alone:
    the identity a sign-in through it then uses. Nothing is signed in."""
    from baristore import http
    from baristore.apple import anisette, gsa

    from . import apple
    if name != NAME and name not in apple.SERVERS:
        raise Stop(__doc__.split("\n")[0])
    apple.choose_servers(name)
    apple.restrict()
    origin = apple.url(name)
    what = "The private server" if name == NAME else "The anisette server %s" % name
    budget = {("GET", origin + "/v3/client_info"): 1, ("POST", origin + "/v3/get_headers"): HEADERS}
    sockets = [apple.PRIVATE.websocket if name == NAME else "wss://" + origin.removeprefix("https://") + "/v3/provisioning_session"]
    request, websocket = apple.Client.request, http.websocket

    def counted(self, method, url, *a, **more):
        key = (method, url)
        if budget.get(key, 0) <= 0:
            raise http.HttpError("this request isn't part of the check")
        budget[key] -= 1
        return request(self, method, url, *a, **more)

    def one_socket(url, *a, **more):
        if url not in sockets:
            raise http.HttpError("this WebSocket isn't part of the check")
        sockets.remove(url)
        return websocket(url, *a, **more)

    apple.Client.request, http.websocket = counted, one_socket
    try:
        client = apple.Client(timeout=15, fresh=True)
        status("Asking %s what it is" % ("the private anisette server" if name == NAME else "the anisette server " + name))
        try:
            adv = anisette.advertised(client, origin)
        except Exception as e:
            raise Stop("%s: %s. Nothing was signed in." % (what, apple.headers_fault(e))) from None
        say("Private anisette server: answered" if name == NAME else "Anisette server %s: answered" % name)
        a = anisette.Anisette.for_claim(origin, adv, anisette.ADVERTISED)
        if a is None:
            raise Stop("%s can't make an identity Apple accepts. Nothing was signed in." % what)
        if apple.identity_stamp(a) is None:
            budget.update({("GET", gsa.URL_BAG): 1, ("POST", START): 1, ("POST", FINISH): 1})
            status("Making an identity with %s (no Apple ID)" % ("the private server" if name == NAME else name))
            try:
                gs = gsa.GrandSlam(origin, adv, anisette.ADVERTISED)
                gs.anisette._provision(gs)
            except Exception as e:
                raise Stop("Making an identity: %s. Nothing was signed in." % apple.provisioning_fault(e)) from None
            a = gs.anisette
            if apple.identity_stamp(a) is None:
                raise Stop("Making an identity didn't finish. Nothing was signed in.")
            say("Identity: made now, kept in Setup's folder")
        else:
            say("Identity: already in Setup's folder")
        body = {"identifier": base64.b64encode(a.keychain_id).decode(), "adi_pb": base64.b64encode(a.adi_pb).decode()}
        machine, slowest = None, 0.0
        for n in range(1, HEADERS + 1):
            status("Asking for headers (%d of %d)" % (n, HEADERS))
            start = time.monotonic()
            try:
                reply = a._get_headers(client, origin, body)       # BariStore's own check of the two headers.
            except Exception as e:
                raise Stop("Headers %d of %d: %s. Nothing was signed in." % (n, HEADERS, apple.headers_fault(e))) from None
            if reply.get("result") != "Headers":
                raise Stop("Headers %d of %d: the server gave none. Nothing was signed in." % (n, HEADERS))
            mine = hashlib.sha256(reply["X-Apple-I-MD-M"].encode()).digest()   # Compared, never shown.
            if machine is not None and mine != machine:
                raise Stop("Headers %d of %d: the identity changed. Nothing was signed in." % (n, HEADERS))
            machine, slowest = mine, max(slowest, time.monotonic() - start)
            if n < HEADERS:
                time.sleep(1)
        say("Headers: %d of %d valid, the same identity each time, slowest %.2f s" % (HEADERS, HEADERS, slowest))
        say("Nothing was signed in. No Apple ID was asked for.")
        return True
    finally:
        apple.Client.request, http.websocket = request, websocket


def main(arguments=None):
    from . import PRIVATE_ANISETTE, __main__ as program
    words = sys.argv[1:] if arguments is None else arguments
    if not PRIVATE_ANISETTE:
        raise Stop("This is a test build. It can't use a private anisette server yet.")
    server = NAME
    if len(words) == 2 and words[0] == "check" and words[1].startswith("--anisette="):
        server = words[1].split("=", 1)[1]
        words = words[:1]
        from . import apple
        if server == NAME or server not in apple.SERVERS:
            raise Stop(__doc__.split("\n")[0])
    if words != ["check"] and not (words[:1] == ["import"] and len(words) <= 2):
        raise Stop(__doc__.split("\n")[0])
    os.umask(0o077)
    home = program.folder()
    os.makedirs(home, mode=0o700, exist_ok=True)
    os.environ["BARISTORE_HOME"] = os.path.join(home, "tools")      # Setup's own, as the sign-in uses.
    if words[0] == "import":
        path = words[1] if len(words) == 2 else os.path.join(os.path.dirname(home), BUNDLE)
        take(os.path.expanduser(path), home)
        program.say("The private server's setup is in Setup's folder; the file from the Mac is deleted.")
    return check(program.say, program.status, server)


if __name__ == "__main__":
    try:
        main()
    except (Stop, KeyboardInterrupt, EOFError) as e:
        sys.exit(str(e) or "Stopped. Nothing is repeated by itself.")
    except Exception as e:
        sys.exit("Something went wrong (%s). Nothing is repeated by itself. Send this line." % type(e).__name__)

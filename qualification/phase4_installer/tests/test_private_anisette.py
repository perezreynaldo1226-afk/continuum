"""The owner's own anisette server (private_anisette.py), offline. Its switch; the written-down origin and CA; the CA and this
iPhone's certificate used for that origin only, in real TLS handshakes on this computer; and `check` through BariStore's own
provisioning and header code, with only the network beneath it pretended. Nothing reaches a server or Apple."""

import base64
import datetime
import hashlib
import ipaddress
import json
import os
import plistlib
import socket
import ssl
import tempfile
import threading
import unittest
from unittest import mock

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.x509.oid import NameOID

from baristore import http
from baristore.apple import anisette, gsa

import continuum_setup
from continuum_setup import Stop, __main__ as program, apple, private_anisette as pa

ORIGIN, HOST, PORT = "https://10.0.0.5:8443", "10.0.0.5", 8443
WINDOWS = {"client_info": "<PC> <Windows;6.2(0,0);9200> <com.apple.AuthKit/1 (com.apple.iCloud/7.21)>", "user_agent": "iCloud.exe"}
MACHINE = "MACHINE-HEADER-NEVER-SHOWN"


def key():
    return ec.generate_private_key(ec.SECP256R1())


def certificate(name, public, issuer=None, signer=None, ca=False, ips=()):
    now = datetime.datetime.now(datetime.timezone.utc)
    subject = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, name)])
    b = (x509.CertificateBuilder().subject_name(subject).issuer_name(issuer or subject).public_key(public)
         .serial_number(x509.random_serial_number()).not_valid_before(now - datetime.timedelta(minutes=5))
         .not_valid_after(now + datetime.timedelta(days=2))
         .add_extension(x509.BasicConstraints(ca=ca, path_length=None), critical=True))
    if ips:
        b = b.add_extension(x509.SubjectAlternativeName([x509.IPAddress(ipaddress.ip_address(i)) for i in ips]), critical=False)
    return b.sign(signer, hashes.SHA256())


def pem(c):
    return c.public_bytes(serialization.Encoding.PEM)


def private_pem(k):
    return k.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption())


class Authority:
    """A throwaway CA, a server certificate for 127.0.0.1 and 10.0.0.5, and a device certificate."""

    def __init__(self, name):
        self.key = key()
        self.cert = certificate(name, self.key.public_key(), signer=self.key, ca=True)
        self.server_key = key()
        self.server = certificate("server", self.server_key.public_key(), self.cert.subject, self.key, ips=("127.0.0.1", HOST))
        self.device_key = key()
        self.device = certificate("this iPhone", self.device_key.public_key(), self.cert.subject, self.key)


AUTHORITY, OTHER = Authority("owner's CA"), Authority("someone else's CA")


def setup_folder(folder, authority=AUTHORITY, origin=ORIGIN, device=True, **changes):
    ca = pem(authority.cert)
    config = {"origin": origin, "ca_sha256": hashlib.sha256(ca).hexdigest(), **changes}
    for name, data in ((pa.CONFIG, json.dumps(config).encode()), (pa.CA, ca)):
        with open(os.path.join(folder, name), "wb") as f:
            f.write(data)
    if device:
        with open(os.path.join(folder, pa.CERT), "wb") as f:
            f.write(pem(authority.device))
        with open(os.path.join(folder, pa.KEY), "wb") as f:
            f.write(private_pem(authority.device_key))


class Case(unittest.TestCase):
    def setUp(self):
        self.folder = self.enterContext(tempfile.TemporaryDirectory())
        home = self.enterContext(tempfile.TemporaryDirectory())
        kept_env = os.environ.get("BARISTORE_HOME")
        os.environ["BARISTORE_HOME"] = home
        self.addCleanup(lambda: os.environ.__setitem__("BARISTORE_HOME", kept_env) if kept_env else os.environ.pop("BARISTORE_HOME"))
        kept = (dict(apple.REAL), apple.CHOSEN, apple.ANISETTE, apple.PRIVATE, continuum_setup.PRIVATE_ANISETTE)
        self.addCleanup(self.restore, kept)
        self.enterContext(mock.patch.object(program, "folder", return_value=self.folder))

    def restore(self, kept):
        apple.REAL.clear()
        apple.REAL.update(kept[0])
        apple.CHOSEN, apple.ANISETTE, apple.PRIVATE, continuum_setup.PRIVATE_ANISETTE = kept[1:]
        apple.restrict()

    def on(self):
        continuum_setup.PRIVATE_ANISETTE = True
        setup_folder(self.folder)
        apple.choose_servers("private")
        apple.restrict()


class Switch(Case):
    def test_on_in_this_disposable_head(self):
        self.assertIs(continuum_setup.PRIVATE_ANISETTE, True)

    def test_off_refuses_the_name_and_the_check(self):
        continuum_setup.PRIVATE_ANISETTE = False
        setup_folder(self.folder)
        with self.assertRaisesRegex(Stop, "test build"):
            apple.choose_servers("private")
        with self.assertRaisesRegex(Stop, "test build"):
            pa.main(["check"])
        self.assertIsNone(apple.PRIVATE)

    def test_only_alone(self):
        continuum_setup.PRIVATE_ANISETTE = True
        setup_folder(self.folder)
        for text in ("private,io", "new,private", "private,private"):
            with self.assertRaisesRegex(Stop, "alone"):
                apple.choose_servers(text)
        self.assertIsNone(apple.PRIVATE)

    def test_on_it_is_the_only_server(self):
        self.on()
        self.assertEqual((apple.CHOSEN, apple.ANISETTE), (("private",), (ORIGIN,)))
        self.assertEqual((anisette.servers(), anisette.routes(ORIGIN), anisette.fallbacks(ORIGIN)), ([ORIGIN], [ORIGIN], []))
        self.assertEqual((apple.url("private"), apple.alias(ORIGIN)), (ORIGIN, "private"))

    def test_choosing_public_servers_again_forgets_it(self):
        self.on()
        apple.choose_servers("io")
        self.assertIsNone(apple.PRIVATE)
        self.assertEqual(apple.ANISETTE, (apple.SERVERS["io"],))

    def test_main_takes_check_only(self):
        continuum_setup.PRIVATE_ANISETTE = True
        for words in ([], ["run"], ["check", "--anisette=nowhere"], ["check", "--anisette=private"], ["check", "--anisette=io,new"]):
            with self.assertRaisesRegex(Stop, "private_anisette import"):
                pa.main(words)


class Origin(unittest.TestCase):
    def test_accepted(self):
        for text in ("https://10.0.0.42:8443", "https://192.168.1.2:443", "https://172.16.0.1:1", "https://172.31.255.254:65535"):
            self.assertEqual(pa.parse_origin(text)[0], text)

    def test_refused(self):
        for text in ("http://10.0.0.5:8443", "https://example.com:8443", "https://8.8.8.8:8443", "https://127.0.0.1:8443",
                     "https://172.32.0.1:8443", "https://169.254.1.1:8443", "https://10.0.0.5", "https://10.0.0.5:8443/",
                     "https://10.0.0.5:8443/v3", "https://u@10.0.0.5:8443", "https://u:p@10.0.0.5:8443", "https://10.0.0.5:8443?x",
                     "https://10.0.0.5:8443#x", "https://010.0.0.5:8443", "https://10.0.0.5:08443", "https://[::1]:8443",
                     "https://10.0.0.5:99999", "https://10.0.0.5:0", " https://10.0.0.5:8443", "HTTPS://10.0.0.5:8443",
                     "https://10.0.0.5:8443\n", "https://١٠.0.0.5:8443", 5, None):
            with self.subTest(text=text), self.assertRaisesRegex(Stop, "private-anisette.json"):
                pa.parse_origin(text)


class Load(unittest.TestCase):
    def setUp(self):
        self.folder = self.enterContext(tempfile.TemporaryDirectory())

    def test_good(self):
        setup_folder(self.folder)
        o = pa.load(self.folder)
        self.assertEqual((o.origin, o.host, o.port, o.websocket), (ORIGIN, HOST, PORT, "wss://10.0.0.5:8443/v3/provisioning_session"))
        self.assertEqual(o.context.verify_mode, ssl.CERT_REQUIRED)
        self.assertTrue(o.context.check_hostname)
        self.assertEqual([c["subject"] for c in o.context.get_ca_certs()], [((("commonName", "owner's CA"),),)])  # No system roots.

    def test_refused(self):
        cases = {
            "missing": None, "not JSON": b"{", "a list": b"[]", "an extra entry": "extra", "no fingerprint": "nofp",
            "upper-case fingerprint": "upper", "short fingerprint": "short"}
        for what, how in cases.items():
            with self.subTest(what=what):
                for name in os.listdir(self.folder):
                    os.remove(os.path.join(self.folder, name))
                if how is None:
                    pass
                elif isinstance(how, bytes):
                    setup_folder(self.folder)
                    with open(os.path.join(self.folder, pa.CONFIG), "wb") as f:
                        f.write(how)
                elif how == "extra":
                    setup_folder(self.folder, server="https://ani.sidestore.io")
                else:
                    setup_folder(self.folder)
                    d = json.load(open(os.path.join(self.folder, pa.CONFIG)))
                    if how == "nofp":
                        del d["ca_sha256"]
                    else:
                        d["ca_sha256"] = d["ca_sha256"].upper() if how == "upper" else d["ca_sha256"][:63]
                    with open(os.path.join(self.folder, pa.CONFIG), "w") as f:
                        json.dump(d, f)
                with self.assertRaisesRegex(Stop, "Nothing was asked"):
                    pa.load(self.folder)

    def test_wrong_ca_file(self):
        setup_folder(self.folder)
        with open(os.path.join(self.folder, pa.CA), "wb") as f:
            f.write(pem(OTHER.cert))
        with self.assertRaisesRegex(Stop, "isn't the one written down"):
            pa.load(self.folder)

    def test_no_device_certificate(self):
        setup_folder(self.folder, device=False)
        with self.assertRaisesRegex(Stop, "This iPhone's certificate"):
            pa.load(self.folder)

    def test_device_key_not_its_certificate(self):
        setup_folder(self.folder)
        with open(os.path.join(self.folder, pa.KEY), "wb") as f:
            f.write(private_pem(OTHER.device_key))
        with self.assertRaisesRegex(Stop, "can't be used"):
            pa.load(self.folder)


def bundle(authority=AUTHORITY, **changes):
    ca = pem(authority.cert)
    d = {"schema": 1, "origin": ORIGIN, "ca_sha256": hashlib.sha256(ca).hexdigest(), "ca": ca.decode(),
         "device": pem(authority.device).decode(), "device_key": private_pem(authority.device_key).decode(), **changes}
    return {k: v for k, v in d.items() if v is not None}


class Take(unittest.TestCase):
    """The Mac's one setup file: all checked before Setup's folder changes, then deleted."""

    def setUp(self):
        self.documents = self.enterContext(tempfile.TemporaryDirectory())
        self.folder = os.path.join(self.documents, ".continuum-setup")
        os.mkdir(self.folder)
        self.path = os.path.join(self.documents, pa.BUNDLE)

    def put(self, d):
        with open(self.path, "w") as f:
            f.write(d if isinstance(d, str) else json.dumps(d))

    def test_good(self):
        self.put(bundle())
        pa.take(self.path, self.folder)
        self.assertFalse(os.path.exists(self.path))
        self.assertEqual(sorted(os.listdir(self.folder)), sorted([pa.CONFIG, pa.CA, pa.CERT, pa.KEY]))
        self.assertEqual(pa.load(self.folder).origin, ORIGIN)
        self.assertEqual(oct(os.stat(os.path.join(self.folder, pa.KEY)).st_mode & 0o777), "0o600")

    def test_nothing_changes_when_any_part_is_wrong(self):
        setup_folder(self.folder, OTHER)
        before = {n: open(os.path.join(self.folder, n), "rb").read() for n in os.listdir(self.folder)}
        cases = {"not JSON": "{", "a list": [], "schema 2": bundle(schema=2), "no key": bundle(device_key=None),
                 "an extra part": bundle(extra="x"), "a number": bundle(origin=5), "public address": bundle(origin="https://8.8.8.8:8443"),
                 "CA not its fingerprint": bundle(ca_sha256="0" * 64), "key of another device": bundle(device_key=private_pem(OTHER.device_key).decode()),
                 "certificate not PEM": bundle(device="nonsense")}
        for what, d in cases.items():
            with self.subTest(what=what):
                self.put(d)
                with self.assertRaises(Stop):
                    pa.take(self.path, self.folder)
                self.assertTrue(os.path.exists(self.path))          # Kept, to look at; Setup's folder is as it was.
                self.assertEqual({n: open(os.path.join(self.folder, n), "rb").read() for n in os.listdir(self.folder)}, before)

    def test_no_file(self):
        with self.assertRaisesRegex(Stop, "AirDrop it from the Mac"):
            pa.take(self.path, self.folder)

    def test_main_import_then_check(self):
        self.put(bundle())
        continuum_setup.PRIVATE_ANISETTE = True
        self.addCleanup(setattr, continuum_setup, "PRIVATE_ANISETTE", False)
        kept_env = os.environ.get("BARISTORE_HOME")
        self.addCleanup(lambda: os.environ.__setitem__("BARISTORE_HOME", kept_env) if kept_env else os.environ.pop("BARISTORE_HOME", None))
        said = []
        with mock.patch.object(program, "folder", return_value=self.folder), mock.patch.object(program, "say", said.append), \
                mock.patch.object(pa, "check", return_value=True) as checked:
            self.assertTrue(pa.main(["import"]))
        checked.assert_called_once()
        self.assertFalse(os.path.exists(self.path))
        self.assertIn("the file from the Mac is deleted", said[0])
        with mock.patch.object(program, "folder", return_value=self.folder):
            for words in (["import", "a", "b"], ["import", "--anisette=io", "x", "y"]):
                with self.assertRaisesRegex(Stop, "private_anisette import"):
                    pa.main(words)


class Server:
    """A real TLS server on 127.0.0.1 that asks for a client certificate from `clients`, for one handshake."""

    def __init__(self, presents, clients):
        self.context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        folder = tempfile.mkdtemp()
        cert, k = os.path.join(folder, "c.pem"), os.path.join(folder, "k.pem")
        open(cert, "wb").write(pem(presents.server))
        open(k, "wb").write(private_pem(presents.server_key))
        self.context.load_cert_chain(cert, k)
        self.context.verify_mode = ssl.CERT_REQUIRED
        self.context.load_verify_locations(cadata=pem(clients.cert).decode())
        self.listener = socket.socket()
        self.listener.bind(("127.0.0.1", 0))
        self.listener.listen(1)
        self.port = self.listener.getsockname()[1]
        self.peer, self.error = None, None
        self.thread = threading.Thread(target=self.serve, daemon=True)
        self.thread.start()

    def serve(self):
        conn, _ = self.listener.accept()
        try:
            with self.context.wrap_socket(conn, server_side=True) as s:
                self.peer = s.getpeercert()
                s.sendall(b"ok")
        except (ssl.SSLError, OSError) as e:
            self.error = e
        finally:
            self.listener.close()

    def connect(self, context):
        with socket.create_connection(("127.0.0.1", self.port), timeout=5) as raw:
            with context.wrap_socket(raw, server_hostname="127.0.0.1") as s:
                return s.recv(2)


class Handshakes(unittest.TestCase):
    """The context load() makes, in real TLS: it trusts only the owner's CA, and shows this iPhone's certificate."""

    def setUp(self):
        self.folder = self.enterContext(tempfile.TemporaryDirectory())
        setup_folder(self.folder)
        self.private = pa.load(self.folder).context

    def test_owner_server_and_this_iphone(self):
        server = Server(AUTHORITY, AUTHORITY)
        self.assertEqual(server.connect(self.private), b"ok")
        server.thread.join(5)
        self.assertEqual(dict(x[0] for x in server.peer["subject"])["commonName"], "this iPhone")

    def test_a_server_of_another_ca_is_refused(self):
        server = Server(OTHER, AUTHORITY)
        with self.assertRaises(ssl.SSLCertVerificationError):
            server.connect(self.private)

    def test_without_this_iphones_certificate_the_server_refuses(self):
        server = Server(AUTHORITY, AUTHORITY)
        no_device = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        no_device.load_verify_locations(cadata=pem(AUTHORITY.cert).decode())
        try:
            server.connect(no_device)
        except (ssl.SSLError, OSError):
            pass
        server.thread.join(5)
        self.assertIsNotNone(server.error)
        self.assertIsNone(server.peer)

    def test_another_device_certificate_is_refused(self):
        server = Server(AUTHORITY, OTHER)
        try:
            server.connect(self.private)
        except (ssl.SSLError, OSError):
            pass
        server.thread.join(5)
        self.assertIsNotNone(server.error)

    def test_baristores_own_trust_does_not_take_the_owners_ca(self):
        server = Server(AUTHORITY, AUTHORITY)
        with self.assertRaises(ssl.SSLCertVerificationError):
            server.connect(apple._tls())


class Scope(Case):
    """The private context goes to that origin only."""

    def test_connections(self):
        self.on()
        c = apple.Client(timeout=5, fresh=True)
        self.assertIs(c._connect("https", HOST, PORT, None, 5)._context, apple.PRIVATE.context)
        for where in (("https", "gsa.apple.com", 443), ("https", HOST, PORT + 1), ("https", "10.0.0.6", PORT),
                      ("https", "ani.sidestore.io", 443)):
            with self.subTest(where=where):
                self.assertIsNot(c._connect(*where, None, 5)._context, apple.PRIVATE.context)

    def test_tls_context_outside_the_private_websocket(self):
        self.on()
        self.assertIs(http.tls_context, apple._scoped_tls)
        self.assertIsNot(http.tls_context(), apple.PRIVATE.context)

    def test_websocket_scope(self):
        self.on()
        seen = []

        def socket_(url, timeout=30):
            seen.append((url, http.tls_context() is apple.PRIVATE.context))
            if url.endswith("fail"):
                raise http.HttpError("pretend")
            return object()
        apple.REAL["websocket"] = socket_
        http.websocket(apple.PRIVATE.websocket, timeout=5)
        http.websocket("wss://ani.sidestore.io/v3/provisioning_session")
        with self.assertRaises(http.HttpError):
            http.websocket(apple.PRIVATE.websocket + "fail")
        self.assertEqual([s for _, s in seen], [True, False, False])
        self.assertIsNot(http.tls_context(), apple.PRIVATE.context)      # Reset after each, also after a failure.

    def test_other_threads_never_get_it(self):
        self.on()
        inside, other = threading.Event(), []

        def socket_(url, timeout=30):
            t = threading.Thread(target=lambda: other.append(http.tls_context() is apple.PRIVATE.context))
            t.start()
            t.join()
            inside.set()
            return object()
        apple.REAL["websocket"] = socket_
        http.websocket(apple.PRIVATE.websocket)
        self.assertTrue(inside.is_set())
        self.assertEqual(other, [False])

    def test_no_token_and_no_other_server(self):
        self.on()
        c = apple.Client(timeout=5, fresh=True)
        with self.assertRaisesRegex(http.HttpError, "may not see the sign-in"):
            c.request("POST", ORIGIN + "/v3/get_headers", headers={"X-Apple-GS-Token": "t"})
        for url in ("https://ani.sidestore.io/v3/client_info", "https://10.0.0.6:8443/v3/client_info", "http://10.0.0.5:8443/"):
            with self.subTest(url=url), self.assertRaisesRegex(http.HttpError, "not allowed"):
                c.request("GET", url)


class Response:
    def __init__(self, status, body=b"", data=None):
        self.status, self.body, self.data, self.headers = status, body, data, {}

    @property
    def ok(self):
        return 200 <= self.status < 300

    def read(self):
        return self.body

    def json(self):
        return self.data

    def close(self):
        pass


class Socket:
    def __init__(self, adi=b"provisioned"):
        self.script = [{"result": "GiveIdentifier"}, {"result": "GiveStartProvisioningData"},
                       {"result": "GiveEndProvisioningData", "cpim": "c"},
                       {"result": "ProvisioningSuccess", "adi_pb": base64.b64encode(adi).decode()}]
        self.sent = []

    def next_text(self, timeout):
        return json.dumps(self.script.pop(0))

    def send_text(self, text):
        self.sent.append(json.loads(text))

    def close(self):
        pass


class Check(Case):
    """`check` through BariStore's own advertised, GrandSlam, _provision and _get_headers. Only the wire is pretended."""

    def setUp(self):
        super().setUp()
        continuum_setup.PRIVATE_ANISETTE = True
        setup_folder(self.folder)
        self.asked, self.sockets, self.said = [], [], []
        self.machines = None
        self.bag = {"midStartProvisioning": pa.START, "midFinishProvisioning": pa.FINISH}
        self.enterContext(mock.patch.object(http.Client, "request", lambda client, *a, **k: self.wire(client, *a, **k)))
        self.enterContext(mock.patch("time.sleep"))
        apple.REAL["websocket"] = self.socket
        apple.REAL["login_on"] = apple.REAL["srp_login"] = lambda *a, **k: self.fail("an Apple ID step")

    def wire(self, client, method, url, headers=None, body=None, json=None, timeout=None, redirects=10):
        self.asked.append((method, url))
        self.assertEqual(redirects, 0)
        if url == ORIGIN + "/v3/client_info":
            return Response(200, data=dict(WINDOWS))
        if url == ORIGIN + "/v3/get_headers":
            m = self.machines.pop(0) if self.machines else MACHINE
            return Response(200, data={"result": "Headers", "X-Apple-I-MD": "OTP-NEVER-SHOWN", "X-Apple-I-MD-M": m})
        if url == gsa.URL_BAG:
            return Response(200, plistlib.dumps({"urls": self.bag}))
        if url in (pa.START, pa.FINISH):
            return Response(200, plistlib.dumps({"Response": {"spim": "s", "ptm": "p", "tk": "k"}}))
        self.fail("asked %s %s" % (method, url))

    def socket(self, url, timeout=30):
        self.sockets.append((url, http.tls_context() is apple.PRIVATE.context))
        return Socket()

    def check(self):
        return pa.check(self.said.append)

    def test_first_check_makes_one_identity_and_asks_for_headers_ten_times(self):
        self.assertTrue(self.check())
        self.assertEqual(self.asked, [("GET", ORIGIN + "/v3/client_info"), ("GET", gsa.URL_BAG), ("POST", pa.START),
                                      ("POST", pa.FINISH)] + [("POST", ORIGIN + "/v3/get_headers")] * 10)
        self.assertEqual(self.sockets, [("wss://10.0.0.5:8443/v3/provisioning_session", True)])
        self.assertEqual(self.said, ["Private anisette server: answered", "Identity: made now, kept in Setup's folder",
                                     self.said[2], "Nothing was signed in. No Apple ID was asked for."])
        self.assertRegex(self.said[2], r"^Headers: 10 of 10 valid, the same identity each time, slowest \d+\.\d\d s$")
        a = anisette.Anisette.for_claim(ORIGIN, WINDOWS, anisette.ADVERTISED)
        self.assertEqual(a.adi_pb, b"provisioned")          # Kept in Setup's own BariStore folder, for the sign-in.
        self.assertTrue(a.state_path().startswith(os.environ["BARISTORE_HOME"]))

    def test_a_second_check_makes_none(self):
        self.check()
        self.asked, self.sockets, self.said = [], [], []
        self.assertTrue(self.check())
        self.assertEqual(self.asked, [("GET", ORIGIN + "/v3/client_info")] + [("POST", ORIGIN + "/v3/get_headers")] * 10)
        self.assertEqual(self.sockets, [])
        self.assertEqual(self.said[1], "Identity: already in Setup's folder")

    def test_never_shows_what_it_was_given(self):
        self.check()
        words = "\n".join(self.said)
        for secret in (MACHINE, "OTP-NEVER-SHOWN", base64.b64encode(b"provisioned").decode(), "provisioned", WINDOWS["client_info"]):
            self.assertNotIn(secret, words)

    def test_identity_changing_stops(self):
        self.machines = [MACHINE, MACHINE, "ANOTHER"]
        with self.assertRaisesRegex(Stop, "Headers 3 of 10: the identity changed"):
            self.check()
        self.assertEqual(self.asked.count(("POST", ORIGIN + "/v3/get_headers")), 3)

    def test_apple_naming_another_provisioning_address_is_not_asked(self):
        self.bag = {"midStartProvisioning": "https://gsa.apple.com/elsewhere", "midFinishProvisioning": pa.FINISH}
        with self.assertRaisesRegex(Stop, "Making an identity"):
            self.check()
        self.assertNotIn(("POST", "https://gsa.apple.com/elsewhere"), self.asked)
        self.assertNotIn(("POST", ORIGIN + "/v3/get_headers"), self.asked)

    def test_no_more_header_requests_than_the_budget(self):
        original = apple.REAL["_get_headers"]

        def twice(a, client, server, body):
            original(a, client, server, body)
            return original(a, client, server, body)          # One more than the check asks for, each time.
        apple.REAL["_get_headers"] = twice
        with self.assertRaisesRegex(Stop, "Headers"):
            pa.check(self.said.append)
        self.assertEqual(self.asked.count(("POST", ORIGIN + "/v3/get_headers")), 10)

    def test_an_answer_without_headers_stops(self):
        real = self.wire

        def no_headers(client, method, url, **more):
            if url == ORIGIN + "/v3/get_headers":
                self.asked.append((method, url))
                return Response(200, data={"result": "GetHeadersError", "message": "SECRET-SERVER-WORDS"})
            return real(client, method, url, **more)
        with mock.patch.object(http.Client, "request", no_headers):
            with self.assertRaisesRegex(Stop, "Headers 1 of 10: the server gave none") as caught:
                self.check()
        self.assertNotIn("SECRET-SERVER-WORDS", str(caught.exception))
        self.assertEqual(self.asked.count(("POST", ORIGIN + "/v3/get_headers")), 1)

    def test_server_unavailable_stops_without_apple(self):
        def down(client, method, url, **more):
            self.asked.append((method, url))
            return Response(503)
        with mock.patch.object(http.Client, "request", down):
            with self.assertRaisesRegex(Stop, "The private server"):
                self.check()
        self.assertTrue(all(u.startswith(ORIGIN) for _, u in self.asked))

    def test_the_wire_never_sees_the_private_context_for_apple(self):
        contexts = {}
        real = apple.Client._connect

        def record(client, scheme, host, port, proxy, timeout):
            c = real(client, scheme, host, port, proxy, timeout)
            contexts.setdefault(host, set()).add(c._context is apple.PRIVATE.context)
            return c
        with mock.patch.object(apple.Client, "_connect", record):
            for where in (("https", "gsa.apple.com", 443), ("https", HOST, PORT)):
                apple.choose_servers("private")
                apple.Client(timeout=5, fresh=True)._connect(*where, None, 5)
        self.assertEqual(contexts, {"gsa.apple.com": {False}, HOST: {True}})


class SignInRoute(Check):
    """After `check`, the sign-in's own readiness step (apple.prepare_sign_in) picks the private server's identity, alone."""

    def test_prepared_route_is_the_private_identity(self):
        self.check()
        self.asked = []
        apple.choose_servers("private")
        lines, ready = apple.prepare_sign_in(lambda *a: None)
        self.assertTrue(ready, lines)
        server, adv, how, stamp = apple.prepared
        self.assertEqual((server, how), (ORIGIN, anisette.ADVERTISED))
        self.assertIn("  private as advertised: usable headers; selected for one sign-in", lines)
        self.assertTrue(all(u.startswith(ORIGIN) for _, u in self.asked), self.asked)     # Only the private server; no Apple.
        gs = apple.open_cached_route(apple.prepared)
        with self.assertRaises(anisette.IdentityLost):
            gs.anisette._provision(gs)                       # The sign-in never makes a new identity.

    def test_without_an_identity_nothing_is_asked_of_apple(self):
        apple.choose_servers("private")
        lines, ready = apple.prepare_sign_in(lambda *a: None)
        self.assertFalse(ready)
        self.assertEqual(self.asked, [("GET", ORIGIN + "/v3/client_info")])
        self.assertIn("No credentials were requested", lines[-1])

    def test_trial_takes_the_name(self):
        from continuum_setup import trial
        with mock.patch.object(trial, "check_trial"), mock.patch.object(trial, "preflight", return_value=(["x"], False)), \
                mock.patch.object(program, "say"):
            with self.assertRaisesRegex(Stop, "Not ready"):
                trial.main(["preflight", "--anisette=private"])
        self.assertEqual((apple.CHOSEN, apple.ANISETTE), (("private",), (ORIGIN,)))


PUBLIC = "https://ani.example.org"


class PublicCheck(Check):
    """The same check with a public server by name: its own origin and socket, never the private CA."""

    def setUp(self):
        super().setUp()
        self.enterContext(mock.patch.dict(apple.SERVERS, {"jk": PUBLIC}))
        self.addCleanup(apple.choose_servers, "new,io")

    def wire(self, client, method, url, *a, **k):
        if url.startswith(PUBLIC):
            r = super().wire(client, method, ORIGIN + url[len(PUBLIC):], *a, **k)
            self.asked[-1] = (method, url)
            return r
        return super().wire(client, method, url, *a, **k)

    def socket(self, url, timeout=30):
        if url.startswith("wss://10.0.0.5:"):              # The inherited checks of the private server.
            return super().socket(url, timeout)
        self.sockets.append((url, apple.PRIVATE is None and http.tls_context() is apple._tls()))
        return Socket()

    def test_makes_and_tests_an_identity_with_it(self):
        self.assertTrue(pa.check(self.said.append, name="jk"))
        self.assertEqual(self.asked, [("GET", PUBLIC + "/v3/client_info"), ("GET", gsa.URL_BAG), ("POST", pa.START),
                                      ("POST", pa.FINISH)] + [("POST", PUBLIC + "/v3/get_headers")] * 10)
        self.assertEqual(self.sockets, [("wss://ani.example.org/v3/provisioning_session", True)])
        self.assertEqual(self.said[0], "Anisette server jk: answered")
        self.assertEqual(apple.ANISETTE, (PUBLIC,))

    def test_main_takes_only_a_listed_name(self):
        with mock.patch.object(program, "folder", return_value=self.folder), mock.patch.object(pa, "check", return_value=True) as c:
            self.assertTrue(pa.main(["check", "--anisette=jk"]))
            self.assertEqual(c.call_args.args[2], "jk")
            for words in (["check", "--anisette=private"], ["check", "--anisette=nowhere"], ["check", "--anisette=jk,io"],
                          ["check", "jk"]):
                with self.subTest(words=words), self.assertRaisesRegex(Stop, "private_anisette import"):
                    pa.main(words)


class PublicMac(unittest.TestCase):
    def test_jk_by_name_only(self):
        self.addCleanup(apple.choose_servers, "new,io")
        self.assertEqual(apple.choose_servers("jk"), ("jk",))
        self.assertEqual(apple.ANISETTE, ("https://mac-ani.jkcoxson.com",))
        self.assertEqual(apple.choose_servers("jk,jk2"), ("jk", "jk2"))
        apple.choose_servers("new,io")
        self.assertEqual(apple.ANISETTE, ("https://new.ani.sidestore.io", "https://ani.sidestore.io"))
        with self.assertRaises(Stop):
            apple.choose_servers("jk,private")


class TrialRoute(Check):
    def test_run_and_look_take_the_name_last(self):
        from continuum_setup import trial
        for words in (["run", "pkg.zip", "--anisette=private"], ["look", "--anisette=private"]):
            with self.subTest(words=words):
                apple.choose_servers("new")
                with mock.patch.object(trial, "check_trial"), mock.patch.object(trial, "Trial", side_effect=Stop("reached")):
                    with self.assertRaisesRegex(Stop, "reached"):
                        trial.main(words)
                self.assertEqual(apple.CHOSEN, ("private",))
        for words in (["run", "--anisette=private"], ["look", "x", "--anisette=private"], ["show", "--anisette=private"]):
            with self.subTest(words=words), mock.patch.object(trial, "check_trial"):
                with self.assertRaisesRegex(Stop, "trial inventory"):
                    trial.main(words)


if __name__ == "__main__":
    unittest.main()

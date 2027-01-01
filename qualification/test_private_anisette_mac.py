"""private_anisette_mac.py, offline: the addresses it takes, the two Caddyfiles it writes (and that Caddy accepts them,
where Caddy is installed), and that `prepare` gives the one setup file the iPhone's import takes. No server is started."""

import json
import os
import pathlib
import shutil
import subprocess
import tempfile
import unittest
from unittest import mock

import private_anisette_mac as m


class Addresses(unittest.TestCase):
    def test_private_only(self):
        self.assertEqual(m.private_ip("192.168.1.20", "x"), "192.168.1.20")
        for bad in ("8.8.8.8", "127.0.0.1", "169.254.1.1", "example.com", "", "10.0.0.256", "010.0.0.1"):
            with self.subTest(bad=bad), self.assertRaises(m.Stop):
                m.private_ip(bad, "x")


class Caddyfiles(unittest.TestCase):
    def test_serve(self):
        text = m.caddyfile("10.0.0.42", None, True, {"iphone": "10.0.0.43"})
        for part in ("default_sni 10.0.0.42", "strict_sni_host insecure_off", "mode require_and_verify", "bind 10.0.0.42",
                     "remote_ip 10.0.0.43", "path /v3/client_info /v3/provisioning_session", "path /v3/get_headers", "respond 403",
                     "admin off", "reverse_proxy 127.0.0.1:6971", '{http.request.uri.query} == ""'):
            self.assertIn(part, text)

    def test_rest_is_client_info_only(self):
        text = m.caddyfile("10.0.0.42", None, False)
        self.assertIn("path /v3/client_info\n", text)
        self.assertIn('{http.request.uri.query} == ""', text)
        for part in ("provisioning_session", "get_headers", "client_auth", "remote_ip"):
            self.assertNotIn(part, text)

    @unittest.skipUnless(shutil.which("caddy") or os.path.exists("/opt/homebrew/bin/caddy"), "Caddy isn't installed here")
    def test_caddy_accepts_both(self):
        with tempfile.TemporaryDirectory() as t, mock.patch.object(m, "HOME", pathlib.Path(t)):
            (pathlib.Path(t) / "device-ca.pem").write_bytes(subprocess.run(
                ["/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", os.path.join(t, "k"), "-subj", "/CN=t",
                 "-sha256", "-days", "1"], capture_output=True, check=True).stdout)
            for name in ("private-anisette-device.pem", "device-ipad-2.pem"):    # The pinned ones are read as Caddy starts.
                shutil.copy(pathlib.Path(t) / "device-ca.pem", pathlib.Path(t) / name)
            for full in (True, False):
                path = pathlib.Path(t) / ("c%d" % full)
                path.write_text(m.caddyfile("10.0.0.42", "10.0.0.43", full, {"iphone": "10.0.0.43", "ipad-2": "10.0.0.44"}))
                r = subprocess.run([m.caddy(), "validate", "--config", str(path), "--adapter", "caddyfile"], capture_output=True)
                self.assertEqual(r.returncode, 0, r.stderr[-300:])


class Prepare(unittest.TestCase):
    def test_one_setup_file(self):
        with tempfile.TemporaryDirectory() as t, mock.patch.object(m, "HOME", pathlib.Path(t)):
            root = pathlib.Path(t) / "data/pki/authorities/local"
            root.mkdir(parents=True)
            subprocess.run(["/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", str(root / "root.key"),
                            "-out", str(root / "root.crt"), "-subj", "/CN=caddy", "-sha256", "-days", "1"], capture_output=True, check=True)
            made = m.prepare("10.0.0.42", None)
            d = json.loads(made.read_text())
            self.assertEqual(set(d), {"schema", "origin", "ca_sha256", "ca", "device", "device_key"})
            self.assertEqual(d["origin"], "https://10.0.0.42:%d" % m.PORT)
            self.assertEqual(oct(made.stat().st_mode & 0o777), "0o600")
            r = subprocess.run(["/usr/bin/openssl", "verify", "-purpose", "sslclient", "-CAfile", os.path.join(t, "device-ca.pem"),
                                os.path.join(t, "private-anisette-device.pem")], capture_output=True, text=True)
            self.assertIn("OK", r.stdout)
            again = m.prepare("10.0.0.42", None)              # Kept as they are: the same device certificate.
            self.assertEqual(json.loads(again.read_text())["device"], d["device"])
            self.assertFalse((pathlib.Path(t) / "device.csr").exists())


class Devices(unittest.TestCase):
    def test_each_pinned_and_one_taken_off(self):
        with tempfile.TemporaryDirectory() as t, mock.patch.object(m, "HOME", pathlib.Path(t)):
            root = pathlib.Path(t) / "data/pki/authorities/local"
            root.mkdir(parents=True)
            subprocess.run(["/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", str(root / "root.key"),
                            "-out", str(root / "root.crt"), "-subj", "/CN=caddy", "-sha256", "-days", "1"], capture_output=True, check=True)
            m.prepare("10.0.0.42", "10.0.0.43")
            made = m.add("ipad-2", "10.0.0.42", None)
            self.assertEqual(json.loads(made.read_text())["origin"], "https://10.0.0.42:%d" % m.PORT)
            text = (pathlib.Path(t) / m.SERVE).read_text()
            self.assertIn("device-ipad-2.pem", text)
            self.assertIn("private-anisette-device.pem", text)
            self.assertNotIn("remote_ip", text)                 # One has no address: the pinned certificates are the lock.
            with self.assertRaisesRegex(m.Stop, "added already"):
                m.add("ipad-2", "10.0.0.42", None)
            for bad in ("iPad", "-x", "a" * 33, "a b", "../x"):
                with self.subTest(bad=bad), self.assertRaises(m.Stop):
                    m.add(bad, "10.0.0.42", None)
            self.assertEqual(m.remove("ipad-2", "10.0.0.42"), {"iphone": "10.0.0.43"})
            text = (pathlib.Path(t) / m.SERVE).read_text()
            self.assertNotIn("ipad-2", text)
            self.assertIn("remote_ip 10.0.0.43", text)
            self.assertFalse((pathlib.Path(t) / "device-ipad-2.key").exists())
            with self.assertRaisesRegex(m.Stop, "no device"):
                m.remove("ipad-2", "10.0.0.42")


if __name__ == "__main__":
    unittest.main()

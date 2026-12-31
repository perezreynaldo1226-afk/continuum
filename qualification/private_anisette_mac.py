"""python3 private_anisette_mac.py prepare [--mac-ip IP] [--phone-ip IP] | serve | rest | status

The Mac side of the owner's own anisette server (PRIVATE_ANISETTE.md), in ~/.continuum-anisette. Nothing here talks to
Apple, signs in or changes the iPhone.

prepare  Once: a certificate authority for devices and one certificate for this iPhone (made with macOS's openssl), the
         Caddyfile that requires that certificate, and the one file to AirDrop to a-Shell, private-anisette-setup.json.
         Kept as they are when they're there already.
serve    Caddy with that Caddyfile: provisioning and headers, for this iPhone's certificate only.
rest     Caddy with the health-only Caddyfile: client_info only. Use it whenever the iPhone isn't setting up or signing in.
status   Which of the two runs."""

import argparse
import hashlib
import ipaddress
import json
import os
import pathlib
import re
import shutil
import signal
import socket
import subprocess
import sys
import time

HOME = pathlib.Path(os.environ.get("CONTINUUM_ANISETTE_HOME", pathlib.Path.home() / ".continuum-anisette"))
OPENSSL = "/usr/bin/openssl"
# The backend: anisette-server-rs on Apple's macOS ADI library (--backend macos), on loopback. Since October 2026 Apple refuses
# the Xcode developer token to an identity from the Windows library (-80046 after the password and the code), and BariStore
# refuses servers on the Android one; the Windows backend on 6970 is kept for its health check only.
PORT, BACKEND = int(os.environ.get("CONTINUUM_ANISETTE_PORT", "8443")), "127.0.0.1:6971"
SERVE, REST, BUNDLE = "Caddyfile.private-anisette", "Caddyfile.client-info-only", "private-anisette-setup.json"
NETWORKS = tuple(ipaddress.ip_network(n) for n in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"))


class Stop(Exception):
    pass


def private_ip(text, what):
    try:
        ip = ipaddress.IPv4Address(text)
    except ValueError:
        raise Stop("%s isn't an IPv4 address." % what) from None
    if not any(ip in n for n in NETWORKS):
        raise Stop("%s isn't on a home network (10.x, 172.16-31.x, 192.168.x)." % what)
    return str(ip)


def known_ips():
    """The Mac's and the iPhone's addresses, from the health-only Caddyfile already here."""
    try:
        text = (HOME / REST).read_text()
    except OSError:
        return None, None
    mac = re.search(r"^\s*bind ([0-9.]+)\s*$", text, re.M)
    phone = re.search(r"^\s*remote_ip ([0-9.]+)\s*$", text, re.M)
    return (mac.group(1) if mac else None), (phone.group(1) if phone else None)


def caddyfile(mac, phone, full):
    """The one site, on the Mac's address. full: provisioning and headers, and this iPhone's certificate required."""
    storage = HOME / "data"
    only = "        remote_ip %s\n" % phone if phone else ""
    lines = ["{", "    admin off", "    auto_https disable_redirects", "    skip_install_trust"]
    if full:
        # The iPhone connects to an address, so it sends no server name: without these, Caddy answers 421 to everything.
        lines += ["    default_sni %s" % mac, "    servers {", "        strict_sni_host insecure_off", "    }"]
    lines += ['    storage file_system "%s"' % storage, "}", "", "https://%s:%d {" % (mac, PORT), "    bind %s" % mac]
    if full:
        lines += ["    tls {", "        client_auth {", "            mode require_and_verify",
                  "            trust_pool file %s" % (HOME / "device-ca.pem"), "        }", "    }"]
    get = "/v3/client_info /v3/provisioning_session" if full else "/v3/client_info"
    # No query at all: the server takes ?backend= to change the library it runs, and Continuum sends none.
    bare = '        expression {http.request.uri.query} == ""'
    lines += ["", "    @phoneGet {", only.rstrip("\n"), "        method GET", "        path %s" % get, bare, "    }"]
    if full:
        lines += ["", "    @phonePost {", only.rstrip("\n"), "        method POST", "        path /v3/get_headers", bare, "    }"]
    lines += ["", "    handle @phoneGet {", "        reverse_proxy %s" % BACKEND, "    }"]
    if full:
        lines += ["", "    handle @phonePost {", "        reverse_proxy %s" % BACKEND, "    }"]
    lines += ["", "    handle {", "        respond 403", "    }", "}", ""]
    return "\n".join(line for line in lines if line) + "\n"


def openssl(*args):
    r = subprocess.run([OPENSSL, *args], capture_output=True, text=True)
    if r.returncode:
        raise Stop("openssl %s failed." % args[0])


def write(path, data, mode=0o600):
    temporary = path.with_name(path.name + ".tmp")
    fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
    with os.fdopen(fd, "wb") as f:
        f.write(data)
        f.flush()
        os.fsync(f.fileno())
    os.replace(temporary, path)


def prepare(mac, phone):
    os.umask(0o077)
    HOME.mkdir(mode=0o700, parents=True, exist_ok=True)
    if not (HOME / REST).exists():
        write(HOME / REST, caddyfile(mac, phone, False).encode(), 0o644)
    root = HOME / "data/pki/authorities/local/root.crt"
    if not root.is_file():
        start(REST)                                     # Caddy makes its certificate authority as it starts.
        for _ in range(40):
            if root.is_file():
                break
            time.sleep(0.25)
        else:
            raise Stop("Caddy didn't make its certificate authority.")
    ca_key, ca, key, cert = (HOME / n for n in ("device-ca.key", "device-ca.pem", "private-anisette-device.key",
                                                  "private-anisette-device.pem"))
    if not (ca_key.exists() and ca.exists()):
        openssl("ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", str(ca_key))
        openssl("req", "-x509", "-new", "-sha256", "-key", str(ca_key), "-out", str(ca), "-days", "825",
                "-subj", "/CN=Continuum device CA", "-addext", "basicConstraints=critical,CA:TRUE",
                "-addext", "keyUsage=critical,keyCertSign")
    if not (key.exists() and cert.exists()):
        ext, csr = HOME / "device.ext", HOME / "device.csr"
        ext.write_text("basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=clientAuth\n")
        openssl("ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", str(key))
        openssl("req", "-new", "-sha256", "-key", str(key), "-subj", "/CN=Continuum iPhone", "-out", str(csr))
        openssl("x509", "-req", "-sha256", "-in", str(csr), "-CA", str(ca), "-CAkey", str(ca_key), "-CAcreateserial",
                "-days", "825", "-extfile", str(ext), "-out", str(cert))
        for f in (ext, csr):
            f.unlink()
    write(HOME / SERVE, caddyfile(mac, phone, True).encode(), 0o644)
    ca_bytes = root.read_bytes()
    bundle = {"schema": 1, "origin": "https://%s:%d" % (mac, PORT), "ca_sha256": hashlib.sha256(ca_bytes).hexdigest(),
              "ca": ca_bytes.decode("ascii"), "device": cert.read_text(), "device_key": key.read_text()}
    write(HOME / BUNDLE, json.dumps(bundle).encode())
    return HOME / BUNDLE


def caddy():
    found = shutil.which("caddy") or next((p for p in ("/opt/homebrew/bin/caddy", "/usr/local/bin/caddy") if os.path.exists(p)), None)
    if not found:
        raise Stop("Caddy isn't installed (brew install caddy).")
    return found


def running():
    """{pid: config file} for each Caddy that runs one of this folder's Caddyfiles."""
    r = subprocess.run(["pgrep", "-fl", "caddy run --config %s/" % HOME], capture_output=True, text=True)
    found = {}
    for line in r.stdout.splitlines():
        m = re.search(r"^(\d+) .*--config %s/(\S+)" % re.escape(str(HOME)), line)
        if m:
            found[int(m.group(1))] = m.group(2)
    return found


def stop_all():
    for pid in running():
        os.kill(pid, signal.SIGTERM)
    for _ in range(20):
        if not running():
            return
        time.sleep(0.25)
    raise Stop("A Caddy from this folder didn't stop.")


def start(name):
    config = HOME / name
    if not config.is_file():
        raise Stop("There is no %s: run `prepare` first." % name)
    if subprocess.run([caddy(), "validate", "--config", str(config), "--adapter", "caddyfile"], capture_output=True).returncode:
        raise Stop("Caddy doesn't accept %s. Nothing was started." % name)
    stop_all()
    log = open(HOME / ("caddy-%s.log" % name.split(".", 1)[1]), "ab")
    subprocess.Popen([caddy(), "run", "--config", str(config), "--adapter", "caddyfile"], stdout=log, stderr=log,
                     stdin=subprocess.DEVNULL, start_new_session=True)
    mac = re.search(r"^\s*bind ([0-9.]+)\s*$", config.read_text(), re.M).group(1)
    for _ in range(40):
        try:
            socket.create_connection((mac, PORT), timeout=0.5).close()
            if list(running().values()) == [name]:
                return
        except OSError:
            pass
        time.sleep(0.25)
    raise Stop("Caddy didn't start with %s; see %s." % (name, log.name))


def main(arguments=None):
    p = argparse.ArgumentParser(prog="private_anisette_mac.py", description=__doc__.split("\n")[0])
    p.add_argument("command", choices=("prepare", "serve", "rest", "status"))
    p.add_argument("--mac-ip")
    p.add_argument("--phone-ip")
    a = p.parse_args(arguments)
    if a.command == "prepare":
        mac, phone = known_ips()
        mac = private_ip(a.mac_ip or mac or "", "The Mac's address (--mac-ip)")
        phone = private_ip(a.phone_ip or phone, "The iPhone's address (--phone-ip)") if (a.phone_ip or phone) else None
        made = prepare(mac, phone)
        print("Ready. AirDrop %s to the iPhone and save it in a-Shell (On My iPhone › a-Shell)." % made)
        print("Then on the Mac: python3 private_anisette_mac.py serve")
    elif a.command == "serve":
        start(SERVE)
        print("Serving provisioning and headers, to this iPhone's certificate only. Afterwards: rest")
    elif a.command == "rest":
        start(REST)
        print("Health check only (client_info). Provisioning and headers are refused.")
    else:
        now = sorted(set(running().values()))
        print({(): "Not running.", (SERVE,): "Serving (provisioning and headers).", (REST,): "Health check only."}.get(
            tuple(now), "More than one runs: %s. Run rest." % ", ".join(now)))


if __name__ == "__main__":
    try:
        main()
    except Stop as e:
        sys.exit(str(e))

# The owner's own anisette server

`continuum_setup/private_anisette.py` lets Continuum Setup use an anisette server the owner runs on their Mac, in place of
SideStore's. It is switched off (`PRIVATE_ANISETTE = False`), and `run_installer_tests.py` refuses a build where it is on.
Nothing here signs in to an Apple Account.

What it does when it's on:
- **`--anisette=private`**, alone, selects it for `trial preflight` and `trial inventory`, and for `prerequisites`. It's
  never mixed with SideStore's servers, and there's no fallback in either direction.
- **The server's own certificate authority is used only for that origin**, checked by its SHA-256 first. Apple keeps
  BariStore's own trust.
- **The iPhone shows its own client certificate** (mutual TLS). The server refuses any connection without one.
- **`python3 -m continuum_setup.private_anisette check`** makes one anisette identity with the server, if Setup has none
  yet, and asks for headers ten times. Making one sends Apple's lookup and the start and finish of machine provisioning,
  with no Apple ID. Every request is counted against a fixed list, and only fixed words are printed.

It works only where the iPhone can reach the Mac: the same Wi-Fi, with the Mac on.

## The backend: Apple's macOS library

Since October 2026 Apple refuses the Xcode developer token (`com.apple.gs.xcode.auth`) to an identity from Apple's Windows
ADI library: the owner's one inventory on 2026-12-31, through the Windows backend, passed the password and the code and
then got -80046 at the token. Servers on the Android library are refused by BariStore. So the backend is anisette-server-rs
on its macOS library (CoreADI for macOS 26), on loopback only, from the same pinned image:

```
docker run -d --name continuum-anisette-mac --restart unless-stopped --cap-drop ALL --security-opt no-new-privileges \
  -p 127.0.0.1:6971:6969 ghcr.io/fdkevin0/anisette-server-rs@sha256:e55a5e75c6f989f2ba8c04d8154eaad7cacc909a6878b44a963affdfc1337727 \
  --backend macos --v3-only
```

It advertises a current Mac (`<MacBookPro16,2> <Mac OS X;26.7.1;…>`). On the Mac, with no Apple ID: Apple's machine
provisioning took an identity under each of BariStore's two claims, and each gave 10 of 10 headers, one machine each. That
says nothing yet about the token: only a sign-in shows it. The server takes `?backend=` to change library per request, so
Caddy refuses any request with a query.

## The short way

On the Mac, in this folder (`qualification`):

```
python3 private_anisette_mac.py prepare
python3 private_anisette_mac.py serve
```

`prepare` takes the Mac's and the iPhone's addresses from the health-only Caddyfile already in `~/.continuum-anisette`, or
from `--mac-ip` and `--phone-ip`. It makes the device certificate authority and this iPhone's certificate (kept if
they're there already), the Caddyfile below, and one file: `~/.continuum-anisette/private-anisette-setup.json`.

AirDrop that file to the iPhone and save it in a-Shell. Then, in a-Shell:

```
python3 -m continuum_setup.private_anisette import
```

That checks the whole file, puts its four parts in Setup's folder, deletes the file (it holds the iPhone's key), and runs
`check`. A file with anything wrong in it changes nothing.

Afterwards, on the Mac:

```
python3 private_anisette_mac.py rest
```

`status` says which config runs. Tried end to end on this Mac, with a scratch folder and a separate port:
- `prepare` and `serve`, then Continuum's own `take`, `load` and `anisette.advertised` through `apple.Client` with the
  iPhone's certificate: client_info answered.
- Without the certificate: `CERTIFICATE_REQUIRED`.
- After `rest`: provisioning_session 403, client_info 200.
- The live Caddy was untouched throughout.

What the two commands do, by hand:

## On the Mac (once)

These commands were tried on macOS with its own `openssl` (LibreSSL 3.3.6) and Caddy 2.11.9. Keep `-sha256`: without it,
the certificates are signed with a hash Python refuses.

A certificate authority for devices, separate from Caddy's own, plus one certificate for the iPhone:

```
cd ~/.continuum-anisette
openssl ecparam -name prime256v1 -genkey -noout -out device-ca.key
openssl req -x509 -new -sha256 -key device-ca.key -out device-ca.pem -days 825 -subj "/CN=Continuum device CA" \
    -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign"
openssl ecparam -name prime256v1 -genkey -noout -out private-anisette-device.key
openssl req -new -sha256 -key private-anisette-device.key -subj "/CN=Continuum iPhone" -out device.csr
printf "basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=clientAuth\n" > device.ext
openssl x509 -req -sha256 -in device.csr -CA device-ca.pem -CAkey device-ca.key -CAcreateserial -days 825 \
    -extfile device.ext -out private-anisette-device.pem
```

`device-ca.key` never leaves the Mac. `private-anisette-device.key` goes only to the iPhone's Setup folder.

The Caddyfile for use (`Caddyfile.private-anisette`), with the Mac's address in place of `MAC_IP`:

```
{
    admin off
    auto_https disable_redirects
    skip_install_trust
    default_sni MAC_IP
    servers {
        strict_sni_host insecure_off
    }
    storage file_system "/Users/USER/.continuum-anisette/data"
}

https://MAC_IP:8443 {
    bind MAC_IP
    tls {
        client_auth {
            mode require_and_verify
            trust_pool file /Users/USER/.continuum-anisette/device-ca.pem
        }
    }
    @phoneGet {
        method GET
        path /v3/client_info /v3/provisioning_session
        expression {http.request.uri.query} == ""
    }
    @phonePost {
        method POST
        path /v3/get_headers
        expression {http.request.uri.query} == ""
    }
    handle @phoneGet {
        reverse_proxy 127.0.0.1:6971
    }
    handle @phonePost {
        reverse_proxy 127.0.0.1:6971
    }
    handle {
        respond 403
    }
}
```

Both global options are needed because the iPhone connects to an IP address, so it sends no server name (SNI):
- **`default_sni`** applies this site's certificate rules to those connections. Without it, Caddy refuses every
  request with 421.
- **`strict_sni_host insecure_off`** turns off Caddy's check that the Host matches the server name. That check guards
  against mixing sites with different client-certificate rules. This listener has exactly one site, and it requires a
  certificate for everything, so turning the check off opens nothing.

A `remote_ip` line with the iPhone's address may stay in both matchers as an extra layer. It isn't relied on.

Tested on loopback with the real backend:
- with the device certificate: `GET /v3/client_info` answered 200; `/` and `GET /v3/get_headers` got 403;
- without it: the handshake was refused (`CERTIFICATE_REQUIRED`).

Between uses, run the health-only file. It allows only `GET /v3/client_info` and never provisioning or headers.

## On the iPhone, in Setup's folder (`Documents/.continuum-setup`)

| File | What |
|---|---|
| `private-anisette.json` | `{"origin": "https://MAC_IP:8443", "ca_sha256": "…"}`. The origin must be written exactly like that, with a private IPv4 address and a port. |
| `private-anisette-ca.pem` | Caddy's root, `~/.continuum-anisette/data/pki/authorities/local/root.crt`. `ca_sha256` is `shasum -a 256` of this file. |
| `private-anisette-device.pem` | The iPhone's certificate. |
| `private-anisette-device.key` | Its key. |

Anything wrong stops with "Nothing was asked": another spelling of the origin, a name instead of an address, a public
address, a different CA file, or a missing device certificate.

## Before any real use

`PRIVATE_ANISETTE` stays off on this branch. A real `check` needs four things, and a sign-in through it needs every step
of the existing gates (#67, #68, #70, #72) on top:
1. Review of this change.
2. Pinned Mac CI on the exact head.
3. A disposable head that changes only that switch.
4. The owner's own yes.

Headers from this server don't show that an Apple sign-in will succeed.

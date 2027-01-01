# Transport qualification — independent Mac branch

## Evidence from source review

- Existing Setup pins BariStore 1.7.5 commit `068828d45fb95052b9afba6e83bc3da55b6a2e5e`; refer to `qualification/phase4_installer/baristore.json`. Reviewed its `device/session.py`, `device/rppairing.py` and `device/services.py` at that commit. `Session(record, where, identified=True)` uses a specified host/port, requires remote signature verification against the pairing peer public key, creates an ephemeral TLS-PSK CDTunnel and RSD session. `identified=False` is not an acceptable Mac wireless device-authentication substitute. Its default discovery/loopback route is designed for on-device use; don't substitute an IP override or bypass Setup's live switches. The existing Setup phone adapter uses AFC upload/readback then separate installation_proxy request, and its independent code identity readback is explicitly unimplemented.
- [libimobiledevice API](https://docs.libimobiledevice.org/libimobiledevice/latest/libimobiledevice_8h_ab7ebd0fd2ddada69423c9232a3bd81cb.html) supports separate USBMUX/network lookup flags. Combining them can select USB automatically, which is wrong for a reviewed wireless-only plan. [libusbmuxd protocol reference implementation](https://cgit.libimobiledevice.org/libusbmuxd.git/tree/src/libusbmuxd.c?h=2.0.1&id=090492d7dd0ee5b92ae6f814835ea2b8269265ac) documents plist DeviceList and connection types; our native presence probe uses only ListDevices. No external dependency installed or selected.
- AFC and installation_proxy are separate device services. Readback, then sending a request naming a staged path, does not itself provide an atomic compare-and-install primitive. For refresh an additional old-installed-identity race exists. The internal BoundDeviceChannel contract demands session and digest (and refresh previous-fingerprint) enforcement at dispatch; do not label either reviewed backend qualified merely because it can make the individual calls. Require a reviewed safety argument for staging ownership/exclusive mutation, or an actual supported atomic mechanism, and deliberate race tests.
- A Device Trial report is a controlled app self-report obtained through an authorized local read/export. It can compare exact disposable executable bytes, profile digest and continuity sentinel, but is not arbitrary installed-app inventory, device attestation or complete backup.

## Physical qualification gates still blocked

| Gate | Evidence needed |
| --- | --- |
| Exact USB | Owner-authorized read-only connected disposable device, exact hardware identity and paired session; verify locked/untrusted/multiple device cases and no alternate route. Select a reviewed backend with one USB-only route. |
| Exact wireless | Separate consent and authenticated pre-existing pairing record with device peer key, exact chosen endpoint or one network-only mux route, observed hardware identity from the authenticated session, cable removed, no fallback, locked/offline/reconnect evidence. No broad scanning, pairing, VPN change or private-key export without separate approval. |
| Signing/profiles | Approved existing developer identity, cryptographic key correspondence, pinned Apple CMS signer/anchor policy, authoritative DER profile, exact device/role entitlements, expiry and fresh validity/revocation evidence. Actual certificate-based iOS code signing and exact leaf readback. No automatic account mutations. |
| Stage / dispatch | Approved disposable candidate, independently compared staged bytes under an exclusive session and reviewed final-boundary substitution protection. Durable one-shot request, unknown outcome read-only reconciliation and no retry. |
| Installed identity | Independent readback of installed code/signature/profile for supported apps. Narrow controlled Device Trial evidence can be examined separately, not generalized. |
| In-place refresh | Same identity/version/artifact/entitlements, current expiry and renewed role profiles, independent backup/data sentinel readback, exact approved previous installed state at dispatch; demonstrate expiry extension and preserved test datum on actual device, interruptions and no resend. |

A host route-presence probe, compile, synthetic fixture or successful installation_proxy exit alone does not satisfy these gates. The Mac UI must not enable live installation or refresh before physical qualification. No change to installed Continuum or Claude's branch.

## Service message codec candidate

The Mac core now includes a bounded AFC stage/readback and installation_proxy one-shot message codec over an abstract session stream, with in-memory fixtures exercising both route labels. No native socket or pairing backend is registered for these operations. The simulated dispatch permit is not evidence of a real atomic device primitive; all physical gates above still apply.

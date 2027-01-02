# Mac account integration — supervised development trial

Base: #112 67226b188812af2d8fe38a2f88051c6559ea970a (includes physically qualified #107 fixture flow).
AccountEngine, AccountUI, AppleSignIn and tests copied byte-for-byte from #109
18068aac3f931f84252e65ce503e3aa325b05501. PrivateSignInServer.swift copied from
#114 c03dbed6e8411867ddd15a8fefaa6c37b2ca0cda. No agent branch modified.
No changes to Core, existing signer, certificate-transfer implementation or renewal dispatch rules.

New Mac Account tab is locked in standard builds. Explicit development build
flag CONTINUUM_ENABLE_MAC_ACCOUNT_TRIAL compiles the supervised account flow.
This is for the owner's **existing Sentinel** only: use the original IPA, local
certificate and old valid profile, select a device, match inputs and select
Get renewed profile from Account. The backend uses the shared AccountEngine,
attempt guard, AppleAccountPortal and v3 private server client. The local server
must already be running on the owner's Mac at a reviewed loopback port (default
6971 is an example, not a verified server). No public server, no phone mTLS identity
transfer. The local endpoint itself is HTTP on 127.0.0.1 and is not authenticated;
do not use a machine with untrusted local processes. Apple connections use HTTPS,
exact host allowlist, no redirects/cookies/cache; local websocket redirect behavior
must be tested on macOS before consent to any actual sign-in.

The password is entered into a native secure field on explicit Sign In, not
stored; sessions and machine identity are in memory for this first trial.
No certificate request or revocation controls, no App ID creation. Only a
fresh complete portal snapshot containing the reviewed existing App ID permits
a profile request. Resolve the hardware ID locally from the reviewed old
profile and selected route, never from a CoreDevice UUID. Reserve the old
profile digest in a private marker before fetching; no repeat of that digest,
even when the outcome is uncertain. Markers are not automatically removed.
Decode bounded new profile bytes, require later expiry, same team, exact
application identifier and device membership, and check with existing exact
Mac signing review (local certificate membership), then hand the profile to
Signing for explicit user adoption. No auto-sign/install/renew dispatch.
The existing renewal review remains authoritative for exact unchanged identity,
entitlements, data continuity, distinct profile and physical readback.

This is not the first-install/bootstrap path for arbitrary apps. Remaining:
new-user certificate and profile issuance flow, Mac persistent account/machine
identity integration (review existing shared session-store behavior rather than
copying credentials), #111 packaged phone payload, #115 Library and current
#102 updates integration, real wireless device trial, and generalized installer.
No actual server calls, credentials, profile downloads, signing or device work.

Qualification on Mac, before any live account approval:
- cd next; swift test --filter Account; swift test --filter AppleSignInTests;
  swift test --filter MacAccountTransportTests; full swift test with fixtures.
- swift build --product ContinuumNextMac; launch normal build, Account shows
  locked. Compile separately with -Xswiftc -DCONTINUUM_ENABLE_MAC_ACCOUNT_TRIAL
  (do not run with real credentials). Verify mock/local HTTP denial and websocket
  redirect behavior in a disposable fixture. Check profile mismatch/later-expiry,
  exact certificate/device binding, one-attempt marker and selected-route changes.
- Report exact commit and test outcomes; no live operations until explicit consent.

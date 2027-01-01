# Continuum for Mac — engineering foundation (experimental)

Independent of the iPhone patch series. This is original Swift/SwiftUI code, not a desktop port of LiveContainer or a copy of another signer's interface. The current experimental app has explicit local read-only tool/device-format and package inspection plus a disposable Device Trial report comparison tab. The domain core has offline provisioning, ad-hoc local signing, USB/wireless transfer and refresh fixture qualifications. Real Apple account sign-in, certificate-based signing, live device routes, pairing, installation and background refresh remain disabled. See [WORKFLOW.md](WORKFLOW.md) for CI and [Device Trial](Fixtures/DeviceTrial/README.md) for physical test prerequisites.

## Why now

The iPhone first-release critical path is repository browsing/management, guest import and launch through LiveContainer, standalone signing and installation, certificate and pairing-file handling, and honest diagnostics. Keep qualified manual refresh available; expanded automatic renewal and fallback routing are subsequent work. Free accounts still have expiring provisioning profiles. Do not defer the ability to recover/re-sign until after expiry.

## Prior art (documentation survey; not a source-level license or compatibility audit)

| Project | What to investigate | Decision for Continuum |
| --- | --- | --- |
| [Apple Xcode developer device tools](https://developer.apple.com/documentation/xcode) | devicectl and local development signing | First USB reference adapter; determine supported Xcode/iOS combinations and actual output schema on Mac before integration. No assumption it can provision arbitrary IPAs. |
| [AltStore / AltServer](https://github.com/altstoreio/AltStore) | account/session separation, device discovery, USB/Wi-Fi, signing and refresh | Study workflows; no automatic reuse of implementation. AltStore is AGPLv3 with additional licensing details; inspect every selected dependency. |
| [SideStore](https://sidestore.io/) | phone-only installation, anisette, pairing and expiry | Use as interoperability target; distinguish server info from usable fresh authentication data. |
| [iLoader](https://github.com/nab138/iloader) | modern bootstrap and device diagnostics, pairing export | Benchmark ease of setup and investigate exact pinned code/license before any reuse. |
| [idevice_pair](https://github.com/jkcoxson/idevice_pair) and [idevice](https://github.com/jkcoxson/idevice) | device transports and pairing | Candidate optional adapters; compare supported OS generations, record formats and failure cases. Verify license and API at selected revision. |
| [libimobiledevice](https://github.com/libimobiledevice/libimobiledevice) / [ideviceinstaller](https://github.com/libimobiledevice/ideviceinstaller) | mature device services and install coordination | Compare USB and inventory evidence; avoid promising all newer device services until exercised. Review license obligations per component. |
| [pymobiledevice3](https://github.com/doronz88/pymobiledevice3) | modern transport and developer-service diagnostics | Research and test harness candidate; not a default bundled runtime. |
| [Sideloadly FAQ](https://sideloadly.io/faq) | consumer install and USB/Wi-Fi refresh workflows | Product benchmark only; no copying proprietary code or UI. |
| [zsign](https://github.com/zhlynn/zsign) / [apple-platform-rs](https://github.com/indygreg/apple-platform-rs) | package signing and verification | Compare with macOS codesign on fixtures; signing alone is not account authentication or provisioning. No dependency selected or bundled. |
| [LiveContainer](https://github.com/LiveContainer/LiveContainer) | guest app signing, certificate handoff and app identity | Remains the phone host; validate interoperability with actual Continuum release, not a new container engine. |
| [Apple Keychain Services](https://developer.apple.com/documentation/security/keychain-services) | local credential/key storage | Prefer scoped Keychain items; no plain-text credential logs or shared pairing/key material by default. |

## Original architecture

- SwiftUI desktop interface, initially separate from the iPhone UI.
- Swift domain core for device identity, package and entitlement evidence, readiness, explicit user consent, operation IDs and outcome reconciliation. Facts unknown are not good. The small InstallReadiness type in this package is only the start of this; it is not an execution or consent gate.
- Device adapter: first supported USB inventory; distinguish device detected, trusted/paired, unlocked and service reachable. Wi-Fi later, with its own evidence.
- Package adapter: local IPA inspection, bounded extraction, bundle/extension IDs, entitlement diff, digest, provenance. Use approved libraries, not custom cryptography.
- Signing/provisioning boundary: validate exact team, certificate, private key correspondence, app IDs, devices and profiles; account calls explicit and separate from device installation. Learn from the Phase 4 lockout. No automatic revocation or blind authentication retry.
- Install coordinator: exact immutable reviewed plan bound to device, signed bytes and identity, durable dispatch record and re-read after an uncertain outcome. Do not treat a command exit code alone as proof. No implementation of a write route yet.
- Companion bridge: opt-in local connection, pairing-file transfer only to an authorized target, with explicit review; no account credentials or private signing keys sent by default.
- Later recovery: use the same coordinator and evidence for approved alternative transports; don't assume unattended availability.

## Gates and sequence

1. Mac-only toolchain probe: compile and execute on a supported Mac. Current provisional deployment target macOS 14; revisit after actual device-tool requirements are measured.
2. Read-only USB inventory: test trusted/untrusted, locked, unplugged, multiple devices, unsupported OS. Never automatically pair or mutate.
3. Local-only package inspection and comparison; test malicious archives, extensions and changed entitlements.
4. Compare signing backends with disposable fixtures; validate signature, profile and exact entitlements. Only then select and pin dependencies with license notices and source obligations.
5. Explicitly approved test-app provisioning/installation over USB, and verify installed identity and launch. Existing phone and account gates remain intact.
6. Separate disposable A→B update/backup evidence; test preservation, uncertain outcomes and reconnection. Never assume a Documents backup covers shared storage or keychain.
7. Test authorized pairing-file handoff and install of Continuum from Mac. Wi-Fi, scheduled refresh, Mac-assisted recovery and data transfer qualify separately.

## Build

On a Mac with Swift 5.9+ and Xcode available:
```sh
cd mac
swift test
swift run ContinuumMac
```
This is a SwiftPM development executable, not a distributed or notarized .app. No automatic tool probe at launch. Only the user can trigger it via Check tools. Apple Silicon hosted Mac CI compiles the executable and exercises offline core fixtures, including real ad-hoc signing and an iOS SDK-built disposable app. Interactive UI launch, actual device inventory/transport, Apple trust and real-key signing qualification remain unverified. Do not use the report-only tab as an install verdict.

## Open research

- Establish exact macOS/Xcode/iOS/tool support matrix against the owner's device.
- Inspect the pinned versions of adapter candidates, identify dependencies and license obligations before integration. Benchmark startup time, resident memory, install duration and diagnostic specificity with reproducible fixtures; no parallel heavy simulator workload on the owner's 8 GB Mac.
- Verify no app/account metadata enters logs, and model restart/late success/interruption.
- Evaluate whether local/private anisette is needed for a Mac workflow versus supported local development tooling; no credentials or live request experiments in the research phase.

## Desktop review bundle

The branch includes a native Install & refresh review tab in addition to Overview and Device trial. Build a local desktop-only preview on a Mac (use a new absolute output directory):

```sh
bash mac/build-review-app.sh "$HOME/Continuum-Mac-Review-0.1"
```

It produces `Continuum Review.app`, `Continuum-Review.zip` and a SHA-256 sidecar. The experimental app has a separate Mac bundle identifier, ad-hoc code signature only, and is not notarized or a production release. GitHub's hosted Mac workflow can upload the verified archive as a short-lived private-repo artifact; no actual launch, owner Mac install, Apple identity signing or iPhone actions are implied. Do not bypass macOS security settings. The local source build remains an alternative.

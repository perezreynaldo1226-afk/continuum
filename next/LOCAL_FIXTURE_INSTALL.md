# Local Sentinel self-update — first Connect slice (development only)

## Audit and scope

Based on #107 at aedb2a51f78596189d746fd2e7216036fdd60b61, without changing that branch or #99.
The existing shared InstallPlan, SigningIdentityRef, ProfileMetadata, InstallReceipt and DeviceRecord.Transport.local
are the interface. InstallPreflight remains the existing raw-IPA USB/network path; its metadata checks inform
this narrower one-part local-directory trial, which intentionally is not the general ConnectEngine.install API.

Prior Continuum work: #36 f039bfdeb9ff22dd9ab13c7cf439f0b3e806334f
(qualification/PHASE4_COMPUTER_FREE_INSTALL_RESEARCH.md, phase4_bootstrap/PairingAndCompatibility.swift,
SecureTransferProtocol.swift, BootstrapCoordinator.swift) has validated pairing metadata, verified-device
adapter seam and durable intent/recovery policies; it's not a live on-device installer. #107's
SentinelTrialJournal already demonstrates durable mkdir/write/fsync intent and later fixture reconciliation.
The new journal uses that pattern only for this one local trial, not the Mac journal's reinstallation
chain. No old-pipeline or upstream source copied. Generic queue/account/publisher trust are not reimplemented.

## Actual transport selection to qualify next

Reference: https://docs.sidestore.io/docs/installation/prerequisites (local VPN used during installation and refresh)
and https://github.com/nab138/iloader (initial pairing and certificate setup).
Our existing baseline pins RemotePairingKit e3f70d16c0c551540a533a39d540e78e5b0a60a8 and minimuxer f7799c48a95a09ec4c94a8df58b0a55e0d8bb2bb
for the legacy project; that is not permission to vendor those binaries in Next. Candidate standalone
protocol libraries include https://github.com/jkcoxson/idevice (MIT listed publicly, developing API) and
https://github.com/mahee96/RemotePairingKit (remote pairing/tunnel component, not by itself an installer).
The initial path is existing owner-consented pairing plus LocalDevVPN to a paired local device service.
Before selecting a dependency, verify the exact source commit, license/dependency notices, on-device arm64
build support, and the authenticated read-only target-identification operation on the current OS. No
network probing, pairing credential copy, source dependency import or device action has occurred in this slice.
VPN presence is not authenticated service access. No exploit, unsigned installation, dynamic bypass or
private entitlement is part of this plan.

## Interface for Claude

The initial trial now requires importer-capable Sentinel 1.2/build 3 as the bootstrap and 1.3/build 4 as the phone-signed replacement. The prior 1.1/build 2 installation has no identity receiver; do not reuse a version/build for different bytes. Use original identifier
org.continuum.next.sentinel, one root part, same team-derived installed ID, same exact currently valid
profile bytes (a later expiry is a separate renewal), owner-selected target, and app-private staging.

- Signing supplies LocalFixtureCandidate(plan:app:executableSHA256:profileSHA256:).
- Fill existing InstallPlan with mode native, replacesExisting true, transport local, prior device,
  exact identity reference, matching root part and profile metadata, original IPA digest, and
  signedPackage = LocalBundleFingerprint.read(app:in:). Here signedPackage refers to the explicit
  continuum-local-bundle-v1 directory fingerprint, NOT a raw IPA hash. That fingerprint is domain-separated,
  includes path/mode/length/bytes and refuses links, special files and oversized trees. The private stage must
  be exclusively owned by the host; this is not a race-proof hash of an adversarial mutable directory.
- LocalFixtureSignatureVerifier must verify the signature/seals and exact certificate/profile/device
  membership with the shared SigningEngine. It must not report success merely from Info.plist or a signature
  claim. The coordinator independently checks bundle identifier/version/build, hashes of signed executable
  and profile bytes, and fingerprint. Do not ship a mock verifier.
- LocalFixtureTransport.authenticated probe is expressed as probe(device:identifier:). A real driver must
  authenticate the paired connection, check a stable target identity exactly, return the current installed
  development app version/build, and reauthenticate that target immediately before dispatch. The transport receives the exact reviewed `expectedFingerprint` and compares it before opening and after authenticated lookup; the
  signed directory is installed in place, no delete/fallback/retry. Cancellation before reservation refuses the request; after reservation no automatic retry. PairedLocalFixtureTransport now implements this coordinator-facing adapter, opening a fresh session, verifying actual peer and fixture before dispatch, and consuming the attempt even on connection failure. A real protocol-library bridge (LocalPairedSessionFactory) is still required.
- LocalFixtureEvidenceReader reads the current Sentinel's own evidence (same JSON fields as the Mac fixture).
  The coordinator takes an explicit, short-lived review plus owner confirmation, rechecks before dispatch,
  reserves a one-shot durable intent (device+installed ID), and returns unknown even if dispatch returns
  normally. Relaunch 1.3, then reconcile with the same identifier, new executable/profile hashes and unchanged
  UUID token/increased count. A matching fixture report yields a controlled InstallReceipt.confirmed; no
  independent device-wide signature or profile-expiry certification; profileExpiry remains nil.
- No generic install API, background scheduling, automatic release promotion, or second local trial is
  enabled. A reservation is intentionally never deleted; retry after uncertain state is not supported.
  A later reviewed slice will extend the existing lifecycle journal when this single self-update is proven.

The first Mac run should compile and run: cd next && swift test --filter LocalFixtureInstallTests.
Tests use only inert byte arrays, temporary files and injected mock driver/verifier/evidence. They are not
signed packages, Apple account or device qualification. Full swift test and iOS Simulator host integration follow.

## Shared files and transport adapter follow-up

- `ContinuumCore/LocalFixtureCandidate.swift` contains the existing candidate and verifier contracts and the explicit bootstrap/update version constants. `ContinuumCore/LocalBundleFingerprint.swift` is moved unchanged except the self-import. #99 can take these two exact files without a dependency on ConnectEngine. No changes to existing Contracts.swift.
- The new paired-session factory interface is intentionally lower level than LocalFixtureTransport: open an owner-configured session, obtain actual authenticated peer identity, look up only the selected Sentinel, submit one in-place replacement, close. No actual protocol library is linked in this revision. Do not use a mock as a live provider. Use the same stable device identifier from authenticated session and profile membership; do not compare a Mac CoreDevice UUID to a profile UDID.
- LocalSentinelEvidenceReader is a concrete local reader for the existing #107 Sentinel evidence format. It checks actual bundle version/identifier, bounded regular file and exact fields. #99's Sentinel source at the time of review writes only sentinel.json; reuse #107's writeEvidence implementation and preserve sentinel.json/token when adding the importer/updater. No arbitrary container read.
- Candidate transport dependency: idevice Rust library (MIT, https://github.com/jkcoxson/idevice, https://docs.rs/crate/idevice/0.1.63/source/Cargo.toml) exposes installation proxy/AFC and connection APIs; the current public docs describe directory upload and upgrade helpers. Evaluate exact version/source/checksum and license closure, especially the corresponding iOS FFI and actual paired local route support; do not assume latest-doc APIs exist in 0.1.63. The legacy minimuxer repo (https://github.com/jkcoxson/minimuxer) lists AGPL-3.0; avoid linking it without reviewing license obligations. This is a dependency decision to qualify, not an imported/pinned dependency or proof of connection. No network probes or real pairing.
- Offline tests: `swift test --filter LocalFixtureInstallTests`, `swift test --filter PairedLocalFixtureTransportTests`, then full suite; transport doubles test wrong peer, reauthentication, cleanup and uncertain dispatch; no real installs. Actual protocol bridge and physical device evidence remain prerequisites.

## Native bridge experiment

A separate candidate is now in `next/Native/LocalDeviceBridge` with an explicit exact idevice Git revision and conditional Swift wrapper `PinnedLockdownSession.swift`. Read-only mode is the default; experimental Upgrade support requires the Rust `sentinel-upgrade` feature, disabled by default. Normal SwiftPM builds do not import or link the bridge. See the bridge README for the inspected TLS/remote-pairing/staging findings and exact qualification limits. No native build/connection has been proven. Modern RPPairing requires explicit authenticated peer binding before the bridge can replace its certificate-pinned lockdown path; never fallback to new pairing or a weaker identity check.

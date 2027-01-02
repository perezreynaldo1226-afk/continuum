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

The initial test is only Sentinel 1.1/build 2 to 1.2/build 3. Use original identifier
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
  development app version/build, and reauthenticate that target immediately before dispatch. The transport
  installs the signed directory in place; no delete/fallback/retry. No concrete driver is supplied in this slice.
- LocalFixtureEvidenceReader reads the current Sentinel's own evidence (same JSON fields as the Mac fixture).
  The coordinator takes an explicit, short-lived review plus owner confirmation, rechecks before dispatch,
  reserves a one-shot durable intent (device+installed ID), and returns unknown even if dispatch returns
  normally. Relaunch 1.2, then reconcile with the same identifier, new executable/profile hashes and unchanged
  UUID token/increased count. A matching fixture report yields a controlled InstallReceipt.confirmed; no
  independent device-wide signature or profile-expiry certification; profileExpiry remains nil.
- No generic install API, background scheduling, automatic release promotion, or second local trial is
  enabled. A reservation is intentionally never deleted; retry after uncertain state is not supported.
  A later reviewed slice will extend the existing lifecycle journal when this single self-update is proven.

The first Mac run should compile and run: cd next && swift test --filter LocalFixtureInstallTests.
Tests use only inert byte arrays, temporary files and injected mock driver/verifier/evidence. They are not
signed packages, Apple account or device qualification. Full swift test and iOS Simulator host integration follow.

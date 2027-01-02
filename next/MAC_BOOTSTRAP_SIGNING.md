# Continuum-specific bootstrap signing — development source only

Stacked on #117 d0f828b. Shared Mac signer (codesign implementation already
qualified for Sentinel) gets an optional entitlement policy. Existing callers
default to the previous policy unchanged. New policy is restricted to the
single original org.continuum.next root (frameworks may be present), exact
team-suffixed installed identifier, development profile, and Claude's #99
own group plus hosted.1...16. A same-team wildcard grant permits the concrete
groups; no wildcard is emitted, extra granted capabilities are not copied, and
the exact ordered groups and complete entitlement dictionary are read back.
No change to the shared claims reader's conservative wildcard policy.
Two tests in SignerTests exercise policy and synthetic code-signature readback
with RecordingTool (not real signatures).

The Mac bundle script records whether the exact pinned iOS source entitlement
file declares that precise template. A missing/other template still permits
inspection but blocks signing. This flag is local development integrity only,
not evidence hosted code is isolated. No assumption that a future app revision
has no other entitlement requirements. Review the actual iOS source pin before
using the policy.

Copied the shared #99 4509c34 DER/ProfileEnvelope code unchanged; bootstrap
opens profiles through that stricter CMS signature/digest and named signer
system-trust reader. Note its system-trust chain + signer common-name checks
are not independently pinned Apple-root verification: profile trust and signer
certificate checks must be reviewed/qualified before actual signing. Existing
Sentinel Profile.decode unchanged. Uses the existing Apple code-signing trust
policy for the selected development cert, no network fetch.

Setup's separately compiled CONTINUUM_ENABLE_BOOTSTRAP_SIGNING_TRIAL
controls are hidden in standard builds. Explicitly review a supplied existing
profile against the prepared source, same local cert, exact profile device
membership and absence of exact new Continuum identifier on a USB candidate.
Signing requires separate confirmation, recent review, fresh local verification,
private source copy, actual pinned build, shared signing pipeline, strict archive
unpack/readback (including concrete groups and leaf certificate requirement for
each reported part), and new private output directory. No signing occurs in
development. A signed result may be rechecked for first-install target with
authenticated profile and fresh device lookup. The existing bounded Connect
install command is wired in source behind both signing and separate install flags,
a fresh review, typed INSTALL CONTINUUM, independent available-slot confirmation,
final no-existing-app check and exclusive fsynced attempt marker. No UI caller
or slot-proof provider is wired, so no user can dispatch from Setup yet. Inventory
readback after dispatch is observational only; no success or data claim. Existing old Continuum must remain
untouched; no replacement, deletion, register device, new cert or App ID.
Account-driven acquisition of the first Continuum profile, actual available
app slot, qualified combined app source, and actual physical dispatch/reconciliation remain outstanding. No key or account session transferred into hosted Continuum.

Mac qualification before any live approval:
- swift test --filter SignerTests, MacBootstrapWorkflowTests, BundledPhoneArtifactTests, MacBootstrapInstallReservationTests;
  full swift test with fixtures, normal Mac app build and launch.
- Compile separate flagged build -Xswiftc -DCONTINUUM_ENABLE_BOOTSTRAP_SIGNING_TRIAL
  and a separate compile with both signing and -DCONTINUUM_ENABLE_BOOTSTRAP_INSTALL_TRIAL, without running real credential/device/signing/install controls. Test policy with fake
  signatures and disposable profile fixtures, and validate codesign certificate
  requirement syntax with explicitly approved disposable identity only.
- Review exact source-template flag on pinned unsigned bundle (including missing,
  malformed, 16-group and 17-group cases). No install or production signing.

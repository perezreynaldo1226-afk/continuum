# First-install recovery and supervised Setup interface

Stacked on #120. Fix successful App ID creation reaching the post-registration
check with an unsettled ledger request: a strictly newer, complete portal
snapshot containing the exact identifier may settle just this request if no
unrelated same-team request is pending. Absence is never treated as success.

Separate fsynced immutable registration and profile-dispatch reservations.
Old empty #120 markers cannot prove which phase ran, so they remain locked.
An interrupted v2 registration can resume with explicit profile-only consent
only if the exact ID is now listed, the original profile dispatch is not
reserved, and the same fresh certificate/device/account checks pass.
No repeated registration; no repeat profile request after dispatch reservation.
A profile that passed the full existing review is cached privately, scoped
by team/app, exact build pin, local certificate fingerprint and selected device.
Private file/dir, bounded read, exclusive no-replace publication and fsync.
Profile contains device identifiers and public certificates, no password,
session token or private key. The user is informed before requesting it.
Restore requires a newly prepared exact source and full local profile review;
no Apple network request. An expired, missing or corrupt cached profile after
a reserved profile dispatch still needs manual reconciliation. No automatic
cache deletion or overwrite. A failed cache write may need manual recovery.
Signed archives are not auto-reused across restarts; local re-sign requires
fresh review and separate owner consent.

Setup now has a first-install interface only when three flags are compiled:
CONTINUUM_ENABLE_BOOTSTRAP_SIGNING_TRIAL,
CONTINUUM_ENABLE_BOOTSTRAP_INSTALL_TRIAL, and
CONTINUUM_ENABLE_BOOTSTRAP_OWNER_SLOT_TRIAL. Last flag is an additional
supervised-trial gate, not evidence of a free slot. No automatic way to prove
available development slots is established; the user must independently
verify a free slot, then type SLOT VERIFIED and INSTALL CONTINUUM, with a
fresh archive/target review. Unknown means stop. Existing exact install
adapter still enforces fresh review, readback, absence, exclusive attempt
reservation and no retry. The UI never claims launch/installed bytes or
profile expiry from a tool result; previous reserved attempts can be observed
read-only even after restart. An absent/mismatched app remains uncertain.

Qualification before asking owner to test: Swift tests
MacBootstrapRecoveryTests, MacBootstrapProvisioningTests,
MacBootstrapInstallReservationTests, then full suite; build normal and compile
account/signing/install/owner-slot flags together (no execution of live steps).
Review profile cache permissions, pre/post crash cases, reconciliation, and
the exact integrated iOS build. Independent slot source and physical install
remain unproven. Existing CMS system-trust caveat applies. No live Apple,
device, private key, signing, install or release actions taken here.

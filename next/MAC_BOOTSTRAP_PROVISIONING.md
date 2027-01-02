# Mac first-profile acquisition (development only)

Stacked on #118. Account and signing trial flags must both be compiled;
normal app cannot request first profiles. Setup prepares the exact bundled
unsigned root, Account checks the existing development certificate's public
DER against the selected team's certificate list and resolves the USB device
against its registered hardware UDID. No device registration or certificate
creation, revocation, private-key export, or Xcode provisioning workflow.
App ID list must be present and structurally complete; free-team capacity uses
the existing count-based estimate (not an independent Apple quota guarantee).
A paid-team unknown quota blocks a new ID. Exact app absence and local
certificate trust are checked using existing Mac preflight.

Explicit review shows the identifier and whether one App ID may be consumed.
Recheck scope, selection, consent age, exact certificate, hardware and missing
IDs before dispatch; reserve once per team/app in an exclusive fsynced marker.
Reuse shared AccountEngine App ID ledger for the single optional registration;
recheck the account before fetching. If a response is uncertain or a later
step fails, no automatic retry, even after restart; registration may have
succeeded. Manual reconciliation of reservation is still required and not
implemented in this UI. No other identifiers or account changes.

Profile bytes stay in memory and go through the same authenticated CMS,
entitlement, local identity and device review as a manually selected profile.
The existing system-trust CMS limitation in #118 remains. Successful local
review returns to Setup; refresh review locally without fetching again.
Separate signing and install gates remain, and no active-slot proof or
physical install is claimed. No certificate transfer into hosted Continuum.

Mac qualification: run swift test --filter CoreDeviceInventoryTests,
AppleDeveloperServicesTests, MacBootstrapProvisioningTests, then full suite;
build normal app and compile combined
-Xswiftc -DCONTINUUM_ENABLE_MAC_ACCOUNT_TRIAL
-Xswiftc -DCONTINUUM_ENABLE_BOOTSTRAP_SIGNING_TRIAL
without running live account or signing controls. Review fake portal malformed
list behavior, fresh consent, reservation and Setup navigation. No new
production credentials, profiles, signed artifacts or device operations.

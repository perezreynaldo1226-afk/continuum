# One-time identity handoff (development only)

The owner selected one shared Apple Development identity, transferred once from
the Mac to the phone. The phone retains its own device-only keychain copy.
No new certificate, account sign-in, revocation, provisioning change, automatic
transfer, or certificate export occurs merely by building this code.

## Recipient contract for the Sentinel bootstrap

The installed Sentinel 1.1 used in the physical update trial has no recipient.
Agree a distinct importer-capable bootstrap build before attempting transfer.
Coordinate the later self-update version with the local install coordinator
(PR #110); do not reuse a version/build with different bytes.

1. The owner opens the recipient UI on the verified development fixture.
   Generate a fresh random UUID and 32-byte challenge. Save
   `IdentityHandoffRequest` to `Documents/continuum-handoff-request.json`.
   Use default Foundation JSON date/base64 encoding. Bind the request to the
   exact installed bundle ID, expected certificate SHA-1 and embedded profile
   SHA-256. Expire within 5 minutes. Do not accept requests for other identities.
2. On Mac, create `MacCertificateHandoff(review:device:)` from the signing
   review of that exact installed fixture. Its review verifies the current
   USB route and existing Sentinel evidence journal before reading the request.
   Display the device, identity, profile, request expiry and consent that a
   copy of the private key will live on the phone. Require literal TRANSFER.
3. Confirm revalidates the exact request and reserves an attempt before exporting
   exactly one local RSA identity using Security.framework. The encrypted
   PKCS#12 travels via CoreDevice to the request-specific Documents filename.
   A random 128-bit passphrase (32 lowercase hex characters) is displayed
   separately; never put it in a file, log, clipboard automatically, command
   line or receipt. No automatic copy retry, including uncertain tool outcomes.
   Delete the private temporary Mac staging folder; surface cleanup uncertainty.
4. Recipient checks active request, expiry, filename, payload size/fingerprint,
   exact certificate and RSA identity count, imports with owner-entered code,
   verifies device-only storage and key possession, removes encrypted staging.
   Consume the request even on failure and never automatically retry import.
   Ensure staged data is excluded from backup and removed on expiry/failure;
   no permanent PKCS#12/passphrase. Do not overwrite a different local identity.
5. Once successful, write `IdentityHandoffReceipt` to the request-specific
   receipt filename. Sign `proofMessage(for:)` using the imported RSA key,
   PKCS#1 v1.5 SHA-256. Mac verifies the signature against the original leaf
   certificate and exact staged digest. Storage/deletion flags are receiver
   assertions, not hardware attestation. No receipt means unverified.

## Limits

- Mac backend only, no UI wiring or receiver changes in this branch.
- Receipt verification is session-only; a durable reservation prevents replay
  of that request after restart. An interrupted attempt requires inspection
  before the owner initiates a new request.
- The production Apple Security PKCS#12 export format is selected by the OS.
  Prior iOS fixture import used 3DES/SHA-1; Mac-generated compatibility must
  be checked with disposable fixture identities before any actual export.
  Do not weaken the recipient's identity checks or silently substitute algorithms.
- CoreDevice file copy must be validated on the actual Xcode/device combination.
  A reported copy is not import proof. The current bounded process caps command
  output, not remote file size; JSON is bounded on local read.
- No automatic retries, production rollout, or real transfer is approved.
  No new app is installed by this code.
- Run `cd next && swift test --filter MacCertificateHandoffTests` and full suite
  on macOS. Tests use inert data and mock channels; do not exercise actual
  keychain export or devices. Peer review and separate live approval required.

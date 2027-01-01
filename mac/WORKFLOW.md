# Install and signing workflow (design; only the offline parts are built)

One path for every install or update. Each step names the code that does it, or **not built**. The rules come from
`ENGINEERING_RESEARCH.md` §7 and the existing Setup. Nothing here contacts a device or an account until that step is
qualified and the owner approves it.

| # | Step | What it establishes | Code |
| --- | --- | --- | --- |
| 1 | Choose a package | Metadata inspection: bundle, parts, versions, executables, SHA-256, every entry's CRC-32, and what each program's signature claims (kind, identifier, team, cdhash per slice, entitlements). Claims, not verification. The file is only read; nothing is extracted. | `PackageInspection`, `CodeSignatureReader` (built) |
| 2 | Choose the iPhone | One exact device, chosen from Apple's device list, never "the first one" | `DeviceInventory` (format to be qualified on one authorized USB run) |
| 3 | Read the iPhone | What is installed now (for an update: the same app, team and groups) | **not built** (CoreDevice app list, to qualify) |
| 4 | Read the account | Certificates and whether each one's key is here, App IDs left, device registered | `AccountPlanning`, `SigningKeyCheck` (built); backend **not built** |
| 5 | Plan | `InstallPlan`: kind, device, app, version, package / signer / profile digests, optional exact entitlement policy, budget, what was there before | `InstallPlan` (built) |
| 6 | Sign | On a private staged snapshot whose digest matches step 1, extracted and validated by the reviewed signing adapter (proven ZIP and signing code, not this reader). Inside-out, with the planned identity, profile and entitlements; the signed bytes then read back and checked. | **not built**; the reference is Setup's `package.sign` / `verify.py` |
| 7 | Review and yes | The owner sees the plan, including the signed digest, and agrees to that digest once | `OperationRecord.authorize` (built) |
| 8 | Stage | Upload; the bytes on the iPhone read back equal the signed ones | `InstallAdapter.stageAndVerify` (protocol; **not built**) |
| 9 | Send once | A separate nonblocking cross-process execution lease spans staging, dispatch, and reconciliation. The claim and `dispatchRecorded` are written under the journal's lock, from the record on disk; a stale copy is refused. The record is synced to disk first. The request is never repeated, and a crash leaves it to be looked at, not resent. | `OperationCoordinator.run` (built) |
| 10 | Settle | Only a fresh read of the iPhone counts. Anything unclear stays `unresolved` and blocks new operations. | `OperationCoordinator.settle` (built) |
| 11 | Open | The owner opens the app. That shows it opens at that moment, nothing more. | owner |

**Updates** (step 3 onward):
- Same identifier, team, groups and certificate as the copy that is there, and a strictly newer version.
- The app's data is not promised. The update trial measures it for a one-part test app only.
- A backup (`BACKUP.md`) comes first and has its stated limits.
- The Mac adds no second update policy: it follows Setup's.

**Never as a shortcut:**
- Revoking a certificate, deleting an app or profile, or registering a device.
- Removing an extension or permission, or changing an identifier.
- Resending after an unclear answer.

Each of these is a separate decision with its own words on screen. `AccountPlanning` never suggests them.

**Errors** keep their phase and are shown in plain words, never as a raw identifier. The research's failure tables (§5–6) map to these states:
- refused by iOS before any change → `refused`;
- a lost reply → `awaitingEvidence`;
- a read that doesn't match → `unresolved`.

**Offline profile matching (candidate):** `ProfileClaims` reads a decoded development profile and checks exact app/team/device, certificate fingerprint, expiry, and entitlement coverage. `ProfileDecoder` defines the bounded system CMS command with an injected runner; no live caller. Decoding and matching are not CMS trust, and the matcher deliberately refuses wildcard expansion. Tests are synthetic, not evidence of Apple profile validity.

**Offline signing rehearsal (candidate):** `SigningRehearsal` accepts only small, flat, one-part fixtures and a mock byte-to-byte adapter. It snapshots and matches the original digest and planned bundle/version/build before calling the adapter, independently reads back the candidate, refuses changes to non-signing resources, and matches the embedded profile digest. A matching result explicitly has `signatureVerified == false` and `installEligible == false`; it cannot turn into an authorized plan. This is not a signer, a code equivalence proof, CMS trust, or a production staged extraction. The eight fixture tests cover positive mock flow, wrong input, pre-signed plan, no-op, resource mutations, bundle/profile mismatches, unsupported nesting/extra code, and failures. No real IPA output is produced; no UI or coordinator uses this path.

**Private staged code check (candidate):** `StagedCodeCheck` binds a small flat candidate to the exact signed-IPA digest, bundle identity and profile digest from the plan. It materializes only explicitly admitted regular files in a disposable 0700 directory, verifies the complete byte/permission/entry inventory before and after invoking the fixed bounded `/usr/bin/codesign --verify --strict --all-architectures` command, and removes the staging directory on normal returns and errors. Injected runner results are marked simulated; a successful system check still has `installEligible == false`. It is deliberately not a production extraction adapter; it does not prove the code is equivalent to the original, authenticate the profile CMS, match the signing leaf or validate entitlements against policy. No device/account or signing operations. Same-UID interference and process death are outside this temporary-directory guarantee. Eight tests cover plan and profile mismatches, unsupported layout, command classification, mutations and cleanup, including a real-tool negative fixture; Mac execution pending.

**Exact identity qualification (candidate):** `SigningPolicy` binds the expected team, full application identifier and SHA-256 of the exact reviewed entitlement plist into the install-plan digest. Nil remains compatible with legacy/mock records but cannot pass `probeIdentity`. After the same private staged code check, the new narrow path refuses universal or non-arm64 code, compares the CMS signature's parsed identifier/team/entitlements, and uses bounded `codesign --display` to extract leaf certificate 0, identifier/team and actual XML entitlements. The leaf DER must parse as a certificate and match the planned SHA-256 exactly; both entitlement views must match the reviewed plist, including value types (boolean is not number), dictionary keys, and array order. `ProfileClaims` now uses typed equality for non-group values too. Rechecks the staged byte inventory after the display operation; no UI/signing/account/device call, no installation eligibility. Eight new synthetic matcher tests plus regressions for profile bool/number substitution and the basic probe not claiming identity. The system command syntax is based on [Apple TN3161](https://developer.apple.com/documentation/technotes/tn3161-inside-code-signing-certificates) and `codesign(1)`; it still needs qualification on macOS. No Apple profile CMS trust or proof of original code equivalence yet.

**Pinned profile CMS qualification (candidate):** `ProfileTrustProbe` binds the raw profile hash and exact requested entitlement bytes to the plan, then uses Security.framework CMSDecoder to refuse detached, encrypted, malformed or multiple-signer payloads, authenticate the signed content and check the externally supplied signer fingerprint. Its trust object is constrained to an independently supplied explicit anchor, with network certificate fetching disabled and the verification date fixed for a fixture. It matches the enclosed readable plist against exact certificate, team/app ID, requested entitlements, a supplied device-reference binding and at least 24 hours remaining. No production Apple signer pins are shipped or inferred from a profile; no live device mapping or fresh revocation claim. Apple [TN3125](https://developer.apple.com/documentation/technotes/tn3125-inside-code-signing-provisioning-profiles) explains the authoritative DER payload; it is not verified here, so the report is never install-eligible. Seven tests use a real synthetic OpenSSL-produced CMS signed by a disposable CA (public fixture only, keys destroyed), independently checked with OpenSSL on Linux. Security.framework execution and Swift compile still pending on Mac.

**Next:** compile and run these tests on macOS, including a real positive signed disposable fixture and real-package signature claims regressions. Qualify Apple-specific trust anchors/signer policy, authoritative DER profile semantics, true device linkage and live revocation/validity evidence, then a reviewed production extraction adapter with complete nested-code coverage and crash cleanup. Only then consider authorized local signing. The signing and device paths remain disabled. A two-coordinator/two-process crash rehearsal still needs a Mac test; the current regression checks a second coordinator in-flight and a separate process contending for the actual lease file.

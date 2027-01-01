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
| 5 | Plan | `InstallPlan`: kind, device, app, version, package / signer / profile digests, budget, what was there before | `InstallPlan` (built) |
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

**Offline profile matching (candidate):** `ProfileClaims` reads a decoded development profile and checks exact app/team/device, certificate fingerprint, expiry, and entitlement coverage. `ProfileDecoder` defines the bounded system CMS command with an injected runner; no live caller. Decoding and matching are not CMS trust, and the matcher deliberately refuses wildcard expansion. Tests are synthetic, not evidence of Apple profile validity.\n\n**Offline signing rehearsal (candidate):** `SigningRehearsal` accepts only small, flat, one-part fixtures and a mock byte-to-byte adapter. It snapshots and matches the original digest and planned bundle/version/build before calling the adapter, independently reads back the candidate, refuses changes to non-signing resources, and matches the embedded profile digest. A matching result explicitly has `signatureVerified == false` and `installEligible == false`; it cannot turn into an authorized plan. This is not a signer, a code equivalence proof, CMS trust, or a production staged extraction. The eight fixture tests cover positive mock flow, wrong input, pre-signed plan, no-op, resource mutations, bundle/profile mismatches, unsupported nesting/extra code, and failures. No real IPA output is produced; no UI or coordinator uses this path.

**Next:** compile and run these tests on macOS, including real-package signature claims regressions. Build a private on-disk staging/extraction adapter and independent system signature verification (exact certificate leaf, CMS/profile trust, entitlement equality, all nested code and sealed resources, byte readback); only then consider adding authorized local signing. The signing and device paths remain disabled. A two-coordinator/two-process crash rehearsal still needs a Mac test; the current regression checks a second coordinator in-flight and a separate process contending for the actual lease file.

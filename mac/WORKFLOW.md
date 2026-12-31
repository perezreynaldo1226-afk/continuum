# Install and signing workflow (design; only the offline parts are built)

One path for every install or update. Each step names the code that does it, or **not built**. The rules come from
`ENGINEERING_RESEARCH.md` §7 and the existing Setup. Nothing here contacts a device or an account until that step is
qualified and the owner approves it.

| # | Step | What it establishes | Code |
| --- | --- | --- | --- |
| 1 | Choose a package | Bundle, parts, versions, executables, SHA-256. The file is only read. | `PackageInspection` (built) |
| 2 | Choose the iPhone | One exact device, chosen from Apple's device list, never "the first one" | `DeviceInventory` (format to be qualified on one authorized USB run) |
| 3 | Read the iPhone | What is installed now (for an update: the same app, team and groups) | **not built** (CoreDevice app list, to qualify) |
| 4 | Read the account | Certificates and whether each one's key is here, App IDs left, device registered | `AccountPlanning`, `SigningKeyCheck` (built); backend **not built** |
| 5 | Plan | `InstallPlan`: kind, device, app, version, package / signer / profile digests, budget, what was there before | `InstallPlan` (built) |
| 6 | Sign | Inside-out, with the planned identity, profile and entitlements. The signed bytes are then read back and checked. | **not built**; the reference is Setup's `package.sign` / `verify.py` |
| 7 | Review and yes | The owner sees the plan, including the signed digest, and agrees to that digest once | `OperationRecord.authorize` (built) |
| 8 | Stage | Upload; the bytes on the iPhone read back equal the signed ones | `InstallAdapter.stageAndVerify` (protocol; **not built**) |
| 9 | Send once | `dispatchRecorded` is on disk first. The request is never repeated. | `OperationCoordinator.run` (built) |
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

**Next to build, offline:** signature and profile reading for step 6's checks (`codesign -d`, CMS profile decode), compared against Setup's verifier on the real candidate.

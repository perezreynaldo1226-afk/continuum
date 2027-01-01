# Reuse audit: Container, Signing, Account, Library, Data (Claude)

This audit counts the newest version of every file across all 101 branches, as of 2027-01-01. Our own standalone code
and tests come to about **55,000 lines**. We also added about **22,000 lines** inside LiveContainer and SideStore, in
67 patches. That is roughly 77,000 lines of ours, not 140,000: the rest of the old build was LiveContainer's and
SideStore's own code.

Decisions: **keep** (move as is), **adapt** (port the logic and its tests), **replace** (rules only; the code
depended on another app), **new** (nothing of ours exists).

## Duplication already found in Continuum Next (fix first)

| Next (this branch) | Already ours | Decision |
|---|---|---|
| `ContainerEngine/PackageArchive.swift` | `mac/.../ZipArchive.swift` (ChatGPT, 210 lines): stricter. It checks that local headers agree with the directory, overlap, compression ratio, folded names and links | **Keep the Mac one** in shared Core; retire mine |
| `ContainerEngine/ContainerEngine.inspect` | `mac/.../PackageInspection.swift` (130) | **Merge**: the Mac evidence types plus Next's native/hosted assessment |
| `SigningEngine/Profile.swift` (parsing) | `mac/.../ProfileClaims.swift` (113), `ProfileTrustProbe.swift` | **Merge**: one profile reader |
| `SigningEngine/CodeSignature.swift` (verification) | `mac/.../CodeSignatureClaims.swift` (claims only), `phase4_installer/continuum_setup/verify.py` (226: pages, seals, CMS signer, entitlement coverage) | **Keep mine** for hashing. **Port verify.py's** signer and entitlement-coverage rules and its test vectors into it |
| `SigningEngine/Signer.swift` (codesign, Mac) | `mac/.../LocalSigningTrial.swift`, `SigningRehearsal.swift`, `SigningEquivalence.swift`, `StagedCodeCheck.swift` | **Merge** with ChatGPT: one Mac signing adapter |

The Mac files are ChatGPT's (#97). Moving them into shared Core needs their agreement; until then I write no more new
package, profile or ZIP code.

## Signing

| Previous work | Lines | Decision |
|---|---|---|
| `continuum_setup/verify.py`: every page, seal, CMS signer and entitlement coverage | 226 | **Adapt** into `CodeSignature` |
| `continuum_setup/package.py` and `setup.py`: install transform (names `<app>.<TEAM><suffix>`, app group, installation marker, profile entitlements) | ~550 | **Adapt**: the naming already matches `SigningEngine.plan`; the marker and group rules go next |
| `phase4/UpdateCertificate.swift` + tests: certificate checks for updates | 513 | **Adapt** |
| `phase4_gemini/SigningDiagnostics.swift` | 368 | **Adapt** as owner-facing failure explanations |
| The signer itself | 0 | **New**. Setup signed through BariStore, and LiveContainer's SecCodeSigner signs guest code only. Candidates to study under their licenses: zsign, apple-platform-rs (`apple-codesign`), AltSign/SideSign |

## Account

| Previous work | Lines | Decision |
|---|---|---|
| `phase4/AccountLedger.swift` + tests (App ID accounting), Setup `ledger.py` on the same file | 756 | **Keep**: the original App ID accounting |
| `phase4_gemini/AppIDBudgetEstimator.swift` + tests | 833 | **Keep** |
| `phase4/AccountHandoff.swift` + tests | 489 | **Adapt** |
| Native-account patches (LiveContainer 1,359, SideStore 913) and `SideStore_Account_Ledger` (1,196): which certificate is Continuum's, requested serials, revocable only if identified, reserved keychain group 0, the ledger wiring | 3,468 in patches | **Replace**: keep the rules and tests, drop the SideStore code |
| `private_anisette_mac.py`, `signin.py` (page flow, masked password, code, team) | ~1,000 | **Adapt** the flow and consent rules; the protocol was never ours |
| Apple sign-in protocol (SRP, anisette, developer services) | 0 | **New, or a library**. This was always SideStore's or BariStore's. Candidates must be license-checked |

## Container

| Previous work | Lines | Decision |
|---|---|---|
| LiveContainer patches: tweak safety and compatibility (1,151), preparation and app-change admission (1,114), bridge lifecycle (712), warm sessions (1,422), signing admission, reservations, open-app management and more | ~4,800 in patches | **Replace**: keep the rules and tests (group 0, refusal texts); the runtime is LiveContainer's |
| `GuestRecoveryTests.swift`, `BridgeLifecycleTests.swift`, `PrepReaderTests.m` | ~1,900 | **Adapt** the scenarios as Container tests; drop the bridge-specific ones |
| Hosted runtime | 0 | **New**. Study LiveContainer's techniques (dylib conversion, dyld, per-container home, keychain groups) and their limits |

## Library

| Previous work | Lines | Decision |
|---|---|---|
| `design/phase5` library lab | 3,821 | **Adapt**: the owner-approved layout (bottom search, thread and type identity, optional shelf) |
| `LiveContainer_Repos_View.patch` (2,419), `LiveContainer_Continuum_Discover.patch` (1,080), `LiveContainer_Repository_Import.patch` (153), `ReposTweaksTests.swift` (770) | 4,422 | **Adapt** the source parsing and tests; replace the LiveContainer views |

## Data

| Previous work | Lines | Decision |
|---|---|---|
| `phase4/UpdateBackup.swift` + tests | 2,391 | **Keep**: backup and restore |
| `phase4/UpdateExport.swift`, `UpdateJournal.swift`, `UpdateFile.swift` + tests | ~970 | **Keep** |
| `continuum_setup/journal.py`, `files.py` | 316 | **Adapt**: the same journal rules in Swift where they aren't already |

## Not mine, for reference

- Connect and Renewal (ChatGPT): `mac/.../USBMuxProbe`, `DeviceServiceWire`, `BoundTransfer`, `RefreshPlanner` and
  `RefreshExecution`; `phase4_bootstrap` (3,200 lines of pairing and transfer); `phase4/RenewalSchedule.swift`;
  `UpdateKeys` and `UpdateRelease` (release verification).
- Test runners (`run_installer_tests.py`, 8,700 lines of Setup tests): they exercise Setup, so they serve as test
  vectors when porting.

## Order

1. Agree with ChatGPT on moving `ZipArchive`, `PackageInspection`, `ProfileClaims` and `CodeSignatureClaims` into
   shared Core, then retire my duplicates.
2. Bring in `phase4` Keep items (AccountLedger, AppIDBudgetEstimator, UpdateBackup/Export/Journal/File) as Next
   targets, unchanged, with their tests.
3. Port `verify.py` and the Setup install transform into Signing.
4. License review of candidate signer and Apple-protocol libraries before writing either from scratch.

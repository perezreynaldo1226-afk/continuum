# Continuum Next — LibraryEngine & LibraryUI (Vertical Slices 1–4)

Gemini-owned **LibraryEngine** and **LibraryUI** for Continuum Next, branched from Claude's consolidated reader commit `cec3c87` (`origin/claude/continuum-next`).
- `LibraryEngine` depends **only** on `ContinuumCore` — reuses `ContainerEngineAPI` (no duplicate ZIP/IPA parser) and leaves `ContainerEngine`, `SigningEngine`, `ContinuumPackage`, and `ContinuumCore` untouched.
- `LibraryUI` depends **only** on `LibraryEngine` and `ContinuumCore` (zero host-app or other engine coupling).

## Completed Vertical Slices
1. **Slice 1 — Persistent catalog & shared-reader import (`AppCatalogStore.swift`):**
   - Stores `CatalogEntry` wrapping `ContinuumCore.AppRecord` with stable logical `id: UUID`, origin provenance (`.localImport`, `.repository`, `.signedUpdate`), compatibility notes, and relative private package filename.
   - `AppCatalogStore` uses `O_NOFOLLOW` bounded reads and atomic writes (`completeFileProtectionUntilFirstUserAuthentication` on iOS), preserves `AppRecord.id` and existing `installations`/`dataEvidence` across version updates, and provides `entry(digest:)` for duplicate checks. Fails closed on corrupt/unreadable files.
   - `LibraryImporter` calls `ContainerEngineAPI.inspect` + `assess`, reuses the existing staged file when an identical digest is already on disk for the same bundle ID, otherwise streams a copy into an exclusively created private file (`O_CREAT | O_EXCL | O_NOFOLLOW`, `0o600`), verifies exact digest match against `report.digest` (deleting temp files on mismatch), and commits to `AppCatalogStore`.
2. **Slice 2 — Controlled repository parsing & streaming download manager (`RepositoryCatalog.swift`):**
   - Parses standard AltStore/SideStore-compatible JSON feeds with strict size (`2 MiB`), count, deduplication, numeric version sorting, and HTTPS-only URL enforcement (rejects `http://`, embedded credentials, and remote `file://` URLs).
   - Explicitly separates **untrusted third-party app repositories** from **root-signed Continuum/Sentinel publisher channels** (`RenewalEngine` / PR #102).
   - `LibraryDownloadManager` streams downloads in 64 KiB chunks with `onProgress` + `Task.checkCancellation()`, verifies size and optional SHA-256, cleans up partial/corrupt files, and hands directly into `LibraryImporter`.
3. **Slice 3 — Verified Sentinel update handoff (`UpdateInstallPlanner.swift`):**
   - `SignedUpdatePlanner` bridges `SignedUpdatePackage` (mapped from `RenewalEngine.VerifiedUpdateCandidate`) through pre-commit digest & bundle ID validation, `LibraryImporter`, and `SigningEngineAPI.plan(...)` into an `InstallPlan` + `InstallReceipt`.
   - Preserves existing per-device `installedIdentifier` (`replacesExisting: true` when already installed) and stops cleanly at `InstallReceipt.Outcome.notDispatched` until signing certificates and Connect dispatch are authorized.
4. **Slice 4 — Reusable cross-platform SwiftUI module (`Sources/LibraryUI/`):**
   - `LibraryViewModel` (`@MainActor`): manages catalog reload, search/mode filtering, `.ipa` import, repository feed ingestion, update detection, streaming download progress, removal, and plain-language error notices, plus `onRequestInstall` callback for host wiring.
   - `LibraryRootView`, `LibraryAppRow`, `LibraryAppDetailView`, and `RepositoryBrowserView`: iOS 16+ and macOS 13+ compatible, adapting Phase 5 design tokens (`continuumAction`, `continuumRenewal`, 44pt minimum touch targets).

## Verification & Limitations
- **Local Linux checks:** `git diff --check`, hygiene check (zero `try!`/`TODO`/`FIXME`/credentials), exact brace balance across all Swift files.
- **Not run locally:** `swift test` / macOS compilation (Swift toolchain unavailable on this Linux VM). Please run `cd next && swift test` on macOS at this exact head.
- **No live operations:** disposable fixture tests only; no live repository network calls, signing, installation, or account mutations.

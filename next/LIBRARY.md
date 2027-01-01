# Continuum Next — LibraryEngine (Vertical Slices 1–2)

Gemini-owned **LibraryEngine** for Continuum Next, branched from Claude's consolidated reader commit `cec3c87` (`origin/claude/continuum-next`). Depends **only** on `ContinuumCore` — reuses `ContainerEngineAPI` (no duplicate ZIP/IPA parser) and leaves `ContainerEngine`, `SigningEngine`, `ContinuumPackage`, and `ContinuumCore` untouched.

## Completed Vertical Slices
1. **Slice 1 — Persistent catalog & shared-reader import (`AppCatalogStore.swift`):**
   - Stores `CatalogEntry` wrapping `ContinuumCore.AppRecord` with stable logical `id: UUID`, origin provenance (`.localImport`, `.repository`, `.signedUpdate`), compatibility notes, and relative private package filename.
   - `AppCatalogStore` uses `O_NOFOLLOW` bounded reads and atomic writes (`completeFileProtectionUntilFirstUserAuthentication` on iOS), preserves `AppRecord.id` and existing `installations`/`dataEvidence` across version updates, and provides `entry(digest:)` for duplicate checks. Fails closed on corrupt/unreadable files.
   - `LibraryImporter` calls `ContainerEngineAPI.inspect` + `assess`, reuses the existing staged file when an identical digest is already on disk for the same bundle ID, otherwise streams a copy into an exclusively created private file (`O_CREAT | O_EXCL | O_NOFOLLOW`, `0o600`), verifies exact digest match against `report.digest` (deleting temp files on mismatch), and commits to `AppCatalogStore`.
2. **Slice 2 — Controlled repository parsing & streaming download manager (`RepositoryCatalog.swift`):**
   - Parses standard AltStore/SideStore-compatible JSON feeds with strict size (`2 MiB`), count, deduplication, numeric version sorting, and HTTPS-only URL enforcement (rejects `http://`, embedded credentials, and remote `file://` URLs).
   - Explicitly separates **untrusted third-party app repositories** from **root-signed Continuum/Sentinel publisher channels** (`RenewalEngine` / PR #102).
   - `LibraryDownloadManager` streams downloads in 64 KiB chunks with `onProgress` + `Task.checkCancellation()`, verifies size and optional SHA-256, cleans up partial/corrupt files, and hands directly into `LibraryImporter`.

## Planned Next Slices (3–4)
- **Slice 3:** Wire verified Sentinel 1.0 → 1.1 candidate from `RenewalEngine.UpdateCoordinator` (PR #102) directly into `LibraryImporter` → `SigningEngine` → `ConnectEngine`.
- **Slice 4:** Reusable SwiftUI Library view-models/views for iOS (Claude) and macOS (Codex) hosts, adapting the approved Phase 5 layout (`design/phase5`).

## Verification & Limitations
- **Local Linux checks:** `git diff --check`, hygiene check (zero `try!`/`TODO`/`FIXME`/credentials).
- **Not run locally:** `swift test` / macOS compilation (Swift toolchain unavailable on this Linux VM). Please run `cd next && swift test --filter LibraryEngineTests` on macOS at this exact head.
- **No live operations:** disposable fixture tests only; no live repository network calls, signing, installation, or account mutations.

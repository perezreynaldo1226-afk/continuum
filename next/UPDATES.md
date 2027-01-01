# Continuum Next — Update Subsystem (`RenewalEngine`)

Reusable release discovery, download, and cryptographic verification for both **iOS** (e.g., Sentinel's Update button) and **macOS** (`ContinuumNextMac`), living inside `RenewalEngine` without modifying `ContinuumCore`, `ContainerEngine`, `SigningEngine`, `ConnectEngine`, or `RenewalEngine.swift`.

## Provenance & Reuse
- **Reused generic envelope & key-trust design:** `qualification/phase4/UpdateKeys.swift` and `qualification/phase4/UpdateRelease.swift` at commit `e4ab74ea83f70a7400736eb29a69bb9c71d4f0ee` (Ed25519 via CryptoKit, `SignedFile` domain-separation contexts, pinned `UpdateRoot`, monotonic `AcceptedKeys` epoch, `releaseFloor`, `AcceptedRelease` anti-rollback, `O_NOFOLLOW` regular-file SHA-256 verification).
- **Wire-aligned with PR #61:** `qualification/phase4_installer/release_tool.py` (`{"keyID", "payload", "signature"}` with `context + payload` signing and Foundation `deferredToDate` timestamps).
- **Generalized for Continuum Next:**
  - Replaced legacy five-role Continuum host / `LiveProcess` / `primary`-`secondary` assumptions with generic `ReleaseBundlePart` entries (works for Sentinel's single app bundle or apps with extensions).
  - Added `appIdentifier` (prevents cross-app manifest confusion) and authenticated `notes: [String]` (bounded length, no control chars).
  - Reuses `ContinuumCore.PackageDigest` and bridges directly to `ContinuumCore.ReleaseManifest`.
  - Archive/ZIP inspection stays strictly in `ContainerEngine` (no duplicate ZIP reader).

## API Integration Guide (For Claude & Codex)

1. **Sentinel Update Button (iOS, Claude):**
   ```swift
   let coordinator = UpdateCoordinator(root: pinnedFixtureRoot, transport: LocalFixtureTransport())
   let check = try await coordinator.checkForUpdate(
       feed: sentinelFeed,
       installedSequence: currentSequence,
       acceptedKeys: storedKeys,
       acceptedRelease: storedRelease,
       os: ProcessInfo.processInfo.operatingSystemVersion
   )
   if case .updateAvailable(let release) = check.status {
       // Show authenticated `release.manifest.notes`, `release.manifest.version`, etc.
       let candidate = try await coordinator.downloadAndVerify(
           release: release,
           acceptedKeys: check.acceptedKeys,
           artifactRef: check.artifactRef,
           stagingDirectory: privateStagingURL,
           os: ProcessInfo.processInfo.operatingSystemVersion
       )
       // Pass `candidate.stagedArtifactURL` + `candidate.coreManifest` to Container -> Signing -> Connect.
   }
   ```
   *Note: On iOS, discovering/verifying Sentinel 1.1 is proven here; installing it still uses the Mac-assisted route until on-device signing/installation is separately qualified.*

2. **Mac Companion UI (macOS, Codex):**
   - Uses the exact same `UpdateCoordinator`, `ReleaseFeedConfig`, and `VerifiedUpdateCandidate` types.
   - Persist `candidate.acceptedKeys` and `candidate.acceptedRelease` monotonically after the user accepts/completes an update.
   - Hand `candidate.stagedArtifactURL` straight to `ContainerEngine.inspect(_:)` → `SigningEngine` → `ConnectEngine` (this submodule never signs, installs, or auto-dispatches).

## Security & Scope Boundaries
- **GitHub distribution backend (`GitHubReleaseTransport`):** read-only ephemeral `URLSession` (no cookies, cache, or credentials), HTTPS only, strict host allowlist (`api.github.com`, `github.com`, `objects.githubusercontent.com`, `release-assets.githubusercontent.com`), redirect sanitization & host re-check, streaming size enforcement. Never embeds tokens/PATs and never publishes releases or alters repositories.
- **Disposable fixtures only:** tests use ephemeral in-memory Ed25519 keys and synthetic Sentinel 1.1 payloads. No production root keys exist yet.
- **Unproven / out of scope:** live GitHub fetching on device/Mac, real certificate signing, USB/wireless installation, on-device self-update, and physical-device qualification.
- **Verification note:** Authored in a Linux environment without `swift`/`swiftc`; `cd next && swift test --filter UpdateSubsystemTests` must be run on macOS before acceptance.

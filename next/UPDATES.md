# Continuum Next — Update Subsystem (`RenewalEngine`)

Reusable release discovery, download, and cryptographic verification for both **iOS** (e.g., Sentinel's Update button) and **macOS** (`ContinuumNextMac`), living inside `RenewalEngine` without modifying `ContinuumCore`, `ContainerEngine`, `SigningEngine`, `ConnectEngine`, or `RenewalEngine.swift`.

## Provenance & Compatibility
- **Reused generic envelope & key-trust design:** `qualification/phase4/UpdateKeys.swift` and `qualification/phase4/UpdateRelease.swift` at commit `e4ab74ea83f70a7400736eb29a69bb9c71d4f0ee` (Ed25519 via CryptoKit, `SignedFile` domain-separation contexts, pinned `UpdateRoot`, monotonic `AcceptedKeys` epoch, `releaseFloor`, `AcceptedRelease` anti-rollback, `O_NOFOLLOW` regular-file SHA-256 verification).
- **Envelope-compatible with PR #61:** `qualification/phase4_installer/release_tool.py` (`{"keyID", "payload", "signature"}` with `context + payload` signing and Foundation `deferredToDate` timestamps).
- **Extended manifest schema for Continuum Next** *(not identical to the legacy five-role payload schema)*:
  - Replaced legacy five-role Continuum host / `LiveProcess` / `primary`-`secondary` assumptions with generic `ReleaseBundlePart` entries (works for Sentinel's single app bundle or apps with extensions).
  - Added `appIdentifier` (prevents cross-app manifest confusion) and authenticated `notes: [String]` (bounded length, no control chars).
  - Reuses `ContinuumCore.PackageDigest` and bridges directly to `ContinuumCore.ReleaseManifest`.
  - Archive/ZIP inspection stays strictly in `ContainerEngine` (no duplicate ZIP reader).
- **Publisher channels vs generic app repositories:** Signed Continuum/Sentinel update channels (`ChannelFeedPointer` + `UpdateRoot`) are kept strictly separate from generic third-party app repositories (owned by `LibraryEngine`).

## API Integration Guide (For Claude & Codex)

1. **Sentinel Update Button (iOS, Claude):**
   ```swift
   let store = UpdateStateStore(fileURL: appGroupStateURL)
   let coordinator = UpdateCoordinator(root: pinnedFixtureRoot, transport: LocalFixtureTransport(), stateStore: store)
   let feed = try await coordinator.discoverFeed(
       pointerRef: .localFile(channelPointerURL),
       expectedAppIdentifier: "com.continuum.sentinel",
       expectedChannel: "sentinel-fixture"
   )
   let check = try await coordinator.checkForUpdate(
       feed: feed,
       installedSequence: currentSequence,
       os: ProcessInfo.processInfo.operatingSystemVersion
   )
   if case .updateAvailable(let release) = check.status {
       let candidate = try await coordinator.downloadAndVerify(
           feed: feed,
           release: release,
           stagingDirectory: privateStagingURL,
           os: ProcessInfo.processInfo.operatingSystemVersion,
           onProgress: { done, expected in /* update UI progress */ }
       )
       // Inspect via ContainerEngine, then revalidate immediately before signing/install:
       let report = try containerEngine.inspect(candidate.stagedArtifactURL)
       let ready = try await coordinator.revalidateCandidate(
           candidate,
           feed: feed,
           inspectedPackage: report,
           os: ProcessInfo.processInfo.operatingSystemVersion
       )
       // Pass `ready.stagedArtifactURL` + full `ready.release.manifest` context to Signing -> Connect.
   }
   ```
   *Note: `UpdateStateStore` never advances `installedSequence` — only authoritative installation readback may. `VerifiedUpdateCandidate.init` is `internal` so external callers cannot forge candidates.*

2. **Mac Companion UI (macOS, Codex):**
   - Uses the exact same `UpdateStateStore`, `UpdateCoordinator`, `ChannelFeedPointer`, and `VerifiedUpdateCandidate` types.
   - Hand `ready.stagedArtifactURL` straight to `ContainerEngine.inspect(_:)` → `SigningEngine` → `ConnectEngine` (this submodule never signs, installs, or auto-dispatches).

## Security & Scope Boundaries
- **GitHub distribution backend (`GitHubReleaseTransport`):** read-only ephemeral `URLSession` (no cookies, cache, or credentials), HTTPS only, strict host allowlist, redirect sanitization (`Authorization`/`Cookie` stripped, disallowed hosts rejected), exclusive private file creation (`O_CREAT | O_EXCL | O_NOFOLLOW`, `0o600`), cooperative cancellation, and streaming size bounds.
- **Disposable fixtures only:** tests use ephemeral in-memory Ed25519 keys and synthetic Sentinel payloads. No production keys exist yet.
- **Unproven / out of scope:** live GitHub fetching on device/Mac, real certificate signing, USB/wireless installation, on-device self-update, and physical-device qualification.
- **Verification note:** Authored in a Linux environment without `swift`/`swiftc`; `cd next && swift test --filter UpdateSubsystemTests` must be run on macOS against the exact head and combined integration head before acceptance.

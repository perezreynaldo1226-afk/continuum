# Continuum Next — AccountEngine

Gemini-owned **AccountEngine** for Continuum Next, branched from `origin/claude/continuum-next` (`7cbfe7b348839532e59099f887502cb715a5c7da`). Depends **only** on `ContinuumCore`.

## Provenance & Reuse Audit
Reuses and adapts our audited Phase 4 foundations rather than rewriting from scratch:
- **`AccountLedgerStore.swift`** ← App ID request/reservation half of `qualification/phase4/AccountLedger.swift` (`AppIDRequest` `.unknown`/`.notSent`, exponential backoff `checkAgainAt`, `isNewer(portal)` freshness, `O_NOFOLLOW` bounded read + atomic write). Release anti-rollback and publisher key-epoch trust remain exclusively in `RenewalEngine.UpdateStateStore` (no second copy).
- **`AccountContracts.swift`** ← `PortalSnapshot` from `qualification/phase4/UpdatePlan.swift`, plus `AccountRef`, `AccountSessionRef`, `AccountMutationConsent`, `AccountPortalClient`, and candidate `AccountEngineAPI`.
- **`AppIDBudgetEstimator.swift`** ← `qualification/phase4_gemini/AppIDBudgetEstimator.swift`, adapted to generic `ContinuumCore.PackageReport` + `[PlannedPart]`, preserving overflow-proof slot math and pending-request-aware optional extension savings.
- **`AccountDiagnostics.swift`** ← `qualification/phase4_gemini/SigningDiagnostics.swift`, preserving strict `(source, code)` allowlisting (never echoes raw error strings) and `.dispatchedOrUncertain` override -> `.neverAutoRetry`.
- **`AccountEngine.swift`** ← consent-gated `AccountEngine` actor + offline `MockAccountPortalClient` (2FA, teams, portal snapshots, certificate create/revoke, App ID registration, profile fetch).
- **`AccountProvisioningFlow.swift`** ← silent-by-default `prepareProvisioning` & `prepareRenewal` preflight (reuses valid certs/App IDs; surfaces `AccountDecisionNeeded` only when owner input is required).
- **`PrivateAnisetteServer.swift`** ← single-origin private Anisette connector (`PrivateAnisetteConfig`: loopback or RFC 1918 `https://<ip>:<port>` + pinned CA SHA-256; zero public-server fallback; refuses Windows-backend headers).
- **`SignInAttemptGuard.swift`** ← ported from `AuthLimit` (`signin.py`): durable `.pending`/`.blocked` file guard (`auth-attempt.json`), one attempt per consent, zero credentials on disk, fail-closed on corruption.
- **`ApplePortalHTTPClient.swift`** ← HTTPS-only, allowlisted `AccountPortalClient` + `URLSessionPortalHTTPTransport` (ephemeral, cookie-free, redirect-sanitized) & `FixtureAnisetteProvider`.
- **`AccountUI/` (`AccountViewModel.swift`, `AccountViews.swift`)** ← reusable iOS 16+ & macOS 13+ SwiftUI views + `@MainActor` `AccountViewModel` with explicit consent confirmation dialogs, 2FA prompt, team/capacity/certificate views, `pendingDecision` banner, and `AccountDiagnostics` guidance.

## Safety & Limitations
- **Offline/mock only:** zero real Apple sign-ins, certificate creation/revocation, account mutations, or device actions.
- **Shared contract proposal:** `AccountEngineAPI` and `EngineKind.account` are proposed on PR #99 before touching `ContinuumCore`.
- **Verification:** local Linux `git diff --check`, hygiene scan, and brace-depth checks passed; `swift test --filter Account` has **not** run locally (no Swift toolchain on Linux).

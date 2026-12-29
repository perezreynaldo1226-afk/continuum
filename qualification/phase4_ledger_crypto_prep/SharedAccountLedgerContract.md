# Shared Account Ledger Unification Contract (Phase 4 Integration)

> Offline design contract for unifying Claude's `UpdateJournal` (updates + certificate replacement from PRs #20/#23/#24/#28/#31) and Gemini's `BootstrapJournal` (initial install from PR #32) onto **one** durable account ledger during Phase 4 integration assembly. No live signing, registration, or device operations are authorized.

## Why One Ledger Is Mandatory
Having separate `update.json`/`update.lock` and `bootstrap-attempt.json`/`bootstrap-attempt.lock` files allows:
1. Two concurrent mutating flows on the same Apple Developer team.
2. An `.unknown` App ID registration created by one flow being invisible to the other, risking duplicate requests or quota over-allocation.
3. Publisher key revocations or `acceptedRelease` rollback-floor advances in one flow not immediately constraining the other.

## Single Durable Store & Lock Order
- **Path:** `<app-group-private>/continuum-account/account-ledger.json`
- **Lock:** `<app-group-private>/continuum-account/account-ledger.lock` (`O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC`, `0o600`, `flock(LOCK_EX | LOCK_NB)`)
- **Rule (deadlock freedom):** Always acquire `account-ledger.lock` **before** any flow-local attempt/staging lock. Never hold a flow-local lock while waiting on `account-ledger.lock`.
- **I/O primitives:** Reuse `UpdateFile.read` (bounded `O_NOFOLLOW | O_NONBLOCK`, `S_IFREG`) and `UpdateFile.write` (atomic temp + `fsync` + `rename` + directory `fsync`). Missing file (`ENOENT`) means empty initial ledger; any unreadable/malformed/non-regular file fails closed.

## Unified Schema (`schema == 1`)
```swift
enum ActiveFlowKind: String, Codable, Equatable {
    case update
    case certificateReplacement
    case bootstrap
}

struct ActiveFlowOwner: Codable, Equatable {
    let kind: ActiveFlowKind
    let attemptID: UUID
    let team: String
    let acquiredAt: Date
}

struct UnifiedAccountState: Codable, Equatable {
    var schema = 1
    var keys: AcceptedKeys?                 // monotonic epoch via AcceptedKeys.follow(_:)
    var acceptedRelease: AcceptedRelease?   // monotonic sequence; cleared when signer key revoked
    var activeOwner: ActiveFlowOwner?       // at most ONE mutating flow per account at a time
    var requests: [UpdateJournal.Request]   // account-scoped; outlives abandoned/finished flows
}
```

## Mandatory Cross-Flow Invariants
1. **Single active mutating owner:** `claimOwner(_:)` succeeds only when `activeOwner == nil` (or already owned by the exact same `(kind, attemptID, team)`). `releaseOwner(_:)` succeeds only when the caller matches `activeOwner` **and** the caller has durably verified its flow is either finished or safely pre-dispatch abandoned (never while an installer dispatch is uncertain).
2. **Account-scoped App ID request persistence:** Every external App ID registration writes `UpdateJournal.Request(team, identifier, askedAt, state: .unknown)` to `account-ledger.json` **before** calling the adapter. Only `UpdateJournal.NotSent` may transition `.unknown` → `.notSent`. Abandoning any flow **never** deletes `.unknown` requests.
3. **Conservative reservation across all flows:** Before any flow registers an ID or starts an install/update, it reconciles against `state.requests` for the same team:
   - Portal snapshot must satisfy `portal.isCurrent(team, at: now)` **and** `portal.takenAt > max(req.askedAt, req.checkedAt ?? req.askedAt)` for every same-team request.
   - Capacity check reserves every absent target ID **union** every absent same-team pending request (deduplicated case-insensitively), matching accepted PR #27 (`AppIDBudgetEstimator`) and PR #23 (`UpdateJournal.register`).
4. **Shared trust & rollback floor:** `adoptKeys(_:)` enforces `AcceptedKeys.follow(state.keys)` and clears `acceptedRelease` if its publisher fingerprint is revoked. `recordAcceptedRelease(_:)` rejects sequence regressions and same-sequence digest conflicts for all flows.
5. **Fail-closed legacy migration:** When upgrading from separate prototype files (`update.json` + `bootstrap-attempt.json`), migration fails closed if:
   - Either file exists and is unreadable/corrupt/non-regular.
   - Both files contain active unfinished flows simultaneously.
   - Both files hold conflicting `keys` or `acceptedRelease` digests at the same epoch/sequence.
   - Otherwise, requests are merged deduplicated by `(team, lowercased identifier)`, preserving `.unknown` over `.notSent` and keeping the earliest `askedAt` / latest `checkedAt`!

## Integration Assembly Checklist (After Phase 3 Acceptance)
1. Replace `UpdateJournal`'s private `keys`/`accepted`/`requests` fields with calls to the unified `AccountLedgerCoordinator` (Claude's branch during integration assembly).
2. Replace `BootstrapJournal`'s `SharedAccountLedger` with the exact same `AccountLedgerCoordinator` type (claiming `.bootstrap` ownership on `begin` and releasing only on `.installed` or safe pre-dispatch `abandon`).
3. Keep `UpdateCertificate` (`CertificatePlan`, PR #31) claiming `.certificateReplacement` through the same owner guard.
4. Keep `AppIDBudgetEstimator` reading `ledger.state.requests` directly — zero duplicate planners or request tables.
5. Run cross-flow integration tests covering update ↔ bootstrap ↔ certificate replacement on one ledger file.

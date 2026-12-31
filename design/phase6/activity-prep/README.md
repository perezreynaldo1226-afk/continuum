# Activity / Batch 2 offline preparation

Base: reviewed Library head 64886f6. This directory is a standalone draft, not an applied patch or shipping target. iOS 17+ UI only; keep older engine routes intact. No device or Apple-account action is needed.

## Reuse existing engine evidence

| Existing source | Activity interpretation |
| --- | --- |
| ContinuumRenewalCenter.lastReport | Last recorded result, not current account health |
| ContinuumRenewalCenter.isWorking | Operation in progress; not evidence of success or absence of a persisted pending request |
| ContinuumRenewalReport.App.expiry and readAt | A date observed at a specific time if readAt is valid; otherwise a store-reported date |
| ContinuumRenewalReport.items and App.held | Attention or unresolved renewal, not automatically expiry |
| ContinuumDashboardSnapshot | Native signing-manager records and bounded history; never substitute these counts for Library guest apps |
| ContinuumDashboardSnapshot.isStale | Existing 24-hour dashboard freshness policy; a stale report must retain its timestamp |
| Existing LCRenewalView | Keep the existing guarded renewal controls and navigation available |

Bridge implementation must inspect the exact installed engine base and authoritative pending/held state before enabling ANY action. A missing report, empty report or no in-memory work is not proof that no operation is pending. If unresolved status cannot be determined, display that uncertainty and leave decisions to the existing engine. Use the strongest issue when several coexist: unresolved first, then held/user attention, then other notices. No new automatic renewal, retry, fallback server or sign-in behavior in this batch.

The supplied Foundation-only ActivityEvidence projection deliberately has no 'valid', 'ready', 'opens' or 'may retry' state. 'recorded' means a report exists, not a healthy device. Never clear an unresolved incident from a newer timestamp alone. A timestamp from a device profile does not establish launchability. Present reported and observed dates with their provenance, not a countdown presented as authoritative.

## Next integration

1. Compile the pure projection and run its fixture preconditions using the command in ActivityEvidenceTests.swift. These fixtures have been written but not executed in this environment.
2. Build the actual engine adapter, preserving native routing, controls, scheduler and consent handling. No changes to patch-series manifest yet.
3. Map each notice explicitly against the real source. Verify unresolved, active, stale, missing, and malformed states. Validate source identity and timestamp before projecting; do not merge unrelated manager and app records. Avoid exposing hidden guest names. Do not use native app-counts as Thread segment weights for the guest Library.
4. Integrate the approved Activity layout with one primary recovery entrance into the existing safe controls. Thread may appear only once its denominator and provenance are supportable; otherwise retain neutral styling. Do not invent readiness, enabled recovery paths, or future Mac support.
5. Clean replay on pinned upstream, full native suite, simulator preview with fixtures (not a claim of engine execution), review, then physical-device qualification alongside the existing update and backup plan.

## Acceptance cases for the adapter and UI

- Missing/corrupt report, schema 1 without history, and partial list: unknown, no fabricated healthy/empty state.
- Older report + new embedded profile or launch observation: no current signature claim from either.
- Device-observed versus store-reported expiry visibly distinguishable with timestamp.
- Reported success alone is not confirmation of installation or app launch.
- A no-result attempt / check-last-renewal notice remains uncertain; cannot offer a resend.
- User-held, global or app-specific notices remain visible until the engine resolves them.
- Mixed notices and app records never silently drop attention; active operation does not erase an unresolved incident.
- Report counts and omitted apps correctly labelled as signing-manager records, not guest Library counts.
- App removed or reidentified between report and screen: no unsafe joining by display name.
- Original engine routes (including manual recovery, pairing and signing manager) remain accessible; iOS 15/16 unchanged.
- Screen can be presented and inspected without network, Apple credentials, or a device.

This is deliberately a preparation branch, not a release candidate. The Swift compiler is unavailable in the current execution environment. No simulator, clean replay, CI or live-device result is claimed.

# Continuum Mac — implementation manual

**Owner direction:** get the iPhone core working first; start a separate, original Mac implementation. Minimize agent usage, rework, and dependency count. Treat this document as the working order. Research links and alternatives are in [README.md](README.md); do not repeat that survey at every milestone.

**Required before implementing:** [ENGINEERING_RESEARCH.md](ENGINEERING_RESEARCH.md) is the source-audited backend decision, concrete failure taxonomy and qualification matrix. Its detailed recommendations and revised transport-first order take precedence over the generic milestone sequencing below. Do not repeat its research or use high-level sideloader convenience APIs without the required guards.

## 1. Start here (one session)

- [ ] Check out the head of draft PR #92 in a separate worktree. Do not modify the iPhone patch series.
- [ ] On the Mac, run `cd mac && swift test && swift build`. Fix actual compile errors, if any. Run `swift run ContinuumMac` and manually check the single tool-readiness button. No phone or Apple account needed.
- [ ] Record exact Swift/Xcode/macOS versions, build results and any actual errors in this PR once. macOS 14 is provisional, not a guarantee of device compatibility.
- [ ] Keep the existing SwiftPM layout: SwiftUI executable, Foundation core, XCTest. No Xcode project generator, external package, database, daemon or web UI for M1.
- [ ] Proceed directly with M1 if this baseline passes. Do not wait for a second design approval for read-only offline changes.

Existing code: `Sources/ContinuumMacCore/Toolchain.swift`, `InstallReadiness.swift`, `Sources/ContinuumMac/ContinuumMacApp.swift`, `Tests/ContinuumMacCoreTests/ReadinessTests.swift`. The readiness model is a planning sketch; it is not an execution authorization gate.

## 2. Basic architecture (keep it small)

| Part | Own in Swift | Use existing technology |
| --- | --- | --- |
| Interface | Native window, selection, progress, actionable errors | SwiftUI |
| Device | Status, stable identity, explicit target, evidence | First try Xcode devicectl; later compare idevice_pair/idevice |
| IPA | Metadata, provenance, plan, validation rules | Foundation, CryptoKit; vetted archive reader |
| Certificates | Identity matching, consent, lifecycle policy | Security/Keychain, proven provisioning adapter |
| Signing | Entitlement plan, verification policy | Apple codesign where suitable; compare zsign/rcodesign only if needed |
| Install | Journal, dispatch, reconciliation | Qualified device adapter |
| Pairing | Record selection, validation, destination and authorization | Qualified pairing implementation, no homegrown protocol |

Use protocols at the actual external boundaries, not one new abstraction for every struct. Keep device and account operations separate. Make concrete types first; add abstraction when a second implementation is needed or testing requires it. State files can be versioned, atomically written local records (no secrets); do not add SQLite before a measured need. Never create our own cryptography.

## 3. Milestones and exit gates

### M1 — USB discovery (first practical feature)

Inspect `xcrun devicectl help` and its local device-list help on the installed Xcode version. Capture the exact supported structured-output format from a read-only run, when the owner authorizes inventory. Do not guess its schema from third-party snippets. Devicectl presence alone does not establish the phone is reachable.

- Add a bounded subprocess adapter using a fixed executable and argument array, never shell interpolation. Keep stdout/stderr bounded and redact output before displaying/logging; no raw device identifiers in commits. No device calls automatically on app start.
- Add `DeviceSnapshot` (internal stable identity, display name, OS, transport when known, availability/trust evidence). Distinguish no devices, unavailable tool, timeout, unsupported schema, disconnected device, unknown trust, and reachable device. Never infer paired from a name or discovery alone. Preserve unknown fields as unknown.
- Decode real sanitized structured output with a small typed parser. Unit-test empty list, two devices, malformed output, absent fields and unknown enum values. No snapshots of real device IDs in git.
- UI: Devices list, Refresh button, selected device details; no Pair or Install buttons yet. No invented sample devices in real mode. Add UI state only when needed.
- Exit: clean build, fixture tests, then one explicitly approved read-only USB inventory. If Xcode cannot enumerate the relevant phone, inspect one alternative adapter (idevice) instead of adding three. Wi-Fi is deferred.

### M2 — local IPA inspection

Study the existing iPhone repo/package validation and Setup package inspection before writing new checks. Reuse concepts or compatible tested modules; don't copy the full phone engine into Mac. First inspect a local authorized IPA without contacting the device/account. Enforce archive limits, reject traversal, absolute paths, symlinks and ambiguous duplicate paths; validate bundle and extensions, versions, executable presence, signature/profile/entitlement information separately; digest the original bytes. Use a maintained ZIP implementation if Foundation/system facilities do not safely cover the needed cases. Do not parse arbitrary shell output as authoritative security evidence.

UI: Choose IPA → read-only preview with bundle/version, components, digest and warnings. Exit: valid fixture and hostile/malformed fixtures, repeatable digest, no changes to input. No signing yet.

### M3 — certificate and provisioning readiness

Read Phase 4 Setup authentication and prerequisites, the current accepted certificate-only trial, and PR #91's certificate handoff design. Use that work to identify a proven path, not as a mandate to embed Python or reimplement BariStore. Compare available identity/profile inspection through Security.framework and supported local developer tooling first. For account provisioning compare the exact pinned existing adapter and AltSign only if supported tooling is insufficient. Treat authentication as a separate replaceable backend; if there is no qualified path, stop and describe what is missing. Do not add anisette infrastructure preemptively.

Inspect existing identities/profiles read-only only with authorization; match private key availability, certificate/team/device/app IDs/profile validity using actual evidence. Keychain by default; no plaintext credentials, pairing records, private keys, or raw identifiers in logs. Do not automatically revoke/create certificates, register devices, create App IDs, or retry an unclear password proof. Real account activity needs a separate approval and a bounded plan; do not use the owner as an authentication test harness. Exit: fixture verification, actual limitations documented; no write-enabled code until reviewed.

### M4 — signing and USB installation

First use disposable packages and test identities; compare native codesign behavior with one alternative only if it fails a required signing operation. Verify all nested code, matching profile and resulting requested/granted entitlements, exact bundle identities and signed package digest. No changes to the original IPA. Do not silently strip permissions or rewrite bundle IDs to make an error disappear.

Install plan must bind exact target, intended app/version, signer/profile and signed bytes, with explicit one-shot consent and a persistent dispatch record. Re-check before dispatch; after dispatch confirm the device's independent inventory, then user launch. Unknown outcome blocks resend until reconciled; do not use exit 0 as proof of success. Distinguish update from first install and refuse unintended replacement. Test disconnection, refusal and delayed success offline. Only one separately approved disposable-app live test once ready. No install of real Continuum at this stage.

### M5 — pairing-file creation/import and handoff

Compare current SideStore/Continuum input format and idevice_pair (including lockdown versus RPPairing where applicable). Establish support matrix using exact pinned revision; validate destination and the target device, format, authorization and service reachability separately. Never assume all pairing formats interchange. Pairing records are sensitive credentials. Store/export only on explicit request, restrict file access, never upload or log, never overwrite a working record by default. No automatic trust prompts or pairing repair. Exit: fixture parsing, approved owned-device test, independently corroborated compatibility on Continuum. Keep the phone-only path working.

### M6 — Continuum bootstrap and update

Use reviewed release trust, exact package identity, existing Setup A→B trial, backup limitations and update interlocks from #73/#82. Do not create a second competing update policy. The test app must prove document/keychain outcomes on the target OS; actual Continuum shared storage/extensions still need separate evidence. No destructive repair, certificate replacement or deletion as a shortcut. Existing owner approval and release rules remain.

### M7+ — deferred by owner priority

Wireless install, automatic refresh, scheduled tasks, recovery routing, cross-device sharing and data transfer. Each is separately qualified. A Mac must remain optional for ordinary phone use. No promise of unlimited validity, unattended renewal or recovery on all networks.

## 4. Research budget and choice rules

Read the relevant pinned source only when reaching its milestone. Use the README as the shortlist. For each chosen dependency record exact source URL, commit/version, license plus transitive obligations, supported platform, observed API, tests and why it is needed. No dependency integration until that check. Do not reuse proprietary implementations or interfaces. Do not run all candidate tools just to compare them; start with the native path, try a single alternative for a concrete gap. Do not build an all-purpose framework or rewrite existing proven code.

Baseline priority: Xcode tools for device inventory; native frameworks for local security and digest operations; reuse qualified signing/provisioning and pairing methods as separate adapters when necessary. This is a hypothesis to test, not a claim those tools alone can sign arbitrary IPAs. Do not rely on unsupported behavior without marking and qualifying it.

## 5. Agent and machine economy

- Use **one implementation pass per milestone**: inspect related files, implement, run focused tests, build and report. Fix concrete failures; avoid speculative rewrites.
- Start with fixture tests, one final real-device session for the qualified path. No repeated sign-ins, certificate revocations, simulator screenshots or full mobile suite for Mac-only documentation/code. For a real shared/mobile change use the existing full suite and review.
- On the 8 GB Mac, one build/simulator job at a time. Reuse build outputs; never start extra simulators for Mac. Do not delete unfamiliar files or user data. No paid services, cloud backends or new server deployments.
- If a new dependency, unsupported OS behavior, real account/device mutation or destructive operation is required, stop at that boundary with a concise decision request. Routine code and local fixture testing can continue without waiting for owner approval.
- One status per milestone: what works; tests/build actually run; what remains simulated/untested; blockers; next action. Link the commit. No screenshot matrix for the first engineering batches.
- Open draft #92 is the Mac track. Keep #82 as the coordination thread; do not repeatedly paste this manual into comments. Claude may take ownership of implementation on the Mac branch. The iPhone functional release stays the higher priority.

## 6. Definition of initial useful Mac release

On an owner-approved supported Mac/iPhone combination, the user can select an authorized IPA, inspect it, identify the intended device, use a qualified certificate/profile, sign and install without silently recreating account resources, confirm the result and open the app. The user can also generate or import a pairing record through an explicitly authorized and verified path for Continuum. No advanced renewal, daemon or transfer system is required for this initial release. All claims must be backed by actual device evidence.

**Current status:** existing foundation written, not yet compiled in the original environment. M1 is the next task. No device, account, or certificate operations authorized by this manual.

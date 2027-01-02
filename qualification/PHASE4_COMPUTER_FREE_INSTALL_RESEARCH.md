# Phase 4 Research: Computer-Free Initial Installation

> Research-only companion to [Issue #12](https://github.com/perezreynaldo1226-afk/continuum/issues/12). No live Apple credentials, signing, IPA packaging, or physical-device operations were performed.

## Purpose & Ground Rules
- Initial installation is distinct from **renewal**: SideStore already supports on-device renewal once a valid pairing file and installed host exist.
- Continuum must **never** advertise universal computer-free installation, collect Apple credentials or pairing secrets on Continuum infrastructure, use enterprise certificates, bypass regional/security checks, or auto-retry ambiguous App ID/install mutations.
- Any bootstrap artifact or Continuum IPA must be verified against an independently trusted release manifest (`UpdateRelease.swift` / `UpdateKeys.swift`).

## Verified Continuum Interoperability Constraints (Pinned Sources)
From pinned `LiveContainer` (`9f1b58f4`) and `SideStore` (`6c257acf`):
- **Combined packaged identities (`LiveContainer/.github/build_github.sh`):**
  - `LiveContainer.app` (host, 1 App ID, 1 active app slot)
  - `PlugIns/LiveProcess.appex` (essential for multitasking/warm sessions, 1 App ID)
  - `Extensions/LaunchAppExtension.appex` (optional ExtensionKit app-intents + share-services, 1 App ID)
  - `PlugIns/ShareExtension.appex` (optional Share Sheet import, 1 App ID)
  - `PlugIns/LiveWidgetExtension.appex` (optional, repackaged from SideStore's `AltWidgetExtension.appex`, 1 App ID)
  - `Frameworks/SideStoreApp.framework` (dylibified in-process — 0 extra App IDs / active slots)
- **App ID implications:** Under distinct profiles (no host-profile reuse), a full combined initial install is predicted to require **5 App IDs** (and **1 active app slot**) on a free personal Apple Account (10 App IDs / 7-day rolling window, 3 active apps); host-profile reuse may change that count.
- **Pairing handoff:** Renewal relies on `Minimuxer` / `DeviceGateway` reading a valid pairing file matching the device's exact UDID (`invalidPairing`, `pairingNotLoaded`, `unknownUDID`). An invalid or stale pairing file blocks renewal until replaced.
- **Certificate ownership:** The bootstrapper must leave the user's signing certificate (with private key) and App Group entitlements consistent with what embedded SideStore expects for renewal; certificate replacement is always a deliberate user action (`UpdatePlan.swift`).

## Comparison of Initial Installation Paths *(Experimental — No Live Device Verification)*

| Path | OS / Requirement | Computer Needed? | Pairing Trust Boundary | Current Status / Risk |
|---|---|---|---|---|
| **A. App Store-hosted terminal + loopback + user-consented pairing** *(Issue #12 reference: BariStore [MIT], StikDebug `PAIRING.md`)* | Reported for iOS 27+ on-device pairing workflows; **unverified on live devices here** | No (one-time App Store terminal app) | User initiates pairing on-device; pairing secret stays local on device | **Experimental research candidate only**, pending exact version verification, upstream release/license pin audit, and device qualification |
| **B. Existing trusted pairing record import** | Older iOS versions (where a valid pairing file was previously exported by a trusted tool) | No *at install time* (created earlier) | Pairing file still must match exact UDID and remain unrevoked after iOS updates | **Conditional fallback only** — cannot bootstrap a brand-new unpaired device on older iOS |
| **C. Computer-assisted initial install** *(SideStore official docs)* | Supported broadly across current iOS versions | Yes (one-time setup) | Standard local USB/Wi-Fi pairing on user's own computer | **Required baseline fallback** — must remain documented and supported |

## Security & Trust Audit Checklist (Before Any Prototype Implementation)
1. **Upstream license & pin verification:** Pin exact commits/releases and verify licenses (e.g., BariStore MIT, siboot license & credential flow still to be audited before reusing any code). Do not copy unverified binaries or opaque scripts.
2. **Credential & 2FA boundary:** Apple Account credentials, app-specific passwords, and 6-digit 2FA codes stay strictly between the user and Apple endpoints (or the user-chosen local terminal session). Never pass through Continuum servers or logs (`SigningDiagnostics` omits arbitrary raw error strings and emits only allowlisted typed codes and static messages).
3. **Remote Anisette boundary:** Document clearly whether remote Anisette is used; treat `adi.pb` and GS tokens as sensitive secrets. Offer explicit user consent before selecting a third-party Anisette server.
4. **Release authenticity:** Verify SHA-256, sequence rollback, expiry, and detached signature using `UpdateRelease.swift` + `UpdateKeys.swift` before invoking any installer.
5. **Ambiguous App ID / install handling:** Persist every external registration/install intent using `UpdateJournal.swift` rules; never auto-retry an unanswered App ID creation or install call.
6. **Version honesty:** Gate any UI guidance behind detected iOS version + verified device capability; default to computer-assisted instructions when capability is unknown.

## Outstanding Verification (Device & Upstream)
- Pin and audit exact upstream commits/licenses of BariStore and siboot (outside this offline VM, no network/device ops authorized).
- Verify whether iOS 27+ on-device pairing survives OS point updates, restarts, and expiration recovery.
- Physical-device qualification checklist (only after Phase 3 acceptance and explicit authorization):
  1. Fresh unpaired device state
  2. Initial bootstrap + manifest verification
  3. Pairing file handoff into embedded SideStore (`Minimuxer`)
  4. Interruption / 2FA / wrong-credential / quota-exhaustion recovery
  5. First on-device renewal and recovery after expiry

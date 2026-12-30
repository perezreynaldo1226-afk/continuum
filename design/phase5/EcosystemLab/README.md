# EcosystemLab — Phase 5

Standalone SwiftUI visual study; no real peer discovery, network, account, signing, install, file access, or persistent storage. All apps, data sizes, device states and history are fabricated. Share and Mac are boundary sheets pending Claude's independent study.

Action-first overview, optional connections and 3-slide info. Transfer path: Transfer apps → Show a demo iPad → Choose apps → opt into supported data if desired → Review transfer → Preview transfer request → Waiting for iPad → Done. Local Notebook without a source, Studio with unknown compatibility, and Orbit with simulated incompatibility cannot be selected. Reader has a simulated destination data conflict, so only its link can be selected; data toggles default off. The original is never removed. The sender ends at Waiting for iPad, without an approval button; no request is actually sent. Compatibility findings are fixtures, not actual checks. History records mock request previews only, in memory. Real transfers must stop on unresolved identity, integrity, data conflicts or compatibility; receiver approval and authenticated encrypted transport are prerequisites.

Build on Apple Silicon with iOS simulator SDK:
```sh
sh build.sh /tmp/continuum-ecosystem-study /absolute/path/to/pinned/ContinuumDesign.swift
xcrun simctl install <TEST-SIMULATOR-UDID> /tmp/continuum-ecosystem-study/EcosystemLab.app
xcrun simctl launch <TEST-SIMULATOR-UDID> org.continuum.mock.ecosystemlab
```
Use a test simulator only. Must use new output directory. V1 compiled by Claude; V2 native compilation/render validation pending; one overview and one selected-app review capture sufficient for first pass. No Phase 4 changes.


## Batch 1A shared design foundations

Build requires the canonical `ContinuumDesign.swift` from `d144b3f2302faa8b2faa715b25087e07779aa66a:design/phase5/Design/ContinuumDesign.swift` (blob `5466819583c20e5414e086c3a5f8214791a07cd4`), passed as shown above; no fallback copy. The combined app supplies the file once. Existing artwork colors, spacing values, and radii are retained; explicit continuous corners and shared values require native pixel-equivalence validation against the 20f93df baseline. This migration is simulator-only and not yet natively validated.

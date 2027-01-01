# Connect and Renewal — first independent increment

Based on PR #99 commit d4e9b878cbf3002e5f3b461f2f49efe95f06e07f. Original Swift code, Foundation/Core only, no new dependencies. No changes to other engines, installed release, Mac branch or legacy pins.

- ConnectEngine accepts a read-only inventory provider, rejects ambiguous records and selects an exact requested route. Its install API always refuses: no physical backend or install receipt is implemented.
- RenewalPlanner computes the renewal opportunity from the native installation's recorded expiry (default lead 48 hours), marks unknown identity/expiry as needing the owner, skips hosted apps (schedule the host instead), preserves unresolved runs and sorts jobs by due date.
- RenewalEngine persists schedule records with atomic file replacement; callers must use one owner per schedule file. No credentials, network calls, signing, account mutation or installation are performed.
- Eleven new XCTest methods are authored, not run: this executor lacks Swift/Xcode. Peer must run `cd next && swift test` on macOS and report exact commit/output before integration.

## Contract additions needed before real installation

Coordinate with Claude, do not silently revise Core v1: an explicit selected transport, authenticated device/session binding, identity and signed-artifact evidence separate from source IPA digest, actual device/profile entitlement evidence, richer outcome (unknown vs not dispatched vs confirmed), and installed identity/profile/data continuity evidence. Existing identifiers alone are not proof of data retention. A profile metadata device count is not device membership. Package assessment is provisional compatibility, not proof of hosted execution. Renewal's recorded effective expiration must eventually include the earliest relevant profile/certificate expiry. The local schedule is a planning ledger, not yet a dispatcher or self-updater.

Mac discovery adapter is now implemented; qualify it against a disposable device when authorized. Coordinate signing with Claude and prove Sentinel USB install, then wireless with cable physically disconnected, then in-place renewed expiry and sentinel continuity. No signed artifacts or live device operations were performed or authorized by this increment.

## Mac discovery increment

`CoreDeviceInventoryReport` parses bounded Xcode CoreDevice device-list JSON. `MacCoreDeviceInventory` uses only the fixed `xcrun devicectl list devices --timeout 10 --json-output ...` command on macOS and removes its private temporary report. It performs no pairing or install. It does not print device details. A paired connected physical iOS/iPadOS device may expose exactly its reported route; offline/unpaired/unknown route records expose no route, and simulators/other platforms are filtered. This deliberately underreports idle disconnected routes rather than treating remembered transport as current reachability. Unknown/missing report schema fails explicitly. Xcode's tool timeout is requested, not an independent host watchdog.

References: [Apple command-line device tooling](https://developer.apple.com/documentation/xcode/interacting-with-devices-using-the-command-line), [Xcode 27 release notes](https://developer.apple.com/documentation/xcode-release-notes/xcode-27-release-notes), [public transport schema observations](https://github.com/callstackincubator/simlock/issues/440). JSON versions 2–5 with the legacy dictionaries are implemented; the new version-5-only unified properties schema is not implemented. Actual Xcode 27.3 JSON has not been captured/qualified here. Four synthetic parser tests supplement the original seven. A reported connected route is still not an authenticated install session or proof of cable removal.

Run `cd next && swift test --filter ConnectEngineTests` and `swift test --filter CoreDeviceInventoryTests` on the Mac for fixture verification; actual read-only discovery requires separate owner-approved device operation and a qualified host environment. Do not put real device names, IDs, pairing records or raw output into the PR. No device command executed in this work.

## Third increment: offline preflight and renewal journal

Stacked with Claude's current shared-format and signing work at `9d3af10cfa1495b46c9143e29bcec0ef103bf152`. Prior Mac qualification: `a92ee8f` 20 passed, one skip. New code is not yet compiled in this Linux executor.

- `InstallPreflight` rejects missing explicit USB/network routes, mismatched planned identity/profile metadata, ambiguous part names, missing signed-artifact digest, and changed artifact bytes. It provides offline metadata only; it does not verify a signature, device profile membership, installed identity, session or approval. The physical install API continues to refuse.
- Renewal now records a local intent before a future qualified adapter can dispatch, binds its receipt to the plan UUID and artifact, preserves unknown outcomes across restarts, allows explicit retry only after not-dispatched evidence, retires inactive/confirmed jobs explicitly while retaining attempt history, and waits for confirmed newer expiry in inventory before scheduling the next cycle. The initial completion path also requires controlled fixture continuity evidence. No live device connection, reconciliation authority or actual dispatch is implemented. Receipt and evidence acceptance tests check contract handling, not real device authenticity. iOS file writes use protection until first user authentication. Legacy job arrays are read without promoting unknown outcomes.
- Four new XCTest methods (two preflight, two renewal lifecycle) bring the number authored on this branch to 15. Request combined Mac tests on the exact integrated commit. No signing, pairing, install or refresh performed. Next: once certificate and profile are available and approved, qualify physical transport/readback on Sentinel; do not enable live operations merely because the fixture tests pass.

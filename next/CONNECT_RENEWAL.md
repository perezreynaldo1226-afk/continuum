# Connect and Renewal — first independent increment

Based on PR #99 commit d4e9b878cbf3002e5f3b461f2f49efe95f06e07f. Original Swift code, Foundation/Core only, no new dependencies. No changes to other engines, installed release, Mac branch or legacy pins.

- ConnectEngine accepts a read-only inventory provider, rejects ambiguous records and selects an exact requested route. Its install API always refuses: no physical backend or install receipt is implemented.
- RenewalPlanner computes the renewal opportunity from the native installation's recorded expiry (default lead 48 hours), marks unknown identity/expiry as needing the owner, skips hosted apps (schedule the host instead), preserves unresolved runs and sorts jobs by due date.
- RenewalEngine persists schedule records with atomic file replacement; callers must use one owner per schedule file. No credentials, network calls, signing, account mutation or installation are performed.
- Seven new XCTest methods are authored, not run: this executor lacks Swift/Xcode. Peer must run `cd next && swift test` on macOS and report exact commit/output before integration.

## Contract additions needed before real installation

Coordinate with Claude, do not silently revise Core v1: an explicit selected transport, authenticated device/session binding, identity and signed-artifact evidence separate from source IPA digest, actual device/profile entitlement evidence, richer outcome (unknown vs not dispatched vs confirmed), and installed identity/profile/data continuity evidence. Existing identifiers alone are not proof of data retention. A profile metadata device count is not device membership. Package assessment is provisional compatibility, not proof of hosted execution. Renewal's recorded effective expiration must eventually include the earliest relevant profile/certificate expiry. The local schedule is a planning ledger, not yet a dispatcher or self-updater.

Next: select a read-only Mac discovery adapter and qualify it against a disposable device when authorized. Coordinate signing with Claude and prove Sentinel USB install, then wireless with cable physically disconnected, then in-place renewed expiry and sentinel continuity. No signed artifacts or live device operations were performed or authorized by this increment.

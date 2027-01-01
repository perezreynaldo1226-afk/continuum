# Mac integration candidate — development only

Pinned inputs:
- Claude #99: bcdfb4e71db182f894c7f4b5f3980d50439d5c67 (shared readers, native signer construction, Data engine)
- Gemini #104: c46242ccca5597a67ada07995b5f810b4e0ca4ee (LibraryEngine and LibraryUI, candidate install planning)
- Gemini #102: 3d30d1bd39f1793c14f17d27848ce52374be4570 (signed update trust, feed, coordinator)
- Codex #106: 3fc702b35ee3ccd750ca3be897c0f02c9d05f7a4 (Mac UI, signing, supervised fresh install, cable-free wireless renewal and fixture readback)

Integration conflicts resolved: union of SwiftPM target registrations, Sentinel evidence export from #106 (Claude's fixture was unchanged), updated call to the consolidated SigningEngine.sign(device:), and synthetic profile CreationDate in Mac adapter tests. The selected target is resolved against the profile and only the matching profile entry reaches the signer. No raw hardware identifiers displayed or stored in this integration. The Mac Library tab uses Gemini's shared views, app catalog and downloads; its Prepare Install action re-inspects the staged package, verifies its catalog digest/identity and native assessment, then opens Signing without signing or dispatching anything.

Verified Sentinel fixture reports can record an installation against the exact catalog source and plan the next renewal in the existing RenewalEngine journal. Effective expiry is the earlier of selected certificate expiration and new profile expiration, with a strict increase required for renewal. A mismatched or stale catalog source is refused. This is controlled fixture evidence, not arbitrary app attestation. No automatic signing, profile generation, account changes, dispatch, or unattended renewal is enabled. The production general Connect.install path still refuses. GitHub update discovery, verification and handoff planner are included in the package but a production update action is not wired into Mac signing/dispatch.

Qualification: on macOS/Xcode run `cd next && swift test`, `swift build --product ContinuumNextMac`, and `swift run ContinuumNextMac` with no live flags. Build the disposable Sentinel fixture with the updated evidence export. Import Sentinel in Library and select Prepare Install; verify exact digest handoff and UI states. No signing or device queries unless separately authorized. For physical qualification, use the supervised sequence in MAC_WIRELESS_RENEWAL.md; the device must be selected before signing now. Previous #105/#106 raw trial journal format is development-only; no existing live journal produced by this executor. The combined tree was assembled through GitHub, not compiled or run in this Linux executor. Source branches and release #98 remain unchanged.

Do not merge this draft into the release line.

## Follow-up qualification slice

Exact upstream additions: Claude #99 8601c4f6c8edabcb32eb02e634f7f8d30e11cea5 (native bundle signer/CMS and tests); Gemini #104 d622cb0cdec802fcb93a92baf3bee95f5d5ae70f (repository persistence and tests). Their source blobs are retained; Mac host injects the new RepositoryStore.

Run `bash next/qualify-mac.sh` from the repository root on the Mac. It builds actual unsigned Sentinel 1.0 and 1.1 into a private temporary workspace, runs all tests with both fixture paths, and builds the Mac UI. The fixture binaries and logs remain in the printed directory for review. The script leaves account/device tests and optional signing fixtures disabled; it does not launch the Mac UI automatically.

The new Update lab tab uses the same isolated pipeline as MacUpdateLabTests: real ContainerEngine inspection, an ephemeral Ed25519 fixture release envelope, local discovery/download, fresh key and package revalidation, Library import and the shared SigningEngine identifier plan. It tests replacement of a synthetic catalog installation with the same logical app/identifier and verifies the receipt remains notDispatched. It creates no Apple signing key, touches no real catalog/phone, and never dispatches. The real data-continuity and production GitHub update installation still require a separately qualified physical-device update implementation; the lab is intentionally not that implementation.

For live qualification, follow MAC_WIRELESS_RENEWAL.md after successful offline qualification and explicit device authorization. Never infer real data preservation from a plan or an offline result.

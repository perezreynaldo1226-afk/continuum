# Phase 6 combined functional UI review

This is a draft **offline review target**, not an accepted release or an installation approval. Batch 1 base: 64886f65845e022230d5e3e9adc7125e055a3161. Combines unchanged candidate code from #85 (6c0c643), #86 (faa0c55), #87 (5100c6a), #88 (a98daf8), in that order. Do not apply the four individual candidates again on top of this combined patch.

## Evidence and limits

- Downloaded exact candidate patches from their PR heads and verified byte equality to the local patches.
- Reconstructed the five existing files touched by these patches from reviewed sources and independently verified each SHA-256 against the Batch 1 manifest.
- Applied all four patches in sequence with Git index preimage checks, then combined into a single full-index patch. Forward/reverse replay and whitespace checks passed. 12 paths (5 changed, 7 added); combined patch SHA-256 3d550f4cd2a12795a4e20aa5474b7b9f16523f7fd3b91e9313c06d8a7beac9f6.
- Provisional patch order, seven new-file absence declarations and output manifest updated in this draft only, preserving other manifest entries and SideStore unchanged. Full pinned upstream absence and replay must still be verified by prepare_review.py; never bypass it or accept a digest mismatch.
- Combined static wiring/source extraction check passed with actual renewal/import/repository files whose base digests were verified. Python syntax passed. No Swift executable, full upstream checkout, simulator, package or device was available here.

## Single Mac qualification route

1. Use fresh complete pinned LiveContainer and SideStore checkouts; run the existing prepare_review.py with --apply. This checks exact base files, absence of new files, all patch bytes and the final manifest. If a mismatch occurs investigate; do not disable checks.
2. Run existing run_native_checks.py with both checkouts and --build plus the reviewed host/store schemes. It now includes run_continuum_integrated_tests.py, compiling five fixture executables using actual patched code and the existing limited EngineWorld stand-ins. Reuses the exact nested SourceItem declaration for the Discover helper without creating a live view model. All existing checks remain. No signing.
3. Check real target inclusion and iOS 17 availability, with the existing iOS 15/16 fallback. Run the cross-tab acceptance list below on preview/simulator where feasible (do not claim actual engine execution from preview fixtures). Report unavailable device-dependent cases. Recheck Claude's overlapping Repos and Advanced changes against this target before merge.
4. Only after review and actual native results, decide on packaging. No package signing, Apple account action, device communication, or replacement of installed Continuum is authorized.

## Cross-tab acceptance (pending)

| Journey | Expected |
| --- | --- |
| Library → Settings → Library | Same model; grid/list and grid names persist, VoiceOver app names stay; no date-based launch block |
| Library/Settings → Activity | Actual existing renewal screen, current evidence only, no resend on unknown outcome |
| Activity check with absent/stale/mixed report | Honest timestamps/unknown; original guarded recovery and manager routes still accessible |
| Discover → review package | Real sources; exact selected source/version checked, stale or changed listing stops; original admission and checksum flow unchanged |
| Ecosystem → Share | Exact chosen saved link, native sheet; cancellation changes nothing |
| Ecosystem → Receive → Discover | Explicit local clipboard copy and tab change; no automatic source admission; disabled source state cannot proceed |
| Settings → engine controls, Tweaks, storage | Existing handlers and original restrictions, no duplicated destructive code |
| Dark mode / large text / iPad / iOS 17 | Tap targets, scroll and navigation, no clipped controls |
| Older iOS | Existing engine UI and routes retained |

Transfer, Mac recovery, alternate icons, complete restore, advanced diagnostics, installed source provenance and full design-polish remain unfinished. This branch is first functional increment, not feature completion.

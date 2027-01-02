# iPhone host and signing engine: qualification (Claude)

This file is the offline qualification record for the Container (hosted apps), Data (backups) and on-device Signing
engines on `claude/continuum-next`, plus the plan for the physical tests still to run. Nothing here was run on a
phone. The results come from `swift test` on macOS and from the iOS Simulator (iPhone 18 Pro, Xcode 27.3).

## Fixed in this qualification round

| Finding | Evidence before | Fix | Evidence after |
|---|---|---|---|
| A hosted app's load-time code (library initializers) ran before its keychain was confined, and could read Continuum's keychain | Keyring `Early.c`, a constructor querying Continuum's marker: status 0 (read) | Confine the keychain and CF preferences before `dlopen`, in `HostedRuntime.load` | -25300 (not found) |
| Cookies and web view data were shared by every hosted app, because iOS keys them to Continuum's bundle, not `HOME` | Probe A/B: B saw A's `HTTPCookieStorage` and `WKWebsiteDataStore` cookies | `HostedWebData` swaps `Library/Cookies`, `WebKit`, `HTTPStorages` and `Caches/WebKit` per launch, in two resumable steps; `defaultDataStore` becomes `WKWebsiteDataStore(forIdentifier: app.id)` | Each app sees only its own cookies, in both stores, across launches |
| On iOS, the signer checked only that the signing certificate was attached, not the CMS signature | `verifySigned` had a macOS-only `CMSDecoder` check | `signatureVerifies` uses the profile envelope verifier with detached content, on every platform | Agrees with Apple's decoder (valid, changed content, other certificate, damaged signature); the simulator self-test step 6b verifies |
| Backup problems showed as "The operation couldn't be completed" | Wrong-password restore in the simulator | `HostedAppBackup.Problem` is `LocalizedError` | Test `testProblemsReadAsTheirWords` |
| Data contract tests failed under `umask 077` (a test bug, not a backup bug) | "readable again", "one folder has other rights" | The tests restore or change the folder's own mode | Pass under `umask 077` and the default umask |

## Qualified offline

| Area | Check | Result |
|---|---|---|
| Keychain | Two hosted apps, plus Continuum's marker; the hooks turned off once | Each app sees only its own items; with the hook off, items leak (caught) |
| Keychain at load time | Keyring `Early.c` | Refused after the fix |
| Settings | `UserDefaults`, suites, app groups, CF preferences; redirect turned off once | Per-app domains; with the redirect off, the key lands in Continuum's file (caught) |
| Web data | Probe A/B, both cookie stores | Separate, and persistent per app |
| Reminders | Pending and delivered list, remove, remove-all; removing the app; the filter turned off once | Own only; removal cancels them; with the filter off, the leak is caught |
| Background tasks | Unlisted register and submit | false and `notPermitted`, no abort |
| Orientation, appearance | Landscape-only, dark Probe | Landscape, dark |
| Backups | Use, back up, use, restore; keep the 3 newest; delete and reinstall Continuum, then restore with a typed password | Exact data and settings; wrong password refused; no plain copy left |
| Files shared in | The Give-to-app question; copy into the Inbox | Shown; unit-tested copy, with no overwrite |
| Instant back, return button | Same process after Resume; every button state | Shown (demo-driven, not a finger) |
| Signing identity | Import (a wrong code refused), import again, accessibility, sign, verify, remove | All steps pass on the simulator, with a throwaway identity |
| Signer | Throwaway-certificate tests (`CONTINUUM_ALLOW_TEST_CERTIFICATE=1`) | All pass, including end to end |

## Compatibility: what hosted apps don't get

These aren't available to a hosted app, because it runs inside Continuum's process under Continuum's signature:
- push notifications;
- iCloud;
- Sign in with Apple;
- app extensions (widgets, share and keyboard extensions);
- real app groups shared with other installed apps;
- Home Screen quick actions, and separate app icons;
- multiple windows.

Continuum reports each of these per app (`ContainerEngine.hostedLimits`).

Still shared by all hosted apps:
- notification categories;
- the badge;
- Continuum's notification and privacy permissions (camera, photos and so on are granted to Continuum once).

**Trust boundary.** The separation holds for ordinary apps. A hosted app runs in Continuum's process and sandbox, so
code written to attack Continuum could reach Continuum's files and keychain by other routes, such as `dlsym`. Host
only trusted apps. A stronger boundary needs a separate process.

## Open decision for the owner

- **Renewal while the phone is locked.** The signing key is stored "when unlocked, this device only". While the phone
  is locked, signing (and so automatic renewal) can't run; it waits until the phone is next unlocked. The saved Apple
  session uses "after first unlock". Changing the key's protection to match lets renewal run in the background while
  locked, but the key becomes usable to Continuum whenever the phone has been unlocked once since restart.

## Physical tests (not run; need the owner's approval, on the owner's iPhone)

Prerequisites:
- one reviewed phone revision that includes this branch, #114 and the shared engines;
- Continuum installed by the Mac app (#110) with all 17 keychain access groups;
- the signing identity moved to the phone through the handoff (#112), with the owner's approval;
- test fixtures built with `build-hosted.sh … device` from the same revision.

Record each result as pass or fail with a screenshot or the app's report. **Stop at any failure** and report the
problem report from Engines › Problem reports.

| # | Test | Expected |
|---|---|---|
| 1 | Open Continuum; Engines tab | Opens; no problem reports |
| 2 | Move the identity over (#112); Engines shows it | Stored once; Continuum can sign (no second import) |
| 3 | Add Probe (org.example.probe.a) and run it | Probe's report appears; `me` is its own identifier |
| 4 | Add Keyring twice (two identifiers), with Continuum's marker | Each sees only its own secret; `continuumMarker` and `earlyMarker` are -25300 |
| 5 | Run Probe A, then Probe B (org.example.probe.b) | B's `cookiesSeen` and `webCookiesSeen` are empty; A later sees only its own |
| 6 | The return button by finger: tap the sliver, drag it, open Continuum, then Resume | Same app state after Resume; the button shrinks after 3 s |
| 7 | Probe: Remind Me in 20 Seconds; go home; tap the reminder | Continuum opens Probe (or offers to); Probe shows "Probe got the tap" |
| 8 | Share a file to Continuum with Probe running, and again from Continuum's own screens | Running: Probe shows "Opened …". Otherwise: Give to Probe, then it's in Probe's Inbox |
| 9 | Backups: choose an iCloud Drive folder, set a password, use Probe, reopen Continuum | A `.continuumbackup` appears in iCloud Drive |
| 10 | Remove Probe ("Back Up, Then Remove"), add it again, restore | Probe carries on from its backed-up counts |
| 11 | Probe's PiP and background-audio lines; play, then go home | Report what the phone shows (unsupported in the simulator) |
| 12 | A landscape-only game the owner uses | Opens landscape, no crash |
| 13 | Lock the phone during a renewal (after the decision above) | As decided: waits for unlock, or renews |
| 14 | Apps the owner chooses | Record runs / fails and what fails, per app |

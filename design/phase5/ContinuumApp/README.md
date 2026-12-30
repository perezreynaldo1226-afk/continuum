# Continuum: the five-tab prototype (Phase 5, #65)

One native SwiftUI app with all five tabs, for the iOS Simulator only, on one fictional world. Nothing signs,
installs, uses an account, a device, a file or the network.

| Tab | Source | Owner |
|---|---|---|
| Library | `../LibraryLab/Sources/LibraryLab.swift` | Claude |
| Discover | `DiscoveryLab/Sources/DiscoveryStudy.swift` at `CHATGPT_PIN` | ChatGPT |
| Activity | `ActivityLab/Sources/ActivityStudy.swift` at `CHATGPT_PIN` | ChatGPT |
| Ecosystem | `EcosystemLab/Sources/EcosystemStudy.swift` at `CHATGPT_PIN` | ChatGPT |
| Settings | `SettingsLab/Sources/SettingsStudy.swift` at `CHATGPT_PIN`, with Advanced from `../AdvancedLab` | ChatGPT, Claude |

ChatGPT's files are compiled unchanged, taken by `git archive` from the pinned commit, with `-D CONTINUUM_INTEGRATED`;
each lab's `StandaloneMain.swift` is left out. My Share lab (`../ShareLab`) fills Ecosystem's Share, Receive and Mac slots. The Thread is `../Thread/ContinuumThread.swift` (blob 06dc0e2, as Activity pins).

**Build**: `sh build.sh OUT` inside a clone with the pinned commit. `THEIRS=DIR` takes a review copy of ChatGPT's
`design/phase5` instead, and says so. **Capture**: `sh capture.sh UDID OUT NAME light large -- -fixture "Shared expired"`.

**Launch arguments**: `-fixture "Healthy" | "Shared expired" | "One app expired" | "Status unknown" | "Outcome unclear"`
(Activity's own values, so one argument drives every tab), `-tab library|discover|activity|ecosystem|settings`,
`-journey recover|mac|icon|list|shelf|nonames` (captures only, which can't tap: after three seconds, does what the
matching tap would: Show Recovery, Activity's Mac link, a link to App Icon, or a Library & Appearance change).

## The world (`Sources/World.swift`)

`ContinuumWorld` is an `@EnvironmentObject` on every tab:
- `apps`: twelve installed apps (eleven in the shared group; Terminal keeps its own signature) and one new listing,
  Compass. Studio has an update (1.4 → 1.5). Notebook was added by hand, so it has no source.
- `sources`: Field Notes, Open Studio, Orbit Labs and Pocket Tools (`.example` hosts).
- `groups`, `segments` (for the Thread), `certificate`, `attention` (the Activity badge), `scenario`.
- Cross-tab links: `world.show(.signingGroup(id))` goes to Activity, `.macRecovery` to Ecosystem, `.appIcon` to Settings.
  The receiving tab reads `world.focus`, shows that thing, and calls `world.settle()`.


Settings' preferences live in the shell (`SettingsStudy(…, preferences: $preferences)`): Grid, List and Shelf and
"Show names" change the Library, and the Library's own Grid/List menu writes back.

## Checked at 593c1ec (local Xcode 27.3, simulator only, supplementary)

Plain build, no review copy: no errors, no warnings. All eight labs also build with their own scripts.
`captures/` and `contact-sheet.png`: every journey below, from launch arguments.

| # | Journey | Result |
|---|---|---|
| 02→03 | Shared expired: Library › Show Recovery → Activity, that group | ✓ |
| 04 | One app expired: Show Recovery → Activity, Terminal | ✓ |
| 05→06 | Status unknown: Activity → Mac recovery in Ecosystem (sheet closes) | ✓ via `world.show(.macRecovery)`; the button's tap itself is untested |
| 07, 08 | Discover: Compass new, Studio 1.4 → 1.5, Atlas Open, or Review when its group needs renewal; 4 sources | ✓ |
| 09 | Ecosystem: Review a shared link (Receive slot) | ✓ |
| 10 | Link to Settings › App Icon | ✓ |
| 11–13 | Settings List, Shelf, no names → Library | ✓ |

## Real-tap tests (`uitest.sh`, `UITests/`)

`sh uitest.sh OUTPUT_DIR SIMULATOR_UDID [xcodebuild test options]` builds the prototype unsigned into a disposable Xcode project and runs XCUITest on that simulator. `testReportSmallTargets` and `testHitRegionAudit` print `SMALL-TARGET` and `AUDIT` lines. Simulator only: the tests never sign, install anywhere else or use the network.

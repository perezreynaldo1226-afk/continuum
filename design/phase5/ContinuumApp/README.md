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

ChatGPT's files are compiled unchanged, taken by `git archive` from the pinned commit; each lab's
`StandaloneMain.swift` is left out. The Thread is `../Thread/ContinuumThread.swift` (blob 06dc0e2, as Activity pins).

**Build**: `sh build.sh OUT` inside a clone with the pinned commit. `THEIRS=DIR` takes a review copy of ChatGPT's
`design/phase5` instead, and says so. **Capture**: `sh capture.sh UDID OUT NAME light large -- -fixture "Shared expired"`.

**Launch arguments**: `-fixture "Healthy" | "Shared expired" | "One app expired" | "Status unknown" | "Outcome unclear"`
(Activity's own values, so one argument drives every tab), `-tab library|discover|activity|ecosystem|settings`,
`-journey recover` (captures only: presses Library › Show Recovery after three seconds).

## The world (`Sources/World.swift`)

`ContinuumWorld` is an `@EnvironmentObject` on every tab:
- `apps`: twelve installed apps (eleven in the shared group; Terminal keeps its own signature) and one new listing,
  Compass. Studio has an update (1.4 → 1.5). Notebook was added by hand, so it has no source.
- `sources`: Field Notes, Open Studio, Orbit Labs and Pocket Tools (`.example` hosts).
- `groups`, `segments` (for the Thread), `certificate`, `attention` (the Activity badge), `scenario`.
- Cross-tab links: `world.show(.signingGroup(id))` goes to Activity, `.macRecovery` to Ecosystem, `.appIcon` to Settings.
  The receiving tab reads `world.focus`, shows that thing, and calls `world.settle()`.

Working now: Library › Show Recovery → Activity, the Activity badge, Settings › Advanced → Claude's Advanced screens.

## Status at the pin

`CHATGPT_PIN` is dca3d6b. At that commit SettingsLab doesn't compile, with its own `build.sh` or here
(`SettingsStudy.swift:119`: `grouped(_:)` takes the private `Topic`; `fileprivate func grouped` fixes it). So the
plain build fails; the captures were made with `THEIRS=` a review copy carrying that one word, plus a capture-only
`-picker YES` default that opens the App Icon picker. Captures 10–13 check the icon fixes inside the combined app.

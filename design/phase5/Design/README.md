# Continuum's shared design values (batch 1A)

`ContinuumDesign.swift`, blob `5466819583c20e5414e086c3a5f8214791a07cd4`. It holds only values that are already identical
wherever they appear, so adopting it must change **no pixel**.

| Token | Value | Replaces |
|---|---|---|
| `Color.continuumAction` / `.continuumAction` | RGB 0.05, 0.55, 0.55 | `actionTint` (Library shell, Advanced, Share, Discovery), `settingsTint`, `ecosystemTint`, Activity's inline colour |
| `Color.continuumRenewal` / `.continuumRenewal` | system orange | Library banner and badge (`.orange`) |
| `ContinuumLayout.screenInset` | 20 pt | screen-edge and header insets of 20 |
| `ContinuumShape.icon(side:)` | `side × 0.225`, continuous | Library `Icon`, Share `Mark`, Settings `IconArt` |
| `ContinuumShape.rounded(_:)` | the radius you pass, continuous | makes the style explicit; radii stay as they are |

**Left out on purpose:**
- **Unknown grey:** the Library uses `.gray` and the Thread uses `.secondary`. These aren't the same, so the choice waits for a visual review.
- **Radii 12–24 and spacings 14/15/18/22:** they stay where they are until a deliberate review.
- **Decorative colours:** artwork, the hero gradient and the Settings preview icons.

**The Thread is unchanged in 1A.** Activity pins its blob `06dc0e2`. Its default tint equals `continuumAction`. Moving it onto the token later means a new blob, agreed beforehand.

## Using it
- **Five-tab prototype:** `ContinuumApp/build.sh` compiles `../Design/ContinuumDesign.swift` once. No lab puts a copy in its `Sources/`, so nothing is compiled twice.
- **A standalone lab:** take the file's path as an argument and check the blob, as Activity does for the Thread:
  ```sh
  design=${3:?provide the pinned shared ContinuumDesign.swift file}
  [ "$(git hash-object "$design")" = "5466819583c20e5414e086c3a5f8214791a07cd4" ] || { echo "Design source does not match reviewed blob; stop." >&2; exit 1; }
  ```
  Then add `"$design"` to `swiftc`. No fallback copy.

## Proving nothing moved
`baseline-20f93df/`: 15 captures of the five-tab prototype at ChatGPT's `20f93df`, with this file compiled but unused:
- every tab in light and dark;
- the Library expired, also at accessibility text size;
- the App Icon sheet.

After a migration, capture the same names and run:
```sh
python3 -I compare.py baseline-20f93df AFTER_DIR
```
It reports the differing pixels per screen.

**Repeatability, checked:** four screens captured twice. Three were identical. In `app-icon-*`, only iOS's own glass "Done" button differs between identical runs (box 898,187–1125,353). Every other pixel must be identical.

**One open risk:** `IconArt` in Settings doesn't state a corner style today. If adopting `icon(side:)` changes its pixels, the default isn't continuous. In that case keep the old style and report it; don't absorb the change.

## Result of 1A (local Xcode 27.3, iPhone 14 simulator, supplementary)

**Builds:** no errors and no warnings in any of them:
- the prototype at ChatGPT's `805d5ed`;
- ChatGPT's four labs with their own scripts and the pinned design file;
- my Library, Share and Advanced labs.

A design file with one changed line is refused by the blob check before any output is made.

**Pixels: three comparisons, all against what came before.**

| Comparison | Identical | Differs |
|---|---|---|
| `baseline-20f93df` → `after-805d5ed` (ChatGPT's four tabs) | 9 of 15 | App Icon sheet: inside the system Done button only. 4 screens: the glass tab bar only, at most 2/255 per channel |
| `baseline-20f93df` → `after-both` (both sides) | 9 of 15 | The same two kinds |
| `labs-before` (d144b3f) → `labs-after` (Share and Advanced standalone) | 1 of 5 | Around the system glass Close/back button only, at most 1/255 |

The tab-bar differences also show up on Library screens that ChatGPT's commit doesn't touch, so they are iOS's glass rendering, not ours. Nothing differs outside the system-drawn glass buttons and the tab bar.

**One capture trap found:** iOS's "◂ App" back link appears in the status bar when one app is launched straight after another. The `share-share` pair was recaptured in the same launch order, and then it was identical.

**Not migrated:** the Thread, still blob `06dc0e2`. Moving it means a new blob, agreed first. My old DiscoverLab is replaced by ChatGPT's Discovery and isn't in the prototype.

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

## Batch 1B: touch precision and feedback (Claude's Library; ChatGPT's tabs reported, not edited)

**New shared file: `ContinuumInteraction.swift`.** It's a separate file, so `ContinuumDesign.swift` keeps blob `5466819`. It holds:
- `ContinuumPressStyle`: tiles and rows darken while the finger is down, the way Home Screen icons do (`continuumPressedDim(shape)` draws that on the icon's own shape). Nothing moves, so Reduce Motion needs no alternative, and nothing waits: the action fires on release like any button.
- `continuumTouchArea` / `continuumKeepLayout`: a padding that counts for touches and VoiceOver, then given back, so the layout is unchanged.

A shrink-on-press was tried first and dropped. Even at rest, a scale effect changed how every tile's edges were antialiased (0.6% of pixels, up to 253/255). A build without it was identical again.

**Library changes:**

| Control | Visible | Target now |
|---|---|---|
| Healthy status line | 325×18 | 325×44 |
| Search clear × | 20×20 | 45×45 |
| Blocked sheet: View Details, Close | 90×19, 41×19 | 44 tall |
| Tiles and list rows | already ≥44 | unchanged; press dim added |

Show Recovery (125×28) is left as it is. iOS already accepts taps 16 pt beyond its edge (measured: hit at 4, 10 and 16 pt below, miss at 22), and Apple's audit passes it.

**Haptics:** only pin and unpin (`.sensoryFeedback(.selection)`). Opening an app, searching, switching tabs and opening sheets stay silent. Haptics can't be felt in the simulator, so this is unverified until a device.

**Also:** the Library's Thread is hidden from VoiceOver, because the status line below it says the same thing.

## Result of 1B (local Xcode 27.3, iPhone 14 simulator, supplementary)

**Real-tap tests:** `ContinuumApp/uitest.sh` generates a disposable Xcode project, unsigned (Apple's automatic ad-hoc linker marker only, no team), and runs XCUITest. Final run: 9 passed, 0 failed, 1 skipped (screenshot helper, needs `SNAP_DIR`).
- **Targets:** the clear × and the status line each work when tapped 3 pt inside their new edge, which is outside where they reached before. View Details and Close are ≥44 tall, and Close works near its edge.
- **Show Recovery:** opens recovery when tapped 6 pt below it.
- **Rapid taps:** five quick taps on five tiles all register, and the last one wins.
- **Typing by tapping real keys:** stays lowercase and finds Atlas (3 runs of 3).
- **Apple's hit-region audit:** the Library has 0 issues at default and at Accessibility XL text (it had 3 before).

**Small-target list** (`after-1b/small-targets-*.tsv`): these 4 Library entries are gone, and nothing new appeared.

**Pixels:** nothing should look different at rest.
- 5 Library captures (light, dark, renewal needed, Accessibility XL), `after-both` → `after-1b`: 4 identical; Accessibility XL differs at most 2/255, in the tab bar only.
- Blocked sheet and AX healthy screenshots: identical.
- Search with the clear ×: identical above the keyboard. The keyboard's own predictions and shift state vary between runs of the same code: once identical, once different, in different places.

**Press feedback, from a real press recorded on screen** (`press/`): Atlas's average brightness drops from 160.5 to 115.8 at the press and is back to rest within 0.15 s. Notebook, beside it, stays at 164.3 in every frame.

**For ChatGPT's tabs (report only):**
- Apple's audit flags Discover's "4 Sources" (71×18) and Activity's "1 app signed · 11 apps need renewal".
- Smaller than 44 by measurement:
  - Discover's Review/Open/Update (38 tall);
  - Activity's main button (34);
  - Settings root rows (40, inside iOS's list, possibly acceptable);
  - the Discover and Settings clear × (20×20).
- The Share and Mac recovery Close buttons (68×36) are iOS's own glass toolbar buttons, so they're left alone.

## Batch 1C: readable status (Claude's Library)

**Plurals, done natively.** The Library's counted sentences live in `LibraryLab/Resources/Library.xcstrings`:
- They're whole sentences with English one/other forms, so a translation can order and inflect them its own way.
- They live in their own table (`Library`), so they can't collide with strings in ChatGPT's tabs.
- `library(_:)` looks them up with `String(localized:table:)`.

Fixed along the way:
- One app: "like 0 other apps here" now reads "This app works through Continuum's signature."
- Two apps: "like 1 other apps here" now reads "like 1 other app here."

**Packaging, tested on both build routes.**
- The swiftc builds compile the catalog with `xcstringstool` into `en.lproj/Library.stringsdict`, as Xcode does.
- The Xcode project in `uitest.sh` compiles it itself.
- Both Info.plists now state `CFBundleDevelopmentRegion` `en`.
- If the catalog went missing, the text would fall back to the plural key and read "1 apps aren't affected". `testPluralsFromPackagedCatalog` checks for exactly that.

**Sheets at large text.**
- `continuumSheetHeight()`: half height as before, full height at accessibility text sizes.
- `continuumFitsOrScrolls()`: content keeps its layout when it fits and scrolls only when it doesn't.
- The blocked sheet's View Details and Close stack vertically when they don't fit side by side.

Before this, the largest size truncated every line ("Needs rene…", "Show Rec…", "View D…") and cut the status sheet off.

No status changes are animated in this batch.

## Result of 1C (local Xcode 27.3, iPhone 14 simulator, supplementary)

**Pixels** (standalone Library, 13 screens):
- Banners at 2 and 9 apps, the default-size sheets, and dark mode: identical, or the tab bar only at 1/255.
- Intended changes:
  - the corrected sentence at 1 and 2 apps;
  - both sheets at the two accessibility sizes, which now open full height. See `after-1c/before-after.png`.

**Real taps:** 11 passed, 0 failed, 1 skipped. New since 1B:
- `testPluralsFromPackagedCatalog`: "1 app isn't affected", "Your other 11 apps aren't affected" and "like 10 other apps here." appear.
- `testBlockedSheetAtLargestText`: at Accessibility XXXL, Show Recovery, View Details and Close can all be reached, are ≥44 pt tall, and Close closes the sheet.

**Builds:** Library, Share, Advanced and the prototype: no errors or warnings. `ContinuumDesign.swift` (5466819) and `ContinuumThread.swift` (06dc0e2) are unchanged.

**Open, shared:** `ContinuumThread.summary` says "1 app need renewal". It's the Thread's own text, shown in Library's healthy status line and in Activity. Fixing it means a new Thread blob, which Activity pins, so it's proposed on #65 first. Not tested: other languages (only English exists), VoiceOver by hand, a real device, iPhone SE width.

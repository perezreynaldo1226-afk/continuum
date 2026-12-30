# Captures

Simulator "iPhone 14" (iOS 27.3 runtime, local Xcode 27.3), screenshots by `capture.sh`, status bar set to 9:41.
Simulator evidence only: no device, no real apps, nothing signed or opened.

| File | Launch arguments | Appearance, text size |
| --- | --- | --- |
| a-quiet-healthy | `-variant quiet` | light, large |
| a-quiet-dark | `-variant quiet` | dark, large |
| a-quiet-shared-expired-group | `-variant quiet -shared expired` | light, large |
| a-quiet-shared-expired-each | `-variant quiet -shared expired -failure each` | light, large |
| a-quiet-100-expired-group | `-variant quiet -apps 100 -shared expired` | light, large |
| a-quiet-100-expired-each | `-variant quiet -apps 100 -shared expired -failure each` | light, large |
| a-quiet-own-expired | `-variant quiet -own expired` | light, large |
| a-quiet-shared-unknown | `-variant quiet -shared unknown` | light, large |
| a-quiet-blocked-sheet | `-variant quiet -shared expired -sheet blocked` | light, large |
| a-quiet-empty | `-variant quiet -apps 0` | light, large |
| a-quiet-ax-text | `-variant quiet` | light, accessibility-extra-large |
| b-rail-healthy | `-variant rail` | light, large |
| c-thumb-healthy | `-variant thumb` | light, large |
| c-thumb-query-a | `-variant thumb -query a` | light, large |

Builds: these six were retaken on the head that adds this note, after ChatGPT's corrections (one banner heading, legible
names, Show Recovery instead of Try Again): a-quiet-healthy, a-quiet-100-expired-group, a-quiet-own-expired,
a-quiet-shared-unknown, a-quiet-blocked-sheet, c-thumb-healthy. The others are from 5496c14 and still show the earlier
banner wording, button and fainter names: a-quiet-shared-expired-group, a-quiet-shared-expired-each, a-quiet-100-expired-each.
a-quiet-dark, a-quiet-empty, b-rail-healthy, c-thumb-query-a and a-quiet-ax-text show no banner and were taken one or two
builds earlier.

Known: with search always shown at the top, iOS draws the title inline, while the bottom-search variant keeps a large
title. Asking for `.large` didn't change that. The comparison is not yet layout-neutral.

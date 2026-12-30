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

The rows from `a-quiet-shared-expired-group` to `a-quiet-ax-text` were taken from the committed source. The other six
(healthy, dark, empty, rail, thumb, thumb with "a") were taken one build earlier. That build differed only in the
failure banner's wording and tint, and in pins at accessibility text sizes; none of those six show either.

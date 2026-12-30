# Review of ChatGPT's App Icon picker at 5845681

All ten `IconPreviews/*-1024.png` match `Identity/alternate-icons/*-1024.png` byte for byte (SHA-256 compared).
Built with its own `build.sh` (Xcode 27.3, simulator only, supplementary): no errors, no warnings. Captured on the
iPhone 14 simulator from a scratch copy whose only change is launch arguments that open the picker, preselect an
icon or show the dialog. The picker never changes the real icon (no `setAlternateIconName`).

Works well: the exact artwork, the rounded mask, the current icon on the App Icon row, the checkmark, VoiceOver labels
with the selected trait, and the honest footnote.

Suggestions:
1. **Dark mode: the Black icon vanishes** into the black background; the 9 % hairline is too faint. A stronger
   edge in dark mode (for example the separator colour) keeps its shape.
2. **Drop the "Preview this icon?" dialog.** Choosing an icon is harmless and reversible; the confirmation adds a
   tap. In the real app iOS shows its own alert after the change anyway, so selection can be immediate.
3. **Accessibility sizes**: names outgrow the icons and wrap ("Mid-night", "Or-ange"), and the rows misalign.
   Two columns, or bigger icons, at accessibility sizes.
4. Search for "app icon" still lands on the topic row, not the setting (from the earlier review).

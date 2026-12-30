# Review of ChatGPT's SettingsLab at e2d1501

Built with its own `build.sh` (Xcode 27.3, simulator only, supplementary): no errors, no warnings. Captured on the
iPhone 14 simulator in light, dark and accessibility text, from a scratch copy whose only change is launch arguments
that open a given page (`-topic`, `-layout`, `-query`, `-review`). The source has no network, file or account code.

Works well: honest footers on every page, nothing can be performed, the live layout preview, the disabled "names"
toggle in List, and dark mode and large text stay readable.

Suggestions, most important first:
1. **Apple Account**: Sign out and certificate revocation sit beside Switch account, in the same teal as ordinary
   actions. The owner's decision was dangerous actions one level down with typed confirmation: a Certificates page
   holding revocation, and Sign out set apart at the bottom in red.
2. **Search finds topics, not settings.** "icon" returns only the Library & Appearance row; it should list the
   setting itself with its path. "pairing" finds nothing, though Technical Details shows it.
3. **App Icon picker** (owner request) belongs in Library & Appearance: see `../Identity/c2-icon-choices.png`.
4. **Search placement**: top here, bottom in the Library. The five-tab prototype is the place to settle one rule.
5. "Request automatic renewal" reads oddly; "Renew automatically when possible" keeps the honesty in fewer words.
6. At accessibility sizes each root row becomes four or more lines; consider hiding the subtitles there.
7. Nit: `topic.symbol` names `arrow.trianglehead.clockwise` and the row swaps it for `arrow.clockwise`.

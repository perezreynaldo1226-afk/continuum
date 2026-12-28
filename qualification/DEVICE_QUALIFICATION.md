# Physical-device qualification (not executed)

For the step by step version, see [IPHONE_CHECKLIST.md](IPHONE_CHECKLIST.md).

Prerequisites: exact integrated commit, full clean pinned-source replay, native
tests and both unsigned Xcode builds passing, independent review, separate
owner authorization for any signed installation. Record iOS/build/device and
installation method; use disposable test apps and a test account. Do not include
credentials, pairing records, personal logs or signed binaries in the repository.

| Scenario | Expected evidence |
| --- | --- |
| Initial setup and cold launch | Host and signing manager open; reported app state is explicitly advisory. |
| Selective renewal | Paused apps are skipped; explicit renewal and expiration changes agree with independent installed-profile evidence. |
| Refresh and install interruption | Disconnect before dispatch, during upload, after dispatch and before reply; no ambiguous mutation is automatically repeated. |
| Upload failure and retry | Disconnect during an upload: nothing is installed, no restart is needed, and a retry installs only its own files. Repeat for IPA and app-bundle uploads on both gateways. |
| Upload leftovers | Record free space before and after a successful install and after failed uploads. Each attempt has its own staging folder (one uniquely named file for an IPA sent through libimobiledevice) and the pinned gateways cannot delete it, so note what iOS removes and when. |
| Self-renewal / replacement | Exact replacement profile and draft token reconcile on startup or through the existing refresh intent before any new device mutation; mismatch preserves pending state and does not report success. |
| Recovery after process death | A reserved but undispatched transaction can recover; dispatched ambiguous work remains blocked pending valid evidence. |
| Restart recovery | Pending maintenance is not silently cleared; documented confirmation and evidence govern recovery. |
| Opening the signing manager while pending | After a self-replacement or an interrupted install, Manage signed apps in the Renewal tab opens SideStore, which settles a matching replacement and refuses other device changes. The share sheet, sidestore links, shortcuts and the SideStore button stay blocked, as do apps. |
| First restart counts | Interrupt an install and restart without opening the Renewal tab: the pending status can be cleared after that one restart. |
| Closing a crashed app | Crash an open app, then close its window with the close button and from the Renewal tab: the window goes away once, and its slot frees only after the app is confirmed gone. |
| Warm apps | Three distinct guests at most, fourth denied; repeated launch does not create a duplicate. |
| Guest death and close | Closing stays pending until exit evidence; force termination and late PID callback do not remove a new session. |
| Cross-process contention | Simultaneous renewal, install, uninstall and launch cannot overlap incompatible operations; no second signing manager during active refresh. |
| Shortcuts / share routes | Direct launches and share-extension signing-manager paths honor admission and do not overwrite unrelated pending launch information. |
| Open apps in the library | An open app shows a badge and can be closed from its menu; the badge goes away once the app has ended. Uninstalling it, or replacing it with an IPA, is refused until then and deletes nothing. |
| App replacement | Replacing an app keeps its settings and data. If the new version cannot be signed, or the app is stopped during the install, the installed version still opens. |
| App changes and signing | While one LiveContainer copy signs a shared app, another copy refuses to change it. After the first copy is force-closed, the change works. |
| App changes and launches | While one LiveContainer copy installs over, moves or uninstalls a shared app, another copy refuses to open it, then opens it normally afterwards. |
| Welcome and setup | A new installation shows the welcome sheet once; an installation with apps never does. A link that starts the app, or arrives while the sheet is open, comes first. Steps tick off after importing a certificate, adding an app and opening it. |
| Settings pages | Every earlier option is in Settings or under Advanced, and keeps its saved value. |
| Tab order | A fresh install shows Apps, Repos, Renewal, Tweaks and Settings. After an update, Repos has the place Sources had in a saved order, stays hidden if Sources was hidden, and other tabs are unchanged. |
| Repositories | Repositories saved in Sources are in Repos after an update. A repository link opens Repos and asks before adding; a second LiveContainer explains where to open it. Installing from Repos opens the usual install steps. |
| Shared tweaks | While an app that uses a tweak folder is open, that folder and the tweaks for all apps cannot be changed or signed, from any LiveContainer copy; other folders can. |
| Renewal list and history | Each signed app, its date, paused state and latest result match the signing manager. A renewal that was cut off shows no result, not success. A summary written by the previous version shows totals only until the signing manager opens. |
| Bridge | Progress, terminal results and timeout correlate to request; lost reply, cancellation and peer exit do not become false success. |
| Persistence | Journal, policy, and database changes survive restarts; storage failures fail closed. |

Stop on ambiguous device mutations, unrecoverable maintenance or incorrect
profile evidence. Do not use a production account or release a signed artifact
as part of qualification.

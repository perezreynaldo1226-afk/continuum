# Physical-device qualification (not executed)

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
| Self-renewal / replacement | Exact replacement profile and draft token reconcile on startup or through the existing refresh intent before any new device mutation; mismatch preserves pending state and does not report success. |
| Recovery after process death | A reserved but undispatched transaction can recover; dispatched ambiguous work remains blocked pending valid evidence. |
| Restart recovery | Pending maintenance is not silently cleared; documented confirmation and evidence govern recovery. |
| Warm apps | Three distinct guests at most, fourth denied; repeated launch does not create a duplicate. |
| Guest death and close | Closing stays pending until exit evidence; force termination and late PID callback do not remove a new session. |
| Cross-process contention | Simultaneous renewal, install, uninstall and launch cannot overlap incompatible operations; no second signing manager during active refresh. |
| Shortcuts / share routes | Direct launches and share-extension signing-manager paths honor admission and do not overwrite unrelated pending launch information. |
| Bridge | Progress, terminal results and timeout correlate to request; lost reply, cancellation and peer exit do not become false success. |
| Persistence | Journal, policy, and database changes survive restarts; storage failures fail closed. |

Stop on ambiguous device mutations, unrecoverable maintenance or incorrect
profile evidence. Do not use a production account or release a signed artifact
as part of qualification.

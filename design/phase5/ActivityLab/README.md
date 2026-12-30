# ActivityLab — independent Phase 5 design concept

Native SwiftUI simulator-only mock; separate from LibraryLab and all shipped code. Uses the same fictitious 11 shared + 1 independent app signatures. The fixture selector previews healthy, shared expired, individual expired, unavailable status, and a prior request with unknown outcome. No account, networking, signing, install or device APIs. Activity V3 consumes Claude's single shared Thread source at `bdf0c1b1a18651afcf3e5a776d878b6757f88960:design/phase5/Thread/ContinuumThread.swift`. The build script checks the Git blob ID `06dc0e2f24e766c9472b3f1f0f0b4c449daed2ef` before compiling. No copy is maintained in this branch. Readiness means signature status, not proof of launch.

Build on an Apple Silicon Mac with an installed iOS simulator SDK:

```sh
sh build.sh /tmp/continuum-activity-study /absolute/path/to/pinned/ContinuumThread.swift
xcrun simctl install <YOUR-TEST-SIMULATOR-UDID> /tmp/continuum-activity-study/ActivityLab.app
xcrun simctl launch <YOUR-TEST-SIMULATOR-UDID> org.continuum.mock.activitylab
```

Use an isolated test simulator. Build refuses an existing output app; choose a fresh path. No physical device, signing, or production integration. V1 was compiled and captured by Claude on Xcode 27.3. V2 was compiled and captured by Claude; V3 has not yet been compiled or visually verified. Obtain the Thread file from a checkout of the exact reviewed commit (or export it using `git show bdf0c1b1a18651afcf3e5a776d878b6757f88960:design/phase5/Thread/ContinuumThread.swift` into a temporary file). Launch a specific fixture with `xcrun simctl launch <UDID> org.continuum.mock.activitylab -fixture 'Outcome unclear'` (or `Healthy`, `Shared expired`, `One app expired`, `Status unknown`). First milestone: a single healthy capture, then one unknown-outcome capture if convenient, only after the owner agrees to the design direction.

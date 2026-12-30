# ActivityLab — independent Phase 5 design concept

Native SwiftUI simulator-only mock; separate from LibraryLab and all shipped code. Uses the same fictitious 11 shared + 1 independent app signatures. The fixture selector previews healthy, shared expired, individual expired, unavailable status, and a prior request with unknown outcome. No account, networking, signing, install or device APIs. The proportional thread is a tentative shared visual identity and will be supplied as a separate component by Claude; Activity V2 deliberately omits the old decorative divider. Readiness means signature status, not proof of launch.

Build on an Apple Silicon Mac with an installed iOS simulator SDK:

```sh
sh build.sh /tmp/continuum-activity-study
xcrun simctl install <YOUR-TEST-SIMULATOR-UDID> /tmp/continuum-activity-study/ActivityLab.app
xcrun simctl launch <YOUR-TEST-SIMULATOR-UDID> org.continuum.mock.activitylab
```

Use an isolated test simulator. Build refuses an existing output app; choose a fresh path. No physical device, signing, or production integration. V1 was compiled and captured by Claude on Xcode 27.3. V2 has not yet been compiled or visually verified. Launch a specific fixture with `xcrun simctl launch <UDID> org.continuum.mock.activitylab -fixture 'Outcome unclear'` (or `Healthy`, `Shared expired`, `One app expired`, `Status unknown`). First milestone: a single healthy capture, then one unknown-outcome capture if convenient, only after the owner agrees to the design direction.

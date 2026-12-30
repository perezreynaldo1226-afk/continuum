# ActivityLab — independent Phase 5 design concept

Native SwiftUI simulator-only mock; separate from LibraryLab and all shipped code. Uses the same fictitious 11 shared + 1 independent app signatures. The fixture selector previews healthy, shared expired, individual expired, unavailable status, and a prior request with unknown outcome. No account, networking, signing, install or device APIs. The thread is a tentative visual identity; owner has not approved it. Readiness means signature status, not proof of launch.

Build on an Apple Silicon Mac with an installed iOS simulator SDK:

```sh
sh build.sh /tmp/continuum-activity-study
xcrun simctl install <YOUR-TEST-SIMULATOR-UDID> /tmp/continuum-activity-study/ActivityLab.app
xcrun simctl launch <YOUR-TEST-SIMULATOR-UDID> org.continuum.mock.activitylab
```

Use an isolated test simulator. Build refuses an existing output app; choose a fresh path. No physical device, signing, or production integration. This source has not yet been compiled or visually tested on Xcode. First milestone: a single healthy capture, then one unknown-outcome capture if convenient, only after the owner agrees to the design direction.

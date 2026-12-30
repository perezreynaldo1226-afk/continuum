# Share lab (Phase 5 Ecosystem, #65): sharing, receiving and Mac-assisted recovery

Claude's part of Ecosystem; ChatGPT's EcosystemLab owns the overview and own-device transfer. A SwiftUI study for the
**iOS Simulator only**, with fictional data. It sends, receives, fetches, pairs, connects to a Mac and installs nothing.

- **Share** sends a link to where an app is published, never the app or its data. The screen shows the message and
  lists what isn't included.
- **Receive** treats a shared link like any other source: "Continuum can't confirm who sent it". The source is
  previewed before it's added, and the app goes through the normal review. A source that isn't secure is refused, as in
  DiscoverLab.
- **Mac recovery** is what Activity offers when this iPhone can't repair something on its own, here a lost pairing. It
  needs the Mac once, with approval on both devices. Continuum for Mac is a future, optional companion.

    sh build.sh OUTPUT_DIR
    xcrun simctl install DEVICE OUTPUT_DIR/ShareLab.app
    sh capture.sh DEVICE SHOTS NAME light large -- -screen share|receive|receive-known|mac

Captures: iPhone 14 simulator, iOS 27.3, local Xcode 27.3, default text size: `s-share`, `s-receive`, `s-mac` (light)
and `s-receive-dark`. The receive capture was taken one build before the heading fix, which doesn't affect it.

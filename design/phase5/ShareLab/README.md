# Share lab (Phase 5 Ecosystem, #65): sharing, receiving and Mac-assisted recovery

Claude's part of Ecosystem; ChatGPT's EcosystemLab owns the overview and own-device transfer. A SwiftUI study for the
**iOS Simulator only**, with fictional data. It sends, receives, fetches, pairs, connects to a Mac and installs nothing.

- **Share** sends a link to where an app is published, never the app or its data. The screen shows the message and
  lists what isn't included.
- **Receive** treats a shared link like any other source: "Continuum can't confirm who sent it". The source is
  previewed before it's added, and the app goes through the normal review. A source that isn't secure is refused, as in
  DiscoverLab.
- **Share** always includes the plain source address and how to add it by hand, so it works even where a link can't open
  Continuum directly (Universal Links need an entitlement free signing likely lacks; unverified).
- **Mac recovery** is what Activity offers when this iPhone can't repair something on its own, here a lost pairing. It's
  a *proposed* recovery: the Mac tries, this iPhone checks the result, and nothing happens without approval on both. What
  it can repair, and what it leaves untouched, must be tested before it's offered. Continuum for Mac is a future, optional
  companion.

    sh build.sh OUTPUT_DIR
    xcrun simctl install DEVICE OUTPUT_DIR/ShareLab.app
    sh capture.sh DEVICE SHOTS NAME light large -- -screen share|receive|receive-known|mac

Captures: iPhone 14 simulator, iOS 27.3, local Xcode 27.3, default text size: `s-share`, `s-receive`, `s-mac` (light)
and `s-receive-dark`. `s-share` and `s-mac` are from the head that adds this sentence; `s-receive` and `s-receive-dark` are from d7da086, and nothing they show has changed.

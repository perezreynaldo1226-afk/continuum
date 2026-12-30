# Discover lab (Phase 5.2, #65): Claude's alternative Discovery and source management

A SwiftUI study for the **iOS Simulator only**, with fictional sources and apps. It fetches, adds, shares, downloads,
signs and installs nothing. Every action is simulated and says so. It's the counter-proposal to ChatGPT's DiscoveryLab
(241ee91), not a replacement; Rey chooses.

The ideas it tests:
- **Ordered by what changed for you, not by a featured pick.** First updates for apps you have, then new this week (dated),
  then each source as a shelf. Sources don't curate, so nothing claims to be "featured".
- **Every app shows its relation to your Library**, as one action: Open, Update or Get.
- **The same app from two sources is listed once** ("Field Notes +1").
- **Bottom search**, as in the Library (the owner's choice), and the one action colour from ContinuumThread.
- **Sources live behind one quiet entry.** Each shows its host, its app count and when it was last read; one that couldn't
  be reached says so, and its shelf still shows what it listed then.
- **Adding a source shows a preview first** (name, host, app count, HTTPS, overlap) and says plainly that adding installs
  nothing. Removing a source never removes apps. Sharing is a plain link.

    sh build.sh OUTPUT_DIR
    xcrun simctl install DEVICE OUTPUT_DIR/DiscoverLab.app
    sh capture.sh DEVICE SHOTS NAME light large -- -screen browse|sources|add|empty|refused|changed

# Library lab (Phase 5 design study, #65)

A native SwiftUI study of the Library screen, built for the **iOS Simulator only**. It uses 0, 12 or 100 pretend apps. It
signs, installs, launches, reads an account, pairs and uses the network **not at all**: every "open" and "try again" is
simulated and says so on screen. It is not part of Continuum and nothing here is shipped.

Its states follow ChatGPT's V3 semantics (`chatgpt/phase5-library-interaction-study`, ed88953):
- no healthy app gets a signing mark, including one signed on its own;
- expired is dimmed; unknown is dimmed less, with a dashed outline, so it doesn't look like a confirmed expiry;
- one banner counts what needs renewal, what can't be checked and what opens;
- Return in search opens an app only when exactly one matches and it's ready;
- with full pins the menu offers "Replace a Pin…".

## Build and run

    sh build.sh OUTPUT_DIR                     # swiftc for arm64 iOS 17 simulator; no Xcode project, no signing
    xcrun simctl install DEVICE OUTPUT_DIR/LibraryLab.app
    sh capture.sh DEVICE SHOTS NAME light large -- -variant quiet -shared expired -failure group

## Launch arguments

| Argument | Values | Meaning |
| --- | --- | --- |
| `-variant` | `thumb` (default), `quiet`, `rail` | search at the bottom, results stacked upward (the owner's choice); search at the top; the earlier rail |
| `-shared` | `ready`, `expired`, `unknown` | the signature the apps inside Continuum share |
| `-own` | `ready`, `expired`, `unknown` | Terminal's own signature |
| `-failure` | `group`, `each` | one banner with quiet dimming, or also a mark on every affected app |
| `-apps` | `0`, `12`, `100` | how many pretend apps |
| `-query` | text | search text at launch |
| `-sheet` | `blocked`, `status` | open the "can't open yet" sheet or the status detail |

An app that differs from its group (Terminal expired while the shared signature is fine) is always marked, in both
`-failure` styles.

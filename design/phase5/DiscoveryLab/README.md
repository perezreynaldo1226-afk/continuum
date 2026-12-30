# DiscoveryLab — Phase 5 visual study

Standalone SwiftUI simulator concept, separate from LibraryLab, ActivityLab, and production code. All sources, app names, details and artwork are fictional fixtures. Artwork is illustration, not repository-supplied screenshots. The featured item is the first fixture, not a ranking or personalized recommendation. Search and filters operate only on source-linked fixtures. Details show the source/version and installation review with unknown cost. There are no downloads, network requests, account operations, signing, or installs.

Source management is a separate Claude design study; the Sources button here opens a simple fixture selector. No real add/remove/share functionality.

Build on Apple Silicon Mac with iOS simulator SDK:
```sh
sh build.sh /tmp/continuum-discovery-study
xcrun simctl install <TEST-SIMULATOR-UDID> /tmp/continuum-discovery-study/DiscoveryLab.app
xcrun simctl launch <TEST-SIMULATOR-UDID> org.continuum.mock.discoverylab
```

Use only a test simulator. Output app directory must not exist. Source has not yet been compiled or visually validated. First review: browse and app detail only; compare with Claude's alternative concept before expanding. Later: per-source refresh/empty/error, app/developer metadata and screenshot provenance, deduplication, iPad/accessibility, actual ledger-derived install requirements, safe source sharing. No live enhancements in this lab.
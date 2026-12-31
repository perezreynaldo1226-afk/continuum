# Phase 6 — Ecosystem first functional slice

Candidate only: not registered in qualification manifests, not compiled or device-qualified.
Apply after Batch 1 (64886f6) and the Settings candidate #87 (shell blob 0113394). Other candidate batches #85/#86 remain prerequisites for the full interface. Replay of the shell at these exact blobs and forward/reverse git apply checks passed locally; Swift is unavailable here.

## Scope
- Native ShareLink of a single saved repository address, after explicit selection and review. Existing ReposPolicy defaults and ReposURLValidator are the only source/URL rules read; no network or package sharing.
- Received URL typed or pasted manually, format checked only; explicit copy-and-open goes to Discover. Existing admission is unchanged. Never reads the clipboard automatically or injects into pending repository/installation state. Clipboard write is local-only and expires after five minutes.
- Connection / transfer / Mac features are unavailable rather than fake actions. Activity navigation routes to the actual existing tab.
- No production changes to engine, setup, account, package, signing, trust or install.
- The share policy deliberately refuses URLs with query/fragment/embedded credentials; paths may still carry secrets, so the preview warns people to share only public addresses. This is not publisher validation or a network security classification.
- Existing iOS 15/16 fallback unchanged; iOS 17+ only.

## Mac review gate (before manifest registration)
1. Replay all candidate batches in dependency order; verify the real target discovers both new Swift files. Build real engine and run full native tests.
2. Compile RepositoryLinkChecks.swift with actual ReposURLValidator, ReposPolicy and their required source using Swift on Mac (not a stand-in). Run the fixture executable. Test malformed URLs and Unicode handling with actual Foundation.
3. On device/preview route: no sources, multiple public sources, query-bearing source, source removed before selection, long addresses and large text; native share preview exact string; cancelling share changes nothing. Confirm iOS 17 availability, dark mode and accessibility.
4. Receive: invalid address shows no action; valid address only copies explicitly and changes tab; no source added by this action, no pending repository change. Manually paste through existing Discover management; normal confirmation and validation still occur. Repositories-disabled state cannot proceed. Confirm copy is local-only and expires.
5. Verify disabled concepts have no controls, Activity routes correctly, no code touches device/network/account. Review any overlap with Claude's source/share implementation before integration.

This deliberately avoids auto-import and deep linking until the existing source preview/identity flow is qualified. No transfer or recovery capability claims.

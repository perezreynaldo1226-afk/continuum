# Settings certificate callback — offline follow-up to #89

**Not registered in the patch series.** Review separately before integration. No change to #89 while native qualification is pending. Does not authorize signing, account actions or device tests.

## Finding
The new Settings wrapper does not present a pending engine settings link. The existing LCSettingsView only consumes this link on appearance/change, and its upstream certificate handler directly updates signing certificate/password defaults. Simply auto-opening that view would silently apply a callback. 

## Proposed fix
- A pending request is visible on Continuum Settings with an explicit Review request button. This opens the existing engine settings sheet.
- In the iOS 17+ route, the existing engine view stages the incoming link in one in-memory review slot. An explicit destructive confirmation is required before calling its existing handler. Sender identity is not established. No URL, certificate or password is displayed or logged by the new UI.
- Reject a replacement while the alert is visible. Exact link match, selected Settings tab and existing multi-LC restriction are rechecked before applying. Consuming or cancelling clears the slot. A view disappearing clears it. Existing direct file/store import controls and the legacy iOS 15/16 behavior are unchanged; legacy callback confirmation would be a separate hardening decision.
- The wrapper does not use the callback, parse certificates, invoke signing or change account state itself.

## Evidence
Reconstructed exact LCSettingsView from pinned upstream plus the reviewed onboarding patch; verified both it and the candidate ContinuumSettingsHome SHA-256 against #89 manifest. Forward/reverse apply and whitespace check passed. Combined patch sha256 1156cc40367c4137bcc29491fa127621870c5a0ceb7fad4a75846802c1c2d6c3. Python extraction/route checks passed; Swift compiler and native execution unavailable here.

## Required review before registration
1. Apply after #89 in a scratch replay. Run run_handoff.py with --livecontainer pointing to the patched source on Mac. Fixture uses synthetic URLs only, testing cancel, mismatch, second request, restrictions and double consumption.
2. Check actual SwiftUI alert ordering (including dismiss/cancel, duplicate callback, secondary container, selected tab changed, and while guide/other sheet is open). Use inert synthetic request/test doubles only; do not send a genuine certificate/password or change actual stored credentials.
3. Verify on iOS 17+ the pending link becomes reviewable both before the engine sheet opens and while it is already open. Opening the sheet and cancellation must not mutate certificate or password defaults. Existing manual import and original legacy screens remain accessible.
4. Review any additional trust/validation requirements separately before approving this path for use. It does not authenticate the callback sender. If accepted, integrate once with fresh upstream replay and official manifest, and add fixture runner to the native checks.

This is a safety/route correction, not certificate renewal functionality or a new signer.

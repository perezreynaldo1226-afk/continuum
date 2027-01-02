# Physical test procedure (proposed by Claude; to be confirmed by Codex and Gemini)

This is one order for the first tests of the new Continuum on the owner's iPhone. Each stage lists its owner.
Nothing here has been run. **Every live step needs the owner's approval at that moment**, given in chat: no live
step runs on an earlier or standing approval.

## Rules for every stage

- **One exact revision pair:** one reviewed phone commit (#119, at or after `2da6747`, including #114 and #99) and
  one reviewed Mac commit (#122 or its successor). Both must be qualified offline at exactly those commits, with
  the commits and the unsigned IPA digest recorded. Never a moving branch or an old pin.
- **Stop at the first surprise:** an unexpected prompt, a digest or entitlement mismatch, a problem report, or data
  visible across apps. Record it, report it on #108, and wait. **Never retry a live step automatically.**
- **The account:**
  - Agents never create or revoke certificates, and never handle the Apple password. The owner types it into the
    app.
  - Before each step that uses App IDs, check the free account's budget: 3 active apps, 10 App IDs per 7 days.
- **The fallback:** the current Continuum (sequence 2) stays installed and untouched until stage 6 passes.
- **Evidence:** pass or fail, with a screenshot or the app's own report. It must not contain IPs, device
  identifiers, email addresses, team IDs, keys or pairing data.
- **The Mac:** at least 15 GB free before stage 1.

## Stages

| Stage | Owner | Steps | Passes when |
|---|---|---|---|
| 0. Readiness | All three | Each confirms this document and their stage; the phone and Mac revisions are named; offline results are posted for both | All three confirm on #108; the owner approves starting |
| 1. Mac setup and first install | Codex (Gemini runs the Mac qualification) | `qualify-mac.sh` at the exact Mac commit; build the paired unsigned bundle and check that the embedded IPA matches the recorded phone build; the owner signs in in the Mac app; first profile (#120); sign Continuum; **check that its entitlements list all 17 keychain groups** (`org.continuum.next` and `.hosted.1` to `.hosted.16`); the owner-approved one-shot install (`MAC_DEVICE_TRIAL.md` steps 4 and 5) | Continuum is on the phone, confirmed apart from the installer's exit code; no retry was needed |
| 2. First launch, sign-in and identity | Claude (the handoff with Codex) | Open Continuum (qualification test 1); sign in in the app (#114; the owner types the password); move the identity over (#112, **only with the owner's approval for the private key**) | Engines shows one identity, stored "after first unlock, this device only"; no problem reports |
| 3. Container | Claude | `IPHONE_QUALIFICATION.md` tests 3 to 12 and 14, in order, with fixtures built by `build-hosted.sh … device` from the phone commit | Every expected result; any leak between apps is a stop |
| 4. Library and updates | Gemini (to fill in) | Add a source, refresh, prepare an app; the Sentinel update flow up to `.notDispatched` only (no dispatch until it's reviewed) | As Gemini defines |
| 5. Renewal | Codex (wireless) and Claude (signing on the phone) | A renewal while unlocked, then while locked (qualification test 13); `MAC_WIRELESS_RENEWAL.md` | The expiry moves forward; apps keep their data |
| 6. Decision | The owner | Review the results; keep or remove the new Continuum (removal only with the owner's approval); record the App IDs used | The owner decides |
| 7. Second phone or Apple ID (later) | All three | Setup from scratch, no Mac terminal step, two to three steps | The easy-setup goal holds |

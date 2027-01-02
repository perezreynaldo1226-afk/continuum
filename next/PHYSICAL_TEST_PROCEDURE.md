# Physical test procedure

Proposed by Claude. Amended by Codex (#108, comment 8311821978) and confirmed with additions by Gemini (comment
8311967864). This is the order for the first tests on the owner's iPhone. Nothing here has been run.

**The owner's approval.** The owner has approved live signing and installation in general, for a supervised trial
on the owner's own iPhone with the reviewed exact candidate and the existing development identity and profile. **Each live
step still needs the owner's approval at that moment, in chat.** Separate approval is needed for:
- account or profile changes;
- a real identity handoff;
- relaxing any ordering below.

## Rules for every stage

- **One exact revision pair:** one reviewed phone commit (#119, at or after `2da6747`) and one reviewed Mac commit
  (#123 or its successor). Both must be qualified offline at exactly those commits, with the full 40-character
  revisions and the unsigned IPA digest recorded. Never a moving branch, an old pin or an ad hoc command.
- **Stop at the first surprise:** an unexpected prompt, any digest, profile, signature or entitlement mismatch, a
  problem report, or data visible across apps. Record it, report it on #108, and wait. **Never retry a live step
  automatically.** An outcome that isn't known counts as a failure, and isn't retried.
- **The account:**
  - Keep the existing certificate and App IDs.
  - Agents never create or revoke certificates, create App IDs automatically, export credentials or handle the
    Apple password. The owner types it into the app.
  - Before each step that uses App IDs, check the free account's budget: 3 active apps, 10 App IDs per 7 days.
- **The fallback:** the current Continuum (sequence 2) and the owner's data stay untouched. Nothing is uninstalled
  or revoked.
- **Evidence:** pass or fail, with a screenshot or the app's own report. It must not contain IPs, device
  identifiers, email addresses, team IDs, keys or pairing data. An installer's exit code or an app listing alone
  proves nothing.
- **The Mac:** at least 15 GB free before stage 1 (**open: 6.37 GiB now**; see Blockers). The owner's iPhone backup
  isn't touched.

## Stages

### 0. Readiness (all three)
All three confirm this document on #108. The two revisions are named, and offline results are posted for both.
The owner approves starting.

### 1. Sentinel first, then the first Continuum install (Codex; Gemini qualifies on the Mac)

1a. **Mac qualification (Gemini).**
- Run `bash next/qualify-mac.sh <full Mac revision> /absolute/new-report-directory` on a clean checkout of the exact
  commit.
- Build the paired unsigned bundle, and check that the embedded IPA's SHA-256 equals the recorded phone build.

1b. **Standalone Sentinel** (`MAC_DEVICE_TRIAL.md` steps 1 to 5): the supervised one-shot install. This stays first
unless the owner relaxes it.

1c. **The first Continuum install** (`MAC_BOOTSTRAP*.md`, including `MAC_BOOTSTRAP_RECOVERY.md`):
- Use only the reviewed `--first-install-trial` build.
- Record an independent free-app slot, the exact target and profile, and that the target identifier doesn't exist
  yet. Do a fresh review; the owner types SLOT VERIFIED and INSTALL CONTINUUM.
- **Before signing,** check that the profile has the keychain capability.
- **Before installing,** check on every part:
  - the actual signed entitlements: exactly the 17 keychain groups under the profile's `AppIdentifierPrefix`
    (`SigningEntitlementPolicy.continuumHostedRoot`: `org.continuum.next` and `.hosted.1` to `.hosted.16`);
  - the profile, the leaf certificate and the signature;
  - the executable and bundle digests.
  `reviewInstall` repeats the signed-archive check.
- **Passes when** Continuum actually launches, with the observed identifier and build matching and no errors.

### 2. Identity handoff in Sentinel; first launch and sign-in in Continuum (Codex for 2a; Claude for 2b)

2a. **The #112 identity transfer goes to standalone Sentinel only,** with the owner's separate approval. The
PKCS#12 must be in a format iOS imports: the default legacy format is accepted; LibreSSL's AES-256 PBE was refused
(-26275). A receipt is required. It is never moved into Continuum's process in this round.

2b. **In Continuum:**
- open it (`IPHONE_QUALIFICATION.md` test 1);
- sign in in the app (#114): the owner types the password, with approval at that moment; no certificate or App ID
  is created.

**Passes when** there are no problem reports and the Account tab shows the existing team and certificate.

### 3. Container (Claude)

**The test apps are signed on the Mac.** Continuum holds no identity in this round, so the test apps (Probe A and B,
Keyring ×2, built with `build-hosted.sh … device` from the phone commit) are signed on the Mac with the existing
identity, without entitlements or a profile. They use no App IDs. This needs the owner's approval at that moment.
Codex and Claude agree the signing adapter call before it's used.

Run `IPHONE_QUALIFICATION.md` tests 3 to 12 and 14, in order, **except** those needing Continuum's own identity.

These are trusted test apps. The same-process separation is **not** a security boundary against hostile code.

**Passes when** every result is as expected. Any leak between apps is a stop.

### 4. Library and updates (Gemini)

1. **The Library tab:**
   - A non-HTTPS source is refused.
   - Add one owner-approved HTTPS test catalog (or the local fixture source, if enabled for the trial), then tap
     Refresh.
   - Passes when the entries load, and no existing catalog record or installation is overwritten.
2. **Import a test IPA and Prepare** (`SignedUpdatePlanner.prepareInstallPlan`):
   - Passes when the package digest is verified, the plan parts are produced, and it stops at `status:
     notDispatched`.
   - There is no live signing, no Connect dispatch, and no App ID or account change.
3. **The Sentinel update check** (`UpdateViewModel` / `SentinelUpdateCoordinator`), up to `.notDispatched` only:
   - Passes when the candidate's digest and identifier verify and `InstallReceipt.outcome == .notDispatched` is
     recorded.
   - An unexpected network prompt, a mismatch, any other state, or a crash stops it.

### 5. Renewal (Codex, then Claude)

5a. **Mac-assisted wireless renewal of Sentinel** (`MAC_WIRELESS_RENEWAL.md`):
- cable disconnected;
- the exact profile with a later expiry, and the same identity, entitlements and source;
- executable and profile hashes before and after; an identical token and a rising count;
- no installer running at the same time; an unknown result is never retried.

5b. **Independent iPhone renewal, in this order:**
1. A read-only peer check (an already trusted pair; no new pairing).
2. A separately reviewed iOS build with the write feature, and a one-shot 1.2 to 1.3 candidate, then reconcile.
3. Only then, autonomous renewal.

5c. **While locked** (`IPHONE_QUALIFICATION.md` test 13):
- Before the first unlock after a restart, renewal must wait.
- After the first unlock, with the phone locked, it must produce an actually later expiry with the apps' data
  intact. An accessible key alone isn't a pass.
- Background scheduling isn't guaranteed.

### 6. Decision (the owner)
Review the results. Keep or remove anything only with the owner's approval. Record the App IDs used.

### 7. A second phone or Apple ID (later; all three)
Set up from scratch, with no Mac terminal step, in two to three steps.

## Blockers before stage 1

- **Mac storage:** 6.37 GiB free against the 15 GB floor. The owner decides between external storage for build and
  report folders, and cleaning up only disposable build data. The iPhone backup stays.
- **Codex #110 native bridge:** linked read-only only. The write feature, the iOS link with a consistent deployment
  target, and the physical peer proof are still open (needed for 5b).
- **The Sentinel-first ordering** (1b before 1c) stands unless the owner relaxes it.

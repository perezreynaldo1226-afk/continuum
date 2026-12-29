# A first installation of a test app, to see what can be checked (switched off, not run)

The design was accepted for a switched-off implementation (#49). `continuum_setup/trial.py` has its own switch, `TRIAL = False`, and
`PACKAGE = None`, so it accepts no package. Nothing in this branch installs, signs, asks Apple for anything or contacts an iPhone.
`LIVE`, `PROBE`, `SIGNER_CAN_BE_PROVEN`, `REPAIR_IS_DESIGNED`, `QUALIFIED` and `ROOT_KEYS` stay as they are.

## Where we are

The second diagnostic (#48, revision `193183fe`, iOS 27.3.1 24C101) asked the same services as far as they go:

- The pairing, the loopback connection, the list of apps, the signer's name and the permissions all work.
- Both `misagent` `CopyAll` replies were real, empty lists, with nothing left out or unreadable. That is what iOS answered. It does not prove
  that there are no profiles. The developer-signed apps on the phone are expired, which could explain it, but that is not shown.
- `Lookup` with `Any` gave only user and system apps. `Lookup` by name gave nothing for LiveContainer's parts and nothing for the iOS control
  either. **This does not show that the extensions are missing.**
- No field had a certificate or a code hash.

So asking the same services again tells us nothing new. What is still open is whether anything can independently check an installation:
which certificate signed it, and that it is the package Setup checked.

## Ways to read it back

These come from the help of `devicectl` in Xcode 27.3 (27C47) on the owner's Mac and from the source of pymobiledevice3 11.84.0. None of them was
tried on an iPhone, and the help of a tool doesn't prove what iOS answers.

| Way | What it could tell | Trust | What it costs | State |
| --- | --- | --- | --- | --- |
| A. `misagent` `CopyAll`, as before, but **after installing an app we know** | Whether iOS lists an active profile. If it does: its UUID, team, App ID, devices, dates and certificates, compared with the profile Setup put into the package | iOS, over the pairing that was already proven | Nothing more than the trial | The one question that the trial itself answers. An empty list again means this is no way, also for active profiles |
| B. `Lookup` for a **custom `Info.plist` key** of the test app | Whether iOS returns the marker of #47 (step 5 of "Before it could be connected" in `FIRST_LAUNCH.md`) | iOS | Nothing more | Not tried. The marker is not secret, so it identifies the attempt, not the signer |
| C. `installation_proxy` permissions of the test app | `application-identifier`, `com.apple.developer.team-identifier`, `get-task-allow`, groups and keychain, compared with what was signed | iOS, as the diagnostic already reads it | Nothing more | Works for other apps. That they are the same as the package's is information. It is not proof of the certificate |
| D. `devicectl device profile list` from the Mac | A second, separate list of provisioning profiles on the device | iOS, through CoreDevice | **The iPhone has to trust this Mac: a new pairing.** Maybe Developer Mode, which needs a restart. Neither is allowed now | Only the help was read. Whether it shows more than `misagent` is unknown |
| E. `devicectl device info apps --include-container-paths` | Bundle and data paths for apps "installed via Xcode (profile validated)" | iOS, through CoreDevice | As D | According to its help it covers only Xcode installs. It may not apply to an app that Setup installs |
| F. Instruments `applictionListing` (pymobiledevice3 `services/dvt/instruments/application_listing.py`) | Apps, maybe with their extensions | iOS, through the developer service | A developer disk image and Developer Mode on iOS 17 and later, as `dvt_provider.py` says. The same connection can start and stop programs | Not proposed. It has more power than a read needs |
| G. Messages of `installd` while the test app installs (`os_trace` or `syslog` relay) | Maybe the signer, profile or cdhash at the moment of installation | iOS, but their wording isn't documented and changes | Nothing on the phone. But the logs have personal data | Not proposed without its own review. If it is ever used, keep only fields on an allowlist and send no raw log |
| H. `house_arrest` `VendContainer` / `VendDocuments` | The test app's data or Documents, not its bundle | iOS | Nothing on the phone. `probe.py` forbids it | Only the way for #47's question and answer. It can't show a signature |

**No way here reads the signature or the cdhash of an installed bundle.** So the best a trial can get is that iOS's own records agree with the
package Setup checked: the profile (A), the permissions (C) and the marker (B). That is more than now, and it is still not proof of the
certificate. `SIGNER_CAN_BE_PROVEN` stays `False` whatever comes out.

## The trial

One first installation of a separate test app, run once, with its own consent. Not Continuum, not LiveContainer, not SideStore.

### The test app
- **Its own name:** `continuum.qualification.trial1.` and the team. It shares no name, group or keychain with an app on the phone, so it can't install over one,
  renew one or share data with one.
- **One part only:** no extensions, no app group, no special permissions. One App ID on the account.
- **Source in this repository, built unsigned on CI** with the pinned Xcode 27.2, by `swiftc` alone. The size and SHA-256 of the unsigned package
  are recorded. An unsigned package can't be installed. No signed file goes into the repository or CI.
- In its `Info.plist`: the attempt's marker of #47, and a second, harmless custom key as a control for B.

### Before
1. The coordinator reviews this proposal, then a switched-off implementation and its CI run, then a separate disposable branch that switches on
   only this trial. The same steps as #46 and #48.
2. **The account is read before anything is asked:** free or paid, App IDs used in the last 7 days, certificates and their number, registered
   devices. That is reading Apple's lists. It needs the owner's consent, just like signing in. Setup's journal keeps it. No password, token or
   device number goes into the report.
3. **The budget:** 1 App ID, 0 new devices if the phone is registered already, 0 or 1 certificate (see the decisions below). If there is not
   enough, stop before anything is asked.
4. The owner's new consent for exactly this trial: the identity, the budget, the installation, and that it can be deleted afterwards.
5. The expired LiveContainer and SideStore stay as they are. The trial program can't name their identities. That is checked as the runner
   checks `probe.py` today.

### Steps (everything that counts is on disk first, as in Setup)

| | What | Stop if |
| --- | --- | --- |
| 1 | Read the account. Check the budget | Too little, or the account isn't what was agreed |
| 2 | Intent for the App ID in the account ledger, then `addAppId` once | No clear answer: **never asked again by itself.** It stays open until the ledger shows it |
| 3 | Profile for this App ID and this phone. Sign. `verify.py` reads the signed package again on its own: every page, seal and signer. The package's SHA-256, cdhashes, profile UUID and certificate fingerprint are written down | The check fails, or anything differs from what was agreed |
| 4 | Intent for the install, then one `Install` | No clear answer: **not repeated.** Ask iOS only by reading, in 5 |
| 5 | Read back: `Lookup` for the test app (permissions, signer's name, custom keys), then `misagent` `CopyAll` twice | — |
| 6 | Report with names and hashes only. A redacted report is kept. The program then only shows it again, like `probe.py` | — |

### Results
| Question | Answer from the trial |
| --- | --- |
| Can an active profile be seen on a known test app? | `listed_and_same` (UUID, team, App ID, certificate and devices are the same as the signed package's), `listed_but_different`, `not_listed`, or `unreadable` |
| Does iOS return custom `Info.plist` keys? | Marker and control: `returned`, `missing` or `different` |
| Are the permissions the signed ones? | `same` or a list of what differs |
| Did the install do what was asked, as far as iOS says? | Present with the right name and team, or not |

Nothing in this makes the installation "proven". At best it is `corroborated by iOS records`, which settles nothing for #47 and opens no gate.
If `misagent` lists the profile, a later review can decide what that is worth. If it doesn't, way A is closed for good on this iOS version.

### Stop at once, without trying again
- An answer is missing, late, or not clear after `addAppId`, a certificate request or `Install`.
- The account, phone, iOS version or build is not what was agreed, or the phone was restarted in the meantime.
- The App ID ledger and Apple's list disagree.
- Any check of the signed package fails.
- Something named like an app that already exists comes up anywhere.

After a stop, the program only shows what it knows. Nothing is deleted, revoked or retried. The owner and the coordinator decide what comes next.

### Afterwards
Delete the test app only with the owner's consent, and as its own step, read back the same way. The App ID stays used until Apple frees it.

## Decided (#49)

| Question | Decision | In the code |
| --- | --- | --- |
| Certificate | Only one that is already there, whose key is here, of the agreed team, valid now. Otherwise stop after the inventory. A new one needs its own consent, after its capacity and effect on SideStore and LiveContainer are shown | `usable`, `no_usable_certificate`. The trial can't ask for a certificate: the guard refuses it |
| Mac pairing and CoreDevice | Not now | Not used |
| Test app | Minimal source under `qualification/trial_app`, built unsigned. No signed package and no secret in GitHub | `trial_app/main.swift`, `trial_app/build.py` |
| Device logs | Out of scope | Not read |

## How it is built

- **The test app** is `main.swift` and nothing else, compiled by `swiftc` for `arm64-apple-ios17.0`, without an Xcode project. `build.py` writes
  `Info.plist` and the archive with fixed dates, modes and order. The runner builds it twice in two folders where the iOS SDK is there, and stops if
  the bytes differ. On the owner's Mac (Xcode 27.3, local only) two builds were the same: 12106 bytes, `e55482c3…6e5b`. Only the
  CI run with the pinned Xcode can give the value for `PACKAGE`, and that is set only after it is reviewed.
- **Its own switches.** `TRIAL` opens only `trial.py`: its sign-in, its phone, its record. `TRIAL_INVENTORY` opens only `trial inventory`: the sign-in,
  the phone and the reading. With it alone there is no plan, no `run`, no `look` and no permit for a change, also when a usable certificate is found.
  `LIVE` opens nothing of either, and neither opens anything of Setup. The runner checks that, and that `trial.py` has no way to certificates,
  devices, groups, profiles on the phone, pairing or app storage.
- **The pairing of the diagnostics.** The trial reads `Documents/.continuum-diagnostic/tools/pairing.plist` and `host-uuid`, and nothing else
  there. It writes nothing there: the handshake gets that host UUID handed to it, BariStore's home stays Setup's, so its log, sign-in and signing key
  are in `Documents/.continuum-setup/tools`. The iPhone is found as the diagnostics found it: the loopback check, then the usual port and the ones iOS
  names, with no port written down. No pairing is made, imported or exported. A pairing without the iPhone's key isn't used.
- **No key is made.** The inventory looks for a certificate whose key is in Setup's folder. It makes none. Setup never signed on this iPhone, so the inventory is
  expected to report `no_usable_certificate`. Then the trial stops until a certificate is decided separately.
- **Two steps with separate consent.** `trial inventory` signs in and only reads: the account kind, App IDs left, certificates, whether the
  phone is registered, whether the test name is on the account or the phone, the number of developer-signed apps, and whether Setup or the ledger
  has anything open. It shows only words and numbers. `trial run` reads all of it again, shows the plan with what it rests on (App IDs left and after, the
  certificate by name, serial and date, the number of certificates and developer-signed apps), and starts only after a yes.
- **Bound to what was agreed.** The yes is bound to that reading: team, test name, iPhone, iOS, build, **start of the iPhone**, certificate, App IDs left,
  certificates and apps. Right after the yes everything is read again, and has to be the same. Before each request, before the upload, before the install
  and before reading back, the iPhone has to be the same, at the same start, and answer over the connection of that start.
- **One run, once.** Only the run in which the owner said yes asks for anything, and only once. Whatever stops it, also an App ID request that provably
  never left, ends the trial there. `trial look`, in any later run, only reads: it looks in Apple's list for an App ID that wasn't confirmed and
  settles it in the ledger, and after the request to install it reads back. It never takes a step that wasn't taken. Another attempt needs a new
  review. `trial run` refuses once a trial was started.
- **Only the agreed requests can leave.** A guard wraps `portal.Portal.call`, the only way out, where BariStore puts the team into the request. Once
  the team is chosen every request has to be for it. Lists go through without a body. A change goes through only with a permit for exactly that
  endpoint, team and body, once: `addAppId` for the test name with the name that `apple.Account.ask_app_id` gives it, and
  `downloadTeamProvisioningProfile` for the App ID that Apple's list has under the test name. Anything else is refused before a byte leaves.
  BariStore's `call` repeats only lists, never a change.
- **The shared ledger.** The trial holds the same lock as Setup, so the two never run at once. It doesn't start while Setup has an attempt, a request or an
  upload, while the ledger has a plan for the team, or has a request that isn't confirmed. Its App ID request is written into the ledger like any
  other, so Setup and Continuum see it, and it stays reserved until Apple's list shows it.
- **Uploads.** Each upload gets a name of its own, written down before it is made. When the answer to the install is unclear, or the upload was cut off,
  the signed package stays here and the upload stays on the iPhone. Both are removed only after a clear answer.
- **The report** is about the test app only, and has words and numbers: no name, team, device or profile. It is made once.

Results as above, plus `result`, which is `corroborated_by_ios_records` at best, and otherwise empty. A marker or control key that iOS tells
with another value rules it out. One it doesn't tell is reported as `missing` and leaves it open. A trial that went well qualifies neither extensions,
nor installing or repairing Continuum, and an empty list of profiles is evidence for this configuration only.

## Before a live trial

1. Review of this exact commit and its Mac CI run, which prints the size and SHA-256 of the test app.
2. `PACKAGE` set to that value, on a separate disposable branch that also switches `TRIAL` on, with its own review and CI run.
3. A way to get the unsigned package onto the iPhone: the reviewed CI run's unsigned build, copied into a-Shell's Files, whose SHA-256 the trial
   checks itself. Not set up yet.
4. The owner's consent to the inventory (a sign-in), then separately to the trial with the identity and budget it shows.

## Local checks on the owner's Mac

Local tests use Xcode 27.3, not the CI pin 27.2. They only speed up development, and they are not qualification. Builds are unsigned. Nothing
contacts the Apple account, certificates, App IDs or any device.

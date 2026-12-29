# A first installation of a test app, to see what can be checked (proposal, not run)

A proposal for review. Nothing in this branch installs, signs, asks Apple for anything, or contacts an iPhone. It opens no gate:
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
- **Its own name:** `<prefix>.qualification.trial1`. It shares no name, group or keychain with an app on the phone, so it can't install over one,
  renew one or share data with one.
- **One part only:** no extensions, no app group, no special permissions. One App ID on the account.
- **Source in this repository, built unsigned on CI:** pinned Xcode 27.2, `CODE_SIGNING_ALLOWED=NO`. The size and SHA-256 of the unsigned package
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

## Decisions for the coordinator

1. **Certificate.** Setup can ask for a new development certificate (`submitDevelopmentCSR`) and never revokes one. A new one could leave a
   later renewal by the embedded SideStore with the wrong certificate. Should the trial use only a certificate whose key Setup already has, and
   otherwise stop? Or may it ask for one new certificate, which counts toward the account's limit?
2. **Mac pairing for D/E.** Is a separate, later consent to have the iPhone trust the owner's Mac worth it for a second profile list? It is a new
   pairing, and maybe Developer Mode with a restart. This proposal works without it.
3. **Test app source.** Should a minimal app be added under `qualification/` and built unsigned only on CI?
4. **Logs (G).** Out of scope, or a separate review with an allowlist?

## Local checks on the owner's Mac

Local tests use Xcode 27.3, not the CI pin 27.2. They only speed up development, and they are not qualification. Builds are unsigned. Nothing
contacts the Apple account, certificates, App IDs or any device.

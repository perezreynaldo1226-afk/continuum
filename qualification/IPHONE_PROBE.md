# First look at the iPhone (not started)

This only reads. It needs no Apple ID, installs nothing, and changes nothing on the iPhone. It shows whether the iPhone tells enough to prove later
that an installation or repair worked. No computer is needed.

## Before

- [ ] The coordinator approved this exact commit: `________________`, and its Mac run passed: `________________`
- [ ] The owner allowed this look. That permission covers nothing else.
- [ ] The commit has `PROBE` on and `LIVE` still off.
- [ ] iPhone model, iOS version and build (Settings, General, About; tap the iOS version): `________________`
- [ ] Developer Mode is on, and the loopback VPN is on.
- [ ] a-Shell is installed, and has the program folder made by `materialize.py` from that commit.
- [ ] A pairing that a-Shell can use is there already. **If not, pairing is a separate step that is not only a look:** the iPhone remembers
      a-Shell until it is removed in Settings. The owner has to allow it by itself. Prefer a remote pairing file that SideStore or StikDebug
      already uses: `python3 -m continuum_setup.probe pair FILE`. It is checked and stays in the program's folder. Never send it to anyone.
      A new pairing (`pair` without a file) was not tried yet: it needs Wi-Fi, takes at most 5 minutes, and a-Shell plays silence until it ends.
      If it fails, stop and report. Don't repeat it.

## Steps

| # | Do this | You should see | Result |
| --- | --- | --- | --- |
| 1 | In a-Shell, in the program folder: `python3 -m continuum_setup.probe` | A report with yes, no, numbers and the names of some kinds of values. | |
| 2 | Run it again without a restart. | `sameStartAsBefore` is `true`. | |
| 3 | Restart the iPhone, turn the VPN on, and run it again. | `sameStartAsBefore` is `false`. | |
| 4 | Look at the Home Screen and open one app. | Everything is as before. | |

Send all three reports. They have no names, identifiers or keys. Don't send anything else from the folder.

**Stop and report** if it asks for an Apple ID, if the iPhone asks for anything, or if an app is missing.

## What the report decides

| In the report | Needed for | If not |
| --- | --- | --- |
| `build`, `tellsDevice`, `tellsStart`, and steps 2 and 3 as above | any installation | no installation can be settled; stays closed |
| `apps`: `signer`, `entitlements`, `team` and `groups` for each app in `ownApps` | a first installation | stays closed |
| `extensions`: `count` above 0, with `path`, `signer` and `entitlements` for each | proving every part, after an installation and before a repair | another proof is needed first; stays closed |
| `profiles`: `sameBytesTwice` | recognizing the very permission that was sent | stays closed |
| `allAboutApps`, `allAboutExtensions`: `couldProve` names a value that is the certificate or the code itself | any installation or repair | another proof is needed first; stays closed |
| `ownApps`: `signerIsInProfile`, `signerIsOneCertificate` | only a hint: a name is not a certificate | nothing changes |

`ownApps` counts apps signed with a personal or paid Apple ID. If it is 0, the look says nothing about them: say so, don't guess. The best phone for
this has one app with extensions that was installed with SideStore, AltStore or Xcode.

A good report proves only that the iPhone tells these things. It does not qualify an iOS build for installing.

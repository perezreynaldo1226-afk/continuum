# Second iPhone diagnostic (switched off, not run)

The first one was run on an iPhone 15 Pro Max with iOS 27.3.1 (24C101). It showed that the iPhone can be reached from itself, proves its identity, and
tells path, storage, permissions and the signer's name of every app. It got an empty list of extensions and an empty list of provisioning
profiles, without an error, and no field with a certificate or a code hash. An empty list there has more than one explanation. This second one tells
them apart. It installs nothing, changes nothing on the iPhone, and needs no Apple ID and no new App ID.

| Open question | What it asks |
| --- | --- |
| Is the list of profiles empty, or does the reader leave something out? | The same question as before. The report says whether the answer was a list, how many entries of each type it had, how many were left out, and how many could not be read |
| Can the iPhone tell about extensions at all? | `Lookup` for every kind of app, and `Lookup` by name for the parts that LiveContainer can have, in the apps that a personal or paid Apple ID signed. That is what Setup needs: it knows the names of what it signed |
| Were the unknown fields evidence? | Three names that Xcode writes into every app (`DTXcode`, `DTXcodeBuild`, `CFBundleSignature`) match the pattern for evidence and were only counted. They are named now, with the type of what is in them |

`Lookup`, `ApplicationType: Any` and `BundleIDs` are used as in pymobiledevice3 11.84.0 (`services/installation_proxy.py`). That iOS answers them for extensions
is not proven. If `control_was_told` is false, not even an extension of iOS itself was told about, which says that this is no way to
extensions. It proves nothing if the Stocks app was deleted.

Another way is known from pymobiledevice3's own tests: the developer service for Instruments lists extensions. It is not used here. The same
connection can also start and stop programs, and it isn't known to tell who signed them.

**Leave the expired LiveContainer and SideStore as they are.** Don't delete, renew, or install over them.

## Before

- [ ] The coordinator accepted this exact commit: `________________`, and its Mac run passed: `________________`
- [ ] The owner allowed this one look. The permission for the first one is used up.
- [ ] The pairing of the first look is still there. **No new pairing:** this program can't make one or take in a file. If the pairing is missing or
      damaged, it stops before the iPhone is contacted.
- [ ] LocalDevVPN and Wi-Fi are on, and the iPhone is unlocked. No restart is needed.

## 1. Get the program

In a-Shell, with the accepted commit in place of `COMMIT` (40 characters):

```
cd ~/Documents
curl -L -o continuum-2.tgz https://codeload.github.com/perezreynaldo1226-afk/continuum/tar.gz/COMMIT
tar -xzf continuum-2.tgz
python3 continuum-COMMIT/qualification/phase4_installer/materialize.py look-2
cd look-2
```

If it says anything, stop and send it.

## 2. Look, once

`python3 -m continuum_setup.probe`

Keep a-Shell open and in front, for at most five minutes. At the end is the report: copy all of it and send it. Then turn the VPN off.

**It works only once.** Before the iPhone is contacted, the program writes down that the look began. After that:

- Running it again only shows the same report again. The iPhone is not asked. So that is the way to copy it later.
- If it was interrupted, it says so and doesn't start again. Send that line.
- If the VPN was off, it says that the iPhone was not contacted and that this doesn't count. That report is not kept. Turn the VPN on and run it again.
- Don't start it in two windows. If it happens, only the one that began asks the iPhone and keeps its report.

The report is also in `Documents/.continuum-diagnostic/continuum-report-2.json`. The first report stays as it is. **Send nothing else from that folder:** it has
the pairing key and a private log.

If it says that something still waits, or if it hangs: close a-Shell in the app switcher and send what it showed. Don't restart the iPhone for it.

**Stop** if it asks for an Apple ID, a password or a pairing, if the iPhone asks for anything, or if an app is missing.

## The report

| Word | Meaning |
| --- | --- |
| `PASS` | The iPhone told it. |
| `UNAVAILABLE`, `missing` | It was asked and answered, but this wasn't in the answer. |
| `UNAVAILABLE`, `empty` | It answered with a list that has nothing in it. |
| `UNAVAILABLE`, `partial` | It answered, but a part of that could not be read. The counts say how much. |
| `UNAVAILABLE`, `different` | The second answer was not the same as the first. |
| `UNAVAILABLE`, `unsupported` | This iOS doesn't offer the service. |
| `UNAVAILABLE`, `not_reached` | Not asked, because something before it failed. |
| `FAIL`, `malformed` | It answered in a form that this program doesn't know. |
| `FAIL` | Another error. `error` is the kind, `code` a number from iOS if there was one. |

It has only words from a fixed list, numbers, and the iOS version and build: no names, identifiers, keys or contents. `revision` is the commit and
`program` the SHA-256 of the program that ran. `same_start_as_before` compares with the first look: false after a restart since then.

| In `capabilities` | Needed for | If false |
| --- | --- | --- |
| `proved_its_identity` | any installation | a new pairing is needed first |
| `can_be_reached`, `tells_version_and_build`, `tells_device_and_start`, `lists_apps` | any installation | stays closed |
| `tells_parts_by_name`, `tells_parts_and_permissions` | proving every part | another proof is needed first |
| `lists_the_same_profiles_twice`: both answers whole, every entry readable, and the same | recognizing the very permission that was sent | another proof is needed first |
| `may_prove_certificate`, `may_prove_code`, and `_of_parts` | any installation or repair. Only the name of a field: what is in it has to be reviewed | another proof is needed first |
| `tells_signer_name` | only a hint: a name is not a certificate | nothing changes |

A good report proves only that the iPhone tells these things. It does not qualify an iOS build for installing.

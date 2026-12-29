# iPhone diagnostic (not started)

A program in a-Shell asks the iPhone questions and shows a report. It installs nothing, changes nothing on the iPhone, and needs no Apple ID and no new
App ID. The report stays on the iPhone until the owner sends it.

**Leave the expired LiveContainer and SideStore as they are.** Don't delete, renew, or install over them. Their data is in them, and they show how
iOS describes an app that was signed with a personal Apple ID.

## Before

- [ ] The coordinator accepted this exact commit: `________________`, and its Mac run passed: `________________`
- [ ] The owner allowed the diagnostic. That covers nothing else.
- [ ] a-Shell is installed. A loopback VPN (LocalDevVPN, for example) is installed and on. Developer Mode is on. Wi-Fi is on.
- [ ] Decide on pairing, below. It has a permission of its own.
- [ ] Decide whether the iPhone may be restarted for a second look. The first look works without that.

## 1. Get the program

In a-Shell, with the accepted commit in place of `COMMIT` (40 characters):

```
cd ~/Documents
curl -L -o continuum.tgz https://codeload.github.com/perezreynaldo1226-afk/continuum/tar.gz/COMMIT
tar -xzf continuum.tgz
python3 continuum-COMMIT/qualification/phase4_installer/materialize.py look
cd look
```

`materialize.py` gets the pinned BariStore files and checks each one. If it says anything, stop and send it. For a newer version, use a new folder
name in place of `look`.

## 2. Pairing (a permission of its own, and not part of the look)

| | What it changes on the iPhone |
| --- | --- |
| New pairing | **Something that stays:** the iPhone remembers this program until it is removed in Settings |
| A pairing file that is there already | Nothing. The file, a secret key, is copied into this program's folder |
| The look (step 3) | Nothing that stays. It opens a connection, asks its questions, and closes it. A restart is not needed |

- **With a file that is there already:** a *remote* pairing file from SideStore or StikDebug, copied into `Documents/look` with the Files app:
  `python3 -m continuum_setup.probe pair NAME-OF-THE-FILE`. It is copied into the program's folder. **Never send it to anyone.** An older kind of
  file ("lockdown") is refused.
- **Without one:** `python3 -m continuum_setup.probe pair`. The iPhone remembers this until it is removed in Settings. It ends by itself after 5 minutes,
  and a-Shell plays silence until then. **Not tried on an iPhone yet.** If it fails, stop and send what it said. Don't repeat it.

## 3. Look

`python3 -m continuum_setup.probe`

Keep a-Shell open and in front. The iPhone is asked for at most five minutes. Each check shows as it ends. At the end is the report: copy all of it and send it. It is also kept in
`Documents/.continuum-diagnostic/continuum-report.json`. **Send nothing else from that folder:** it has the pairing key and a private log. Continuum Setup
never uses this folder. After the last report the whole folder can be deleted.

If the restart is allowed: restart, turn the VPN on, and run the same line again. Send that report, too.

If it says that something still waits, or if it hangs: close a-Shell in the app switcher and send what it showed. Don't start it again, and don't restart
the iPhone for it.

**Stop** if it asks for an Apple ID or a password, if the iPhone asks for anything that is not in this list, or if an app is missing.

## The report

| Word | Meaning |
| --- | --- |
| `PASS` | The iPhone told it. |
| `UNAVAILABLE`, `missing` | It was asked and answered, but this wasn't in the answer. |
| `UNAVAILABLE`, `unsupported` | This iOS doesn't offer the service. |
| `UNAVAILABLE`, `not_reached` | Not asked, because something before it failed. |
| `FAIL` | An error. `error` is the kind, `code` a number from iOS if there was one. |

`revision` is the commit and `program` the SHA-256 of the program that ran. An overall `UNAVAILABLE` is expected: no field is known in which iOS names the
certificate of an app.

| In `capabilities` | Needed for | If false |
| --- | --- | --- |
| `proved_its_identity` | False if the pairing file has no key to check the iPhone's signature with. Then only the loopback address shows that it is this iPhone | a new pairing is needed before any installation |
| `can_be_reached`, `tells_version_and_build`, `tells_device_and_start` | any installation | stays closed |
| `same_start_as_before`: true without a restart, false after one | any installation | no installation can be settled; stays closed |
| `tells_parts_and_permissions` | proving every part. Needs an app with extensions; false if there is none | another proof is needed first |
| `lists_the_same_profiles_twice` | recognizing the very permission that was sent | stays closed |
| `may_prove_certificate`, `may_prove_code`. With `_developer_signed`: at least for every app and extension that a personal or paid Apple ID signed | any installation or repair. Only the name of a field: what is in it has to be reviewed | another proof is needed first |
| `tells_signer_name` | only a hint: a name is not a certificate | nothing changes |

A good report proves only that the iPhone tells these things. It does not qualify an iOS build for installing.

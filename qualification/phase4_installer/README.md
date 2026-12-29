# Continuum Setup

Installs Continuum for the first time, or repairs a copy that no longer opens. Switched off (`LIVE = False`), and no root key exists yet, so it
can't sign in, sign or install anything. No real account and no iPhone was used to test it.

The same program works in two places:

- **Without a computer:** in a-Shell on the iPhone, through a loopback VPN. Needs iOS 27 or newer to pair, or a pairing file made once on a computer.
- **With a computer:** on a Mac, Windows or Linux computer on the same Wi-Fi.

| Command | What it does |
|---|---|
| `continuum pair` | Pairs with the iPhone. The user confirms it in Settings. |
| `continuum install` | First installation. |
| `continuum repair` | Lets an expired copy open again. The app itself is not touched. |
| `continuum repair --full` | Installs over the copy, with the same team, identifiers and storage. |
| `continuum continue` | Goes on after an interruption or a restart. |
| `continuum check` | Looks for App IDs that Apple never confirmed. Sends nothing again. |
| `continuum cancel` | Before the iPhone was asked to install, or once everything it was asked for is settled. |
| `continuum forget` | Deletes the signing key and the pairing here, once nothing is waiting. |

`python3 -m continuum_setup.probe` only looks at an iPhone that is paired already, and has a switch of its own (`PROBE`, off). See
[IPHONE_PROBE.md](../IPHONE_PROBE.md).

`continuum` stands for `python3 -m continuum_setup` in the folder that `materialize.py` makes. That folder gets only the BariStore files listed in
`baristore.json`, from one commit, each checked against its SHA-256.

## Rules

- The release and its key list are checked against the owner's root key, and the package against the release, before anything is asked for.
- The user agrees to every App ID and certificate first. Nothing is ever revoked or deleted.
- App IDs, certificates, devices and groups are asked for once. After that they are only looked for, whatever the answer was. The one exception is a
  connection that this very request wrote nothing to: that is counted, not guessed from the error.
- The signed package is read again from the file by code that did not sign it (`verify.py`): every page, file, seal, signature, permission, and that
  the programs are the ones of the release. All slices of a program have to say the same, and the key file inside has to be the approved one.
- A failed upload can be repeated at once. The request to install is written down first and never sent again. What came of it is read from the iPhone
  after a restart.
- What the app says about itself is only a hint. Its parts, team, signing certificate, code, storage and permissions have to be what iOS says about
  each of them, and no other app may use its storage. The name of the signer proves nothing. All of this is asked for again before the pairing is
  given and before it is taken back.
- `continuum repair` changes nothing in the Apple account. Each permission is written down before it is sent. If the iPhone doesn't list that very
  one afterwards, it is not sent again. That it is still missing after a restart, or has run out, proves nothing.
- Only uploads of this program are removed from the iPhone, and only once no installation can use them.
- The pairing goes into Continuum's Documents as a new file. The user chooses it in Continuum, which checks it. None of Continuum's files are changed.

- Pairing on the iPhone ends by itself after 5 minutes. Until then a-Shell plays silence, so that iOS doesn't pause it while the user is in Settings.
  The silence ends with the pairing, also after an error or Ctrl-C. The code is only shown, never logged.

## What stays closed

- **Repairing** (`REPAIR_IS_DESIGNED`), until Continuum's own record of App ID requests and this one can't both ask. The rules for that are in
  [AccountHandoff.swift](../phase4/AccountHandoff.swift), tested offline and not connected: the record has one owner. Setup can only take what
  Continuum had put down itself, so a copy that stopped in the middle of something stays closed. Open points: whether Continuum's file lock holds
  against a lock that Setup asks for from outside (a separate test with an empty file, with its own permission), and a design for when Setup is lost
  while it is the owner: until then nothing is given back. After all files were put back from an old backup, repair and requests have to stay closed.
- **Everything that installs or repairs** (`SIGNER_CAN_BE_PROVEN`), with or without a computer. No way is known to ask an iPhone which certificate
  signed an app and which code it is. The first look searches for one.
- **Installing** needs the user's word that nothing else asks for App IDs meanwhile. An open request or unfinished update stops it.
- **Without a computer**, on every iOS version and build that is not in `QUALIFIED`. None is.

## What BariStore may not do here

Its list of sign-in helper servers from the web, its DNS lookups through others, redirects and plain http are switched off. Its installer, store,
modules, enterprise and update parts are not included, nor are its functions that make or revoke certificates by themselves.

## Limits

- Pairing on the phone and reaching it from itself worked once, on one iPhone. Installing, the restart check, and handing over the pairing file are not proven
  on any.
- An iPhone with iOS 27.3.1 gave an empty list, without an error, when asked for extensions as `phone.py` does, and an empty list of permissions. So no
  copy would count as certain there: an installation can't be confirmed, and repairing stops.
- That Continuum opens is the user's answer. That it can renew itself shows only at its first renewal.
- A refusal by Apple (no room for an App ID or certificate) also counts as unknown, so that request stays blocked until it shows up.
- Copies installed another way have no `ContinuumInstallation` entry, and are not repaired. Updates inside Continuum have to keep that entry.
- A backup is not checked. The user is told so.
- The signing key and the pairing are files that only this program's folder protects.
- With no key and no room for another certificate, only `continuum repair` can help.
- Apple changes its sign-in often. The pinned version may stop working and then needs a new review.

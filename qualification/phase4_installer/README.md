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
| `continuum cancel` | Only before the iPhone was asked to install. |

`continuum` stands for `python3 -m continuum_setup` in the folder that `materialize.py` makes. That folder gets only the BariStore files listed in
`baristore.json`, from one commit, each checked against its SHA-256.

## Rules

- The release and its key list are checked against the owner's root key, and the package against the release, before anything is asked for.
- The user agrees to every App ID and certificate first. Nothing is ever revoked or deleted.
- App IDs, certificates, devices and groups are asked for once. Without an answer they are only looked for.
- A failed upload can be repeated at once. The request to install is written down first and never sent again. What came of it is read from the iPhone
  after a restart.
- A repair takes the team, identifiers and storage from the iPhone. If they can't be proven, it stops and changes nothing.

## What BariStore may not do here

Its list of sign-in helper servers from the web, its DNS lookups through others, redirects and plain http are switched off. Its installer, store,
modules, enterprise and update parts are not included, nor are its functions that make or revoke certificates by themselves.

## Limits

- Pairing, installing, the restart check, and handing over the pairing file are not proven on any iPhone.
- The record of App ID requests here has the format and rules of the one in Continuum, but iOS keeps the two apart: neither can read the other's file
  on the iPhone. Each reads the whole list from Apple right before it asks.
- That Continuum opens and can renew is the user's answer, not a measurement.
- Copies installed another way have no `ContinuumInstallation` entry, and are not repaired. Updates inside Continuum have to keep that entry.
- A backup is not checked. The user is told so.
- The signing key and the pairing are files that only this program's folder protects.
- With no key and no room for another certificate, only `continuum repair` can help.
- Apple changes its sign-in often. The pinned version may stop working and then needs a new review.

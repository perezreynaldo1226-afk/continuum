# A fresh inventory, with each certificate (disposable branch, never to be merged)

**Draft for review. Not to be run until the coordinator gives final readiness for an exact commit and the owner agrees.** The iPhone
was registered on 2026-12-30 (#55); this only reads.

This branch switches on one thing: `TRIAL_INVENTORY`. That opens `trial inventory`, a sign-in that only reads. `TRIAL`, `LIVE`, `PROBE`,
`PREREQUISITE_DEVICE`, `PREREQUISITE_CERTIFICATE`, `SIGNER_CAN_BE_PROVEN` and the other gates stay closed, and `PACKAGE` stays `None`. So nothing can be planned, signed, uploaded or installed,
and no App ID, profile, certificate or device can be asked for. With `TRIAL` off, the iPhone's upload, install and remove refuse even when
called directly.

## What it does

| Where | What | What it doesn't do |
| --- | --- | --- |
| Apple | Sign-in with your Apple ID: the password goes to Apple only, as in the diagnostics' design. Anisette data comes from SideStore's own servers, `new.ani.sidestore.io` and then `ani.sidestore.io` (two at most), which see that someone signs in, but not who. Apple may ask for a code, and may tell your other devices about a new sign-in. Then four lists: teams, development certificates, App IDs and devices | Nothing is created, changed or revoked. Any other request is refused before it leaves |
| iPhone | Through the pairing of the diagnostics, read only, over the loopback VPN: whether an app with the test name is there, and how many apps signed by a personal or paid Apple ID there are | No upload, no install, nothing removed. Nothing is written into `.continuum-diagnostic` |
| Here | In `Documents/.continuum-setup/tools`: the sign-in's own files (BariStore may replace its anisette identity there by itself after Apple refuses one; nothing else is cleared). No log of the sign-in. In `Documents/.continuum-setup`: the lock of the account ledger | No signing key is made. No trial is started: `trial.json` is not written |

It shows a summary with words and numbers only: account kind, App IDs left, the number of valid certificates, whether one of them has its key here,
whether the iPhone is registered, whether the test name is on the account or the iPhone, the number of developer-signed apps, and whether Setup or the
ledger has anything open, then `problems`. New: `certificate_list`, with `key_file` (whether Continuum has a signing key here: `here`,
`none` or `unreadable`) and for each listed certificate only: its kind (`Apple Development`, … or `other`), the tool that asked for it
(`AltStore`, `SideStore`, `BariStore`, `LiveContainer`, `Sideloadly` or `other`), the dates it is valid, whether it works now, and
whether Continuum's key is its key. No serial, name, team, number or machine name is shown.

**Expected:** `"device_registered": true` now; `"usable_certificate": false`, `no_usable_certificate` and `"key_file": "none"`, because
no signing key was ever made here. That is a result, not an error. Whether to ask for a certificate or to import one is decided
separately, after this.

## Before

- [ ] Final readiness for this exact commit: `________________`, archive SHA-256 `________________`, program `________________`
- [ ] The owner allowed this one inventory, with a sign-in. Nothing more is allowed by it.
- [ ] The pairing of the diagnostics is still in `Documents/.continuum-diagnostic/tools`. **No new pairing.**
- [ ] LocalDevVPN and Wi-Fi are on, and the iPhone is unlocked.

## In a-Shell

### 1. Get the accepted commit, in a new folder

With the accepted commit in place of `COMMIT` (40 characters). The folder name is new, `inventory-8`: `materialize.py` never writes
into a folder that is there. Keep `inventory` to `inventory-7` and `register-1` as they are. Stop on any error or mismatch; curl's
progress lines are not errors.

```
cd ~/Documents
curl -L -o continuum-inventory-8.tgz https://codeload.github.com/perezreynaldo1226-afk/continuum/tar.gz/COMMIT
python3 -c "import hashlib; print(hashlib.sha256(open('continuum-inventory-8.tgz','rb').read()).hexdigest())"
```

It must print exactly the archive SHA-256 above. Only then:

```
tar -xzf continuum-inventory-8.tgz
python3 continuum-COMMIT/qualification/phase4_installer/materialize.py inventory-8
cd inventory-8
python3 -c "from continuum_setup import probe; print(probe.revision())"
```

It must print exactly `('COMMIT', 'PROGRAM')`, with the commit and program above. Anything else: stop and send it.

Keep Wi-Fi connected the whole time (Auto-Lock "Never" for the run, Low Power Mode off): the iPhone is reached over the VPN only
while it is on Wi-Fi.

### 2. The rehearsal (not needed again)

```
python3 -m continuum_setup.signin
```

a-Shell shows a page titled **REHEARSAL: nothing is sent**, with a yellow banner. Type **made-up words**, not your Apple ID or
password. The page offers no saved password there. Tap Show and Hide once, then Sign in. It asks for a pretend code: type any 6
digits. It ends with "Signed in" on the page; in a-Shell's terminal it says "The rehearsal worked". If the page doesn't show, doesn't
react, or it ends otherwise, stop there and send what you saw.

Passed on the iPhone, iOS 27.3.1 (24C101), on `b5151d6`: password field, code, and the way back to the terminal. The page hasn't
changed since (only what happens behind it), so it needn't be done again; do it again only if the page changes.

### 3. Only after the rehearsal worked, and the inventory is allowed: the inventory

In the same folder, `inventory-8`:

```
python3 -m continuum_setup.trial inventory
```

It uses `new`, then `io`. Another pair is chosen only when the coordinator names it, from `new`, `io` and `app`, for example
`python3 -m continuum_setup.trial inventory --anisette=io,app`. Nothing else is accepted.

Only after final readiness and your agreement. It signs in once. A stop is reviewed before any new attempt.

### Signing in

1. a-Shell shows the sign-in page, titled **Sign in to Apple**, without a banner.
2. **Apple ID and password** on the page. The password shows as dots; **Show** shows it while you check it, **Hide** hides it again.
   Tap **Sign in** once. The page empties the password field as soon as it is sent.
3. **Waiting:** it shows what it is doing and the seconds so far. After 300 s it stops at its next step. That isn't to the second:
   a request already on its way first ends by itself, which can take longer.
4. **The code**, if Apple asks: type it, or choose another way. The clock stands while it waits for you.
5. **The team**, if there is more than one.
6. The page says "Signed in". Go back to a-Shell's terminal: the inventory goes on there, and prints the summary.

The page signs in once. It never tries again by itself and has no button to: after an error or a cancel, run nothing again.

### If it stops or seems stuck

Before **Sign in** was tapped, nothing was sent. After it, how far Apple got may not be known: Apple may have counted the attempt,
sent a code, or told your other devices about a sign-in. In no case was anything asked of your developer account: no certificate,
App ID or device was made or changed.

| What you see | What it means | What to do |
| --- | --- | --- |
| "Cancelled before anything was sent" | Nothing was sent | Send that line |
| "No answer from a-Shell" on the page | a-Shell was in the background, or stopped | Bring a-Shell to the front. If it stays, go back to the terminal and send what it says |
| The seconds keep counting | Apple or a sign-in server answers slowly | Wait. After 300 s it stops at its next step and says so; that can take a while longer |
| "The sign-in was stopped …" or "… was cancelled" | How far Apple got isn't known | **Don't sign in again.** Send that message and wait |
| "Apple says the Apple ID or the password is wrong", or "refused … for now" | Apple's answer | **Don't try again.** Send that message: more attempts can lock the Apple ID |
| "Reading was stopped …" in the terminal | It had signed in, and only read. Nothing changed | Don't run it again. Send that message |
| "Sign-in diagnostic …" in the terminal, after the page stopped | Continuum's own summary: attempts, the servers' names (`new`, `io`), Apple's code if it is a known one, where it stopped. No password, Apple ID, phone number or server words | Send those lines as they are, with the message below them. **Don't sign in again**, also not with another server |
| "… IdentityRefused …", "Apple turned down the sign-in identity" | Apple refused the anisette server's identity, not your password | **Don't sign in again.** Send the lines and wait |
| Anything else | | Send that line. Don't run it again by yourself |

Afterwards, copy the summary it prints and send only that. Then turn the VPN off.
Send nothing from `.continuum-setup` or `.continuum-diagnostic`: they have the sign-in, the pairing key and logs.

# The trial's inventory (disposable branch, never to be merged)

This branch switches on one thing: `TRIAL_INVENTORY`. That opens `trial inventory`, a sign-in that only reads. `TRIAL`, `LIVE`, `PROBE`,
`SIGNER_CAN_BE_PROVEN` and the other gates stay closed, and `PACKAGE` stays `None`. So nothing can be planned, signed, uploaded or installed,
and no App ID, profile, certificate or device can be asked for. With `TRIAL` off, the iPhone's upload, install and remove refuse even when
called directly.

## What it does

| Where | What | What it doesn't do |
| --- | --- | --- |
| Apple | Sign-in with your Apple ID: the password goes to Apple only, as in the diagnostics' design. Anisette data comes from `ani.sidestore.io` or `ani.sidestore.app`, which see that someone signs in, but not who. Apple may ask for a code, and may tell your other devices about a new sign-in. Then four lists: teams, development certificates, App IDs and devices | Nothing is created, changed or revoked. Any other request is refused before it leaves |
| iPhone | Through the pairing of the diagnostics, read only, over the loopback VPN: whether an app with the test name is there, and how many apps signed by a personal or paid Apple ID there are | No upload, no install, nothing removed. Nothing is written into `.continuum-diagnostic` |
| Here | In `Documents/.continuum-setup/tools`: the sign-in's own files and BariStore's log. In `Documents/.continuum-setup`: the lock of the account ledger | No signing key is made. No trial is started: `trial.json` is not written |

It shows a summary with words and numbers only: account kind, App IDs left, the number of valid certificates, whether one of them has its key here,
whether the iPhone is registered, whether the test name is on the account or the iPhone, the number of developer-signed apps, and whether Setup or the
ledger has anything open. It ends with `problems`.

**Expected:** `"usable_certificate": false` and `no_usable_certificate`, because no signing key was ever made here. That is a result, not an
error. What a certificate for the trial would be is decided separately.

## Before

- [ ] The coordinator accepted this exact commit: `________________`, and its Mac run passed: `________________`
- [ ] The owner allowed this one inventory, with a sign-in. Nothing more is allowed by it.
- [ ] The pairing of the diagnostics is still in `Documents/.continuum-diagnostic/tools`. **No new pairing.**
- [ ] LocalDevVPN and Wi-Fi are on, and the iPhone is unlocked.

## In a-Shell

With the accepted commit in place of `COMMIT` (40 characters):

```
cd ~/Documents
curl -L -o continuum-inventory.tgz https://codeload.github.com/perezreynaldo1226-afk/continuum/tar.gz/COMMIT
tar -xzf continuum-inventory.tgz
python3 continuum-COMMIT/qualification/phase4_installer/materialize.py inventory
cd inventory
python3 -m continuum_setup.trial inventory
```

### Signing in

1. **Apple ID:** type it and press return.
2. **A test word:** it asks you to type `hidden` while typing is switched off, then whether the letters showed.
   - **They didn't show:** answer `no`. Then type the password. Nothing shows while you type, not even dots. Press return. It says `Got it.`
   - **They showed, or a-Shell can't hide typing:** answer `yes`. Don't type the password. Copy it, for example in the Passwords
     app, come back to a-Shell, type `paste` and press return. It is read from the clipboard, and the clipboard is emptied right after. If
     your iPhone shares its clipboard with a Mac (Handoff), the Mac sees it while it is copied.
3. **Waiting:** every 5 seconds without news it shows what it is doing, with the time so far: `Signing in to Apple … 25 s`. A code from
   Apple can take as long as you need. The clock stops while it waits for you.
4. **The code**, if Apple asks: type it, or the number of another way from the list.
5. **The team**, if there is more than one.

### If it stops or seems stuck

| What you see | What it means | What to do |
| --- | --- | --- |
| No reaction after you typed and pressed return | The program waits for input | Press **ctrl**, then **c** (a-Shell's ctrl key is above the keyboard). Nothing was sent. Send the last line |
| `Signing in to Apple … 120 s` and counting | Apple or a sign-in server answers slowly | Wait. After 5 minutes it stops by itself and says so |
| "The sign-in didn't finish in 5 minutes" | Stopped. It only signed in, so nothing changed on your account | Check Wi-Fi, then run `python3 -m continuum_setup.trial inventory` once more |
| "This didn't finish in 3 minutes" | Looking for the iPhone or reading the lists took too long. Nothing changed | Check that LocalDevVPN is on and a-Shell is in front, then run it once more |
| "Wrong password", "locked", "too many" | Apple's answer | Stop. **Don't try again** and send that line: more attempts can lock the Apple ID |
| Anything else | | Send that line. Don't run it again by yourself |

Afterwards, copy the summary it prints and send only that. Then turn the VPN off.
Send nothing from `.continuum-setup` or `.continuum-diagnostic`: they have the sign-in, the pairing key and logs.

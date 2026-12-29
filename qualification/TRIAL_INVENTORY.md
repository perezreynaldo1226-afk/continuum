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

### First, without signing in: can a-Shell hide typing?

```
python3 -m continuum_setup.prompt
```

It asks you to type the word `hidden`, then whether any letters showed. It signs in nowhere and sends nothing. Only if it ends with
"Hidden typing works here" go on. Otherwise send the line it ends with: then the password can't be typed safely in a-Shell, and
nothing will ask for it.

### Signing in

1. **Apple ID:** type it and press return.
2. **The same test again,** right before the password: type `hidden`, then answer `no` if no letters showed. Anything else, and
   the password isn't asked.
3. **Password:** nothing shows while you type, not even dots. Press return. It says `Got it.`
4. **Waiting:** every 5 seconds without news it shows what it is doing, with the time so far: `Signing in to Apple … 25 s`.
5. **The code**, if Apple asks: type it, or the number of another way from the list. The clock stops while it waits for you.
6. **The team**, if there is more than one.

### If it stops or seems stuck

Before the password was sent, a stop changes nothing anywhere. After it, how far Apple got may not be known: Apple may have
counted the attempt, sent a code, or told your other devices about a sign-in. In no case was anything asked of your developer
account: no certificate, App ID or device was made or changed.

| What you see | What it means | What to do |
| --- | --- | --- |
| A message ending "nothing was sent to Apple" | Stopped before the password was sent | Send that line |
| No reaction for a long time, no counting | The program waits for input | Press **ctrl**, then **c** (a-Shell's ctrl key is above the keyboard). Send what it says |
| `Signing in to Apple … 120 s` and counting | Apple or a sign-in server answers slowly | Wait. After 5 minutes it stops at its next step, at most a minute later, and says so |
| "The sign-in was stopped here …" | How far Apple got isn't known | **Don't sign in again.** Send that message and wait |
| "Reading was stopped …" | It had signed in, and only read. Nothing changed | Don't run it again. Send that message |
| "Wrong password", "locked", "too many" | Apple's answer | **Don't try again.** Send that line: more attempts can lock the Apple ID |
| Anything else | | Send that line. Don't run it again by yourself |

Afterwards, copy the summary it prints and send only that. Then turn the VPN off.
Send nothing from `.continuum-setup` or `.continuum-diagnostic`: they have the sign-in, the pairing key and logs.

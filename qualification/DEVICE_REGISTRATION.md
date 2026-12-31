# Registering this iPhone (disposable branch, never to be merged)

**Final readiness (coordinator, 2026-12-30), registration only, for the exact tested commit
`2501528a64ccd10babc921602a61ab013871fa09`** (CI run 52641779186). Use that commit's archive, not a later head of this branch. Run only
after the owner's own, separate permission for one registration.

This branch switches on one thing: `PREREQUISITE_DEVICE`. That opens `prerequisites device`: one request to Apple to register this
iPhone to your Apple ID, after your yes. `PREREQUISITE_CERTIFICATE`, `TRIAL`, `TRIAL_INVENTORY`, `LIVE`, `PROBE` and the other gates
stay closed. So no certificate, App ID, profile or app group can be asked for, nothing is revoked, and nothing is signed, uploaded or
installed.

**This is the first change to your Apple developer account.** A registered device can't be taken off again before the membership
year ends, and it uses one of the account's device places.

## What it does

| Where | What | What it doesn't do |
| --- | --- | --- |
| Apple | The same sign-in page as the inventory (unchanged), the same anisette servers (`new`, then `io`). Only lists are read: teams, certificates (more than once: also as the exact list your yes is bound to), App IDs, devices. After your yes, and a fresh read that must match, **one request: `addDevice`**, for this iPhone's number, named "iPhone". Then the device list is read again, to see that Apple has it | Nothing else is asked. Any other request is refused before it leaves. If the answer is unclear, it is never sent again |
| iPhone | Through the pairing of the diagnostics, read only: its number, iOS version and build, model and start; whether an app with the test name is there; how many developer-signed apps there are | No upload, no install, nothing removed, no profile, no pairing file written |
| Here | In `Documents/.continuum-setup`: `prerequisites.json` and `prerequisites/attempt.json`, the record of this one request, written before it is sent; the lock of the account ledger. The sign-in's own files in `tools` | No signing key is made. Setup and the trial refuse to start while this request isn't settled |

## Before

- [x] Final readiness for `2501528a64ccd10babc921602a61ab013871fa09`, program `ee3440d5d2abded46ae34fd058f8433aade422d215a38aa5804ebbbb1d5fce75`
- [ ] The owner allows this one registration. Nothing more is allowed by it.
- [ ] The pairing of the diagnostics is still in `Documents/.continuum-diagnostic/tools`. **No new pairing.**
- [ ] LocalDevVPN and Wi-Fi are on, and the iPhone is unlocked.

## In a-Shell

### 1. Get the accepted commit, in a new folder

The folder is new, `register-1`: `materialize.py` never writes into a folder that is there. Keep `inventory` to `inventory-7` as they
are. If `register-1` is there, take another new name. Stop on any error or mismatch; curl's progress lines are not errors.

```
cd ~/Documents
curl -L -o continuum-register-1.tgz https://codeload.github.com/perezreynaldo1226-afk/continuum/tar.gz/2501528a64ccd10babc921602a61ab013871fa09
python3 -c "import hashlib; print(hashlib.sha256(open('continuum-register-1.tgz','rb').read()).hexdigest())"
```

It must print exactly `115c59238f1929efad5d316c86b8bde47e0ea0c8ed97872d595c5aaa1155d693`. Only then:

```
tar -xzf continuum-register-1.tgz
python3 continuum-2501528a64ccd10babc921602a61ab013871fa09/qualification/phase4_installer/materialize.py register-1
cd register-1
python3 -c "from continuum_setup import probe; print(probe.revision())"
```

It must print exactly
`('2501528a64ccd10babc921602a61ab013871fa09', 'ee3440d5d2abded46ae34fd058f8433aade422d215a38aa5804ebbbb1d5fce75')`. Anything else:
stop and send it.

The sign-in page is the same as the inventory's (unchanged since `383d4a2`), so no new rehearsal is needed.

### 2. Register

```
python3 -m continuum_setup.prerequisites device
```

1. **Sign in** on the page, as for the inventory: Apple ID, password, the code if Apple asks, the team if there is more than one. The
   page says "Signed in"; go back to a-Shell's terminal.
2. It reads the account and the iPhone, then shows **two lines**:
   - "Apple will be asked once to register this iPhone (MODEL, iOS VERSION (BUILD), its number ending in ________) to this Apple ID. It
     can't be taken off again before the membership year ends."
   - "Nothing else is asked for or changed: no certificate, App ID, profile or app. If Apple's answer is unclear, it is only looked
     for afterwards, never sent again."
3. Check the iOS version and build against Settings › General › About › iOS Version, for example "27.3.1 (24C101)". The model is
   Apple's own short name for the hardware, such as `iPhone16,2`, not the name shown in Settings. The number isn't shown in Settings:
   it is what this iPhone told Continuum over its own pairing, and only its last 8 characters are shown. At **Go on? Type yes:**
   type `yes` only if the version and build are this iPhone's. Anything else asks nothing.
4. It reads everything again. If anything changed since the lines were shown (another start of the iPhone, the device or certificate
   list), it stops and asks nothing.
5. It asks Apple once, reads the device list again, and prints `{"done": "device"}`.

### If it stops

Until **Go on?** was answered yes, nothing was asked of your developer account.

| What you see | What it means | What to do |
| --- | --- | --- |
| "Apple knows this iPhone already. Nothing is asked." | It is registered already | Send that line. Nothing more is needed for this step |
| "This can't start: …" | Setup, the ledger or another request has something open | Send that line |
| "Something changed since you agreed. Nothing was asked." | The fresh read differed: for example the iPhone restarted | Send that line. Don't run it again by yourself |
| "Apple lists a certificate that can't be read …" | Your yes couldn't be bound to the exact certificate list | Send that line |
| "Apple couldn't be reached, and nothing was asked." | Nothing left this iPhone | Send that line; it may be agreed to again, after the coordinator says so |
| "Apple's answer wasn't clear. It is not sent again." | Apple may or may not have done it | **Don't run `device` again** (it refuses anyway). Send that line and wait |
| A sign-in message, or "Sign-in diagnostic …" | As in the inventory guide: the sign-in stopped, nothing was asked of the account | **Don't sign in again.** Send the lines as they are |
| Anything else | | Send that line. Don't run it again by yourself |

### Later, only if the answer wasn't clear, and only when the coordinator says so

```
python3 -m continuum_setup.prerequisites look
```

It signs in and only reads the device list: `"device": "done"` if Apple has this iPhone now, otherwise `"unclear"` again. It never asks
again.

Afterwards send only the last line it printed. Then turn the VPN off. Send nothing from `.continuum-setup` or `.continuum-diagnostic`:
they have the sign-in, the pairing key and logs.

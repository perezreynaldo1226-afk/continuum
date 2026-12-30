# Revoking one of your old certificates (disposable branch, never to be merged)

**Draft for review. Not ready to run.** Use only after the coordinator's final readiness for the exact tested commit
`1888563cab810a87284eb696de5981e501ada88e`, and after the owner's own, separate permission for **one** certificate. Use that commit's
archive, not a later head of this branch.

This branch switches on one thing: `PREREQUISITE_REVOKE`. That opens `prerequisites revoke`: one request to Apple to revoke **one**
certificate you choose from the list, after you type two answers. `PREREQUISITE_DEVICE`, `PREREQUISITE_CERTIFICATE`, `TRIAL`,
`TRIAL_INVENTORY`, `LIVE`, `PROBE` and the other gates stay closed. So no certificate is made, no device is registered, no App ID,
profile or app group is asked for, and nothing is signed, uploaded, installed or removed.

## What revoking means

- **It can't be undone.**
- **It is account-wide.** Every app signed with that certificate stops opening at once, **on every device** that uses this Apple ID's
  certificate, not only this iPhone. That includes the tool that made it, if its own app is signed with it.
- Nothing here brings those apps back: they have to be signed and installed again by their own tool. Your apps, their data, your
  Setup records and the pairing stay as they are; nothing is deleted.
- The tool that made the certificate may later revoke Continuum's own certificate in turn.
- It is only for an iPhone on which Continuum was never installed.

**One certificate per run.** The second is a separate run, with its own permission, and only after the first has been confirmed
gone, on a fresh read-only inventory of the account (step 4).

## What it does

| Where | What | What it doesn't do |
| --- | --- | --- |
| Apple | The same sign-in page as before (unchanged since `383d4a2`) and the same anisette servers. Only lists are read: teams, certificates, App IDs, devices. Each certificate's number must match the one inside it. After your two answers, everything is read again and must match. Then **one request: `revokeDevelopmentCert`**, for the one you chose. Then the whole certificate list is read again, and it must no longer be there | No other request can leave: anything else is refused first. Continuum's own certificate and anything named for Continuum or BariStore is never listed. If the answer is unclear, it is never sent again. The certificate's number is only in the request, never written down or shown |
| iPhone | Through the pairing of the diagnostics, read only: its number, iOS version and build, start; the whole list of its apps (it must be complete), and whether any of them carries Continuum's marker. That is limited evidence: it doesn't prove no copy of Continuum is there, which is why your `never` is asked for too | No upload, no install, nothing removed, no profile, no pairing file written |
| Here | In `Documents/.continuum-setup`: `prerequisites.json`, with what you agreed to (written before the request is sent), and the journal | No signing key is made. If Continuum's records show anything was ever installed from here, it refuses |

## Before

- [ ] The coordinator's final readiness for `1888563cab810a87284eb696de5981e501ada88e`, program
      `b04acb6c6d3c88d75d0e5acdb085896fd4cf5140ad4b027a46243e2e9f38d341`
- [ ] The owner allows revoking **one** certificate. Nothing more is allowed by it.
- [ ] The pairing of the diagnostics is still in `Documents/.continuum-diagnostic/tools`. **No new pairing.**
- [ ] LocalDevVPN and Wi-Fi are on, and the iPhone is unlocked.

## In a-Shell

### 1. Get the tested commit, in a new folder

The folder is new, `revoke-1`. Keep `register-1` and `inventory` to `inventory-7` as they are. If `revoke-1` is there, take another
new name. Stop on any error or mismatch; curl's progress lines are not errors.

```
cd ~/Documents
curl -L -o continuum-revoke-1.tgz https://codeload.github.com/perezreynaldo1226-afk/continuum/tar.gz/1888563cab810a87284eb696de5981e501ada88e
python3 -c "import hashlib; print(hashlib.sha256(open('continuum-revoke-1.tgz','rb').read()).hexdigest())"
```

It must print exactly `1095d0bafabb5caaf77ebf55596a52fbc1c00d27acb533eab1a0fd31e7e94930`. Only then:

```
tar -xzf continuum-revoke-1.tgz
python3 continuum-1888563cab810a87284eb696de5981e501ada88e/qualification/phase4_installer/materialize.py revoke-1
cd revoke-1
python3 -c "from continuum_setup import probe; print(probe.revision())"
```

It must print exactly
`('1888563cab810a87284eb696de5981e501ada88e', 'b04acb6c6d3c88d75d0e5acdb085896fd4cf5140ad4b027a46243e2e9f38d341')`. Anything else:
stop and send it.

### 2. Revoke one

```
python3 -m continuum_setup.prerequisites revoke
```

1. **Sign in** on the page, as before. The page says "Signed in"; go back to a-Shell's terminal.
2. It reads the account and the iPhone, then lists the certificates that may be taken off, oldest ending first:
   `1. KIND, made by MAKER, valid FROM to UNTIL`. Check them against the inventory.
3. At **Which one should be taken off?** type its number. Enter alone stops, and nothing is asked.
4. It shows what that means, in five lines starting with "-". Read them.
5. At **Was Continuum ever installed on this iPhone?** type `never` only if it never was. Anything else stops.
6. At **Type "revoke certificate" to go on:** type exactly `revoke certificate`. Anything else stops, and nothing is asked.
7. It reads everything again. If anything changed since (the certificates, the iPhone's apps, another start of the iPhone), it stops
   and asks nothing.
8. It asks Apple once, reads Apple's whole certificate list again, and prints `{"done": "revoke"}` only if the one you chose is no
   longer on that fresh list.

Send only that last line. **Then stop.** Don't start the second one.

### 3. If it stops

Until you typed `revoke certificate`, nothing was asked of your developer account.

| What you see | What it means | What to do |
| --- | --- | --- |
| "Nothing was changed." | You pressed Enter, or an answer wasn't exactly `never` / `revoke certificate` | Nothing happened. Send that line |
| "None of the listed certificates may be taken off here. Nothing was asked." | Only protected ones are listed | Send that line |
| "This can't start: …" / "This is only for a free Apple ID." / "This iPhone isn't registered …" | Something is open, or the account isn't the expected one | Send that line |
| "Continuum may have been installed from here …" / "A copy of Continuum is on this iPhone …" | It can't prove that Continuum's certificate isn't the one | Send that line. Nothing was asked |
| "This iPhone's list of apps came back incomplete …" / "… apps changed while they were read." | The iPhone's answer couldn't be trusted | Send that line. Don't run it again by yourself |
| "Something changed since you agreed …" | The fresh read differed | Send that line. Don't run it again by yourself |
| "Apple lists a certificate …" / "Apple's list … came back incomplete" / "… changed while it was read." | Apple's list couldn't be trusted | Send that line |
| "Apple couldn't be reached, and nothing was asked." | Nothing left this iPhone | Send that line; it may be agreed to again, after the coordinator says so |
| "Apple's answer wasn't clear. It is not sent again." / "Apple hasn't confirmed the request yet …" | Apple may or may not have done it | **Don't run `revoke` again.** Send that line and wait |
| "That certificate was asked about before. It is never asked again." | It was asked once already | Send that line and wait |
| A sign-in message, or "Sign-in diagnostic …" | The sign-in stopped, nothing was asked of the account | **Don't sign in again.** Send the lines as they are |
| Anything else | | Send that line. Don't run it again by yourself |

### 4. Before the second: a fresh read-only inventory, only when the coordinator says so

`{"done": "revoke"}` came from Apple's list read right after the request. Before the second certificate is even considered, the
account is read again from scratch with the inventory you already ran for #56. It only reads: nothing is asked of the account.

In the folder you made then, `inventory-8` (commit `094253629ee914964b4c2ab0aa78646a63b7beba`):

```
cd ~/Documents/inventory-8
python3 -c "from continuum_setup import probe; print(probe.revision())"
```

It must print exactly
`('094253629ee914964b4c2ab0aa78646a63b7beba', 'c4540e7d44027a37b0e4edeed2e3c2516811ca81d6f5d40392b4b92065134f05')`. Then:

```
python3 -m continuum_setup.trial inventory
```

Sign in as before. Compare its summary with the earlier inventory:

- `certificates: 1`, and the one listed is the one you **didn't** choose: the same kind, maker and dates as before.
- `account: free`, `device_registered: true`, `app_ids_left: 10`, as before.
- `setup_waits: true`, and `setup_waits` in `problems`, are expected: that older program doesn't know the new record of the
  revocation and plays safe. It changes nothing.
- `developer_signed_apps` may stay the same: the apps are still installed, they just no longer open.

If anything else differs, stop and send it. Send the summary as it is printed.

**Not `prerequisites look` for this.** For a revocation already done, `look` only repeats the "done" Continuum saved; it doesn't ask
Apple again. It reads Apple's list only for a revocation whose answer was unclear. So use `look` only after an unclear answer, and
only when the coordinator says so; it never asks again.

### 5. The second certificate

Only after the coordinator has reviewed the inventory of step 4 and says so, and **with your own new permission for that one**. In
the same `revoke-1` folder (the program is the same; the records stay in `.continuum-setup`), check the revision as in step 1, run
step 2 again and choose the other one. Afterwards the same fresh inventory as in step 4: `certificates: 0`.

Afterwards turn the VPN off. Send nothing from `.continuum-setup` or `.continuum-diagnostic`: they have the sign-in, the pairing key
and logs.

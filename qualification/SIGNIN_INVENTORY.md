# A read-only sign-in, to see why the last one stopped (disposable branch, never to be merged)

**Draft for review. Not to be run until the coordinator gives final readiness for the exact tested commit
`4f70f376a568eb092610d16c76bdde65cfa1a323` and the owner agrees.** Use that commit's archive, not a later head of this branch. (The copy of this guide inside that archive still names the earlier candidate `92c562f`; follow this one.)

The revoke run on `1888563` (#62) stopped at Apple's sign-in: four attempts, all `Other` at the password step, with no Apple code.
Nothing was asked of the account. This run is the same read-only inventory as #56. It only reads, with one change to what the terminal
says, and one change to when the sign-in stops (#63).

This branch switches on one thing: `TRIAL_INVENTORY`. `TRIAL`, `LIVE`, `PROBE`, `PREREQUISITE_DEVICE`, `PREREQUISITE_CERTIFICATE`,
`PREREQUISITE_REVOKE` and the other gates stay closed. So nothing can be revoked, made, registered, signed, uploaded or installed.

## What is new (#63)

- If the sign-in fails, the terminal also says **where in the password step** each attempt stopped: getting the anisette headers, or
  Apple's first step (the name), or the second (the password proof). It also says **what was beneath it**, in fixed words: the anisette
  server didn't answer or couldn't be used, no answer in time, the connection failed, an HTTP status number from Apple, or Apple's answer
  wasn't readable.
- It says whether the **password-proof request may have been sent, wasn't sent, or can't be told**. That is never a claim that Apple
  received it. If the count it relies on is missing, malformed, replaced or reset, the answer is "can't be told", never "wasn't
  sent".
- **Fewer password proofs.** If one may have been sent (or it can't be told) and what came back is unclear, the sign-in stops there. No
  other server or identity is tried, so the password is not sent again. The page then says "The sign-in didn't work (ProofUnclear)".
- Unchanged: the sign-in page, the two servers (`new`, then `io`), the identity files, and that it signs in only once.

## What it does

| Where | What | What it doesn't do |
| --- | --- | --- |
| Apple | Sign-in with your Apple ID, as for #56. Then four lists: teams, development certificates, App IDs and devices | Nothing is created, changed or revoked. Any other request is refused before it leaves |
| iPhone | Through the pairing of the diagnostics, read only: whether an app with the test name is there, and how many developer-signed apps there are | No upload, no install, nothing removed |
| Here | In `Documents/.continuum-setup/tools`, the sign-in's own files, as before. No log of the sign-in | No signing key is made. No trial is started |

**Expected if it signs in:** the same as the #56 inventory: free account, `app_ids_left: 10`, `device_registered: true`,
`certificates: 2` with the same kinds and dates, `"key_file": "none"`, and `no_usable_certificate`. `setup_waits` should be `false`:
the revoke run stopped before writing anything.

## Before

- [ ] Final readiness for `4f70f376a568eb092610d16c76bdde65cfa1a323`, program `e45fd715461ae62d4b3ff1bd42aa35b56367459848579ebff2154f14dca1b101`
- [ ] The owner allowed this one read-only sign-in. Nothing more is allowed by it.
- [ ] The pairing of the diagnostics is still in `Documents/.continuum-diagnostic/tools`. **No new pairing.**
- [ ] Wi-Fi is steady (Auto-Lock "Never" for the run, Low Power Mode off), LocalDevVPN is on, and the iPhone is unlocked.

## In a-Shell

### 1. Get the tested commit, in a new folder

The folder is new, `inventory-9`. Keep `inventory` to `inventory-8`, `register-1` and `revoke-1` as they are. Stop on any error or
mismatch; curl's progress lines are not errors.

```
cd ~/Documents
curl -L -o continuum-inventory-9.tgz https://codeload.github.com/perezreynaldo1226-afk/continuum/tar.gz/4f70f376a568eb092610d16c76bdde65cfa1a323
python3 -c "import hashlib; print(hashlib.sha256(open('continuum-inventory-9.tgz','rb').read()).hexdigest())"
```

It must print exactly `04b077751890c821ec6fd558861579d84ca2a4c88fa476e5cd9c6f88a448ad5c`. Only then:

```
tar -xzf continuum-inventory-9.tgz
python3 continuum-4f70f376a568eb092610d16c76bdde65cfa1a323/qualification/phase4_installer/materialize.py inventory-9
cd inventory-9
python3 -c "from continuum_setup import probe; print(probe.revision())"
```

It must print exactly
`('4f70f376a568eb092610d16c76bdde65cfa1a323', 'e45fd715461ae62d4b3ff1bd42aa35b56367459848579ebff2154f14dca1b101')`. Anything else:
stop and send it.

### 2. The inventory

```
python3 -m continuum_setup.trial inventory
```

Sign in on the page as for #56. The page signs in once, and has no button to try again.

### If it stops

Before **Sign in** was tapped, nothing was sent. In no case is anything asked of your developer account.

| What you see | What to do |
| --- | --- |
| "Sign-in diagnostic …" in the terminal | Send those lines as they are, with the message below them. **Don't sign in again**, also not with another server |
| "The sign-in didn't work (ProofUnclear)" on the page | The password proof may have been sent, and the answer wasn't clear, so nothing more was sent. **Don't sign in again.** Send the terminal's lines |
| "Apple says the Apple ID or the password is wrong", or "refused … for now" | **Don't try again.** Send that message: more attempts can lock the Apple ID |
| Anything else | Send that line. Don't run it again by yourself |

Afterwards send only the summary or the diagnostic lines. Then turn the VPN off. Send nothing from `.continuum-setup` or
`.continuum-diagnostic`: they have the sign-in, the pairing key and logs.

# A read-only sign-in, with a preflight first (disposable branch, never to be merged)

**Draft for review. Not to be run until the coordinator gives final readiness for the exact tested commit
`a9d36ba29577f6c22c3ea3d43210d67e7f4c50a3` and the owner agrees.** Use that commit's archive, not a later head of this branch. (The copy
of this guide inside that archive still names the earlier candidate `c76d497`; follow this one.)

The run on `4f70f37` signed in, then stopped at the team list: BariStore couldn't get fresh anisette data for it
(`HeadersUnavailable`), so no request went to the developer services. Its terminal said "ended at: the developer token", which was the
wrong step. Nothing was asked of the account.

This branch switches on one thing: `TRIAL_INVENTORY`. `TRIAL`, `LIVE`, `PROBE`, `PREREQUISITE_DEVICE`, `PREREQUISITE_CERTIFICATE`,
`PREREQUISITE_REVOKE` and the other gates stay closed. So nothing can be revoked, made, registered, signed, uploaded or installed.

## What is new

- **A preflight, before any Apple ID is asked for.** It checks four things:
  - Apple's two hosts (`gsa.apple.com`, `developerservices2.apple.com`), asked for their front page only, through Continuum's own
    connection with BariStore's Apple roots;
  - each anisette server (`new`, `io`), asked what it is, as a sign-in asks first;
  - Wi-Fi;
  - this iPhone, through the existing pairing, read only.

  Each line says "reached", "answered" or "found", or why not: the name wasn't found (DNS), TLS, no answer in time, the connection, an
  HTTP status number, the loopback VPN, or the pairing service. One anisette server answering is enough. Apple answering with
  "too many requests" (429), "unavailable" (5xx) or a redirect is **not ready**. Without Wi-Fi it is not ready, and the iPhone isn't
  even tried.
- **The sign-in happens only if all of that is ready, and only after you type `yes`.** If something isn't ready, nothing is signed in.
- **After the sign-in**, a failure names its step (the team list, or the developer services) and its error. It also lists each anisette
  server asked for that step's data, with its HTTP status or the network's part.
- Unchanged: the sign-in page, the two servers, the identity files, that it signs in only once, and that no second password proof is
  sent after an unclear one.

The iPhone part needs Wi-Fi: iOS takes no connection from this program on mobile data alone (BariStore's own notes). The Apple and
anisette checks work on either.

## Before

- [ ] Final readiness for `a9d36ba29577f6c22c3ea3d43210d67e7f4c50a3`, program `225b67c9451b8ac419a7dd178644b69f6d4edd66b24c79ca82b99a3571cdd187`
- [ ] The owner allowed this one read-only sign-in. Nothing more is allowed by it.
- [ ] The pairing of the diagnostics is still in `Documents/.continuum-diagnostic/tools`. **No new pairing.**
- [ ] Wi-Fi is on (Auto-Lock "Never" for the run, Low Power Mode off), LocalDevVPN is on, and the iPhone is unlocked.

## In a-Shell

### 1. Get the tested commit, in a new folder

The folder is new, `inventory-10`. Keep the older folders (`inventory` to `inventory-9`, `register-1`, `revoke-1`) as they are. Stop on
any error or mismatch; curl's progress lines are not errors.

```
cd ~/Documents
curl -L -o continuum-inventory-10.tgz https://codeload.github.com/perezreynaldo1226-afk/continuum/tar.gz/a9d36ba29577f6c22c3ea3d43210d67e7f4c50a3
python3 -c "import hashlib; print(hashlib.sha256(open('continuum-inventory-10.tgz','rb').read()).hexdigest())"
```

It must print exactly `9eb94682e3bce48694be980553745c7b08404d728e1762fe2ade6fdf439d131c`. Only then:

```
tar -xzf continuum-inventory-10.tgz
python3 continuum-a9d36ba29577f6c22c3ea3d43210d67e7f4c50a3/qualification/phase4_installer/materialize.py inventory-10
cd inventory-10
python3 -c "from continuum_setup import probe; print(probe.revision())"
```

It must print exactly
`('a9d36ba29577f6c22c3ea3d43210d67e7f4c50a3', '225b67c9451b8ac419a7dd178644b69f6d4edd66b24c79ca82b99a3571cdd187')`. Anything else:
stop and send it.

### 2. The one command

```
python3 -m continuum_setup.trial inventory
```

1. It prints `Preflight …` lines. If the last says **Not ready**, it stops there. Nothing was signed in: send the lines.
2. If it says **Ready for the sign-in**, it asks `Sign in to Apple now, once, to read the account? Type yes:`. Type `yes` only if you
   agree now. Anything else stops it, with nothing signed in.
3. Sign in on the page as before. The page signs in once, and has no button to try again.

To check the network alone, with no sign-in at all (for example, to compare two Wi-Fi networks): `python3 -m continuum_setup.trial
preflight`.

### If it stops

Before **Sign in** was tapped, nothing was sent with your Apple ID. The inventory only reads: it makes no change to your developer
account.

| What you see | What to do |
| --- | --- |
| "Not ready. Nothing was signed in." | Send the preflight lines. Don't sign in for now |
| "Sign-in diagnostic …" in the terminal | Send those lines as they are, with the message below them. **Don't sign in again**, also not with another server |
| "The sign-in didn't work (ProofUnclear)" on the page | The password proof may have been sent, and the answer wasn't clear, so nothing more was sent. **Don't sign in again.** Send the terminal's lines |
| "The sign-in didn't work (HeadersUnavailable)" on the page | It signed in; the next step's anisette data couldn't be had, so that request wasn't sent. **Don't sign in again.** Send the terminal's lines |
| "Apple says the Apple ID or the password is wrong", or "refused … for now" | **Don't try again.** Send that message: more attempts can lock the Apple ID |
| Anything else | Send that line. Don't run it again by yourself |

Afterwards send only the summary, the preflight lines or the diagnostic lines. Then turn the VPN off. Send nothing from
`.continuum-setup` or `.continuum-diagnostic`: they have the sign-in, the pairing key and logs.

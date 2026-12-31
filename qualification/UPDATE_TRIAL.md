# Update trial: does a newer version, put over an installed one, keep its data? (switched off, not run)

`continuum_setup/update_trial.py`, behind its own switch `UPDATE_TRIAL = False`, with `PACKAGES = None`: it accepts no
package. Nothing in this branch signs for a device, installs, asks Apple for anything or contacts an iPhone.

## The test app
`trial_app/update_main.swift`, built unsigned by `trial_app/build_update.py` with swiftc alone, the same bytes every
time. Two versions: A (1.0, build 1) and B (1.1, build 2, `-D CONTINUUM_UPDATE_B`). One part, no extensions, no app group,
no keychain group; its own name `continuum.qualification.update2.<team>`, which no other app has (not the first trial's, nor update1's: the first attempt's A, 2026-12-31, had no scene lifecycle and iOS 27 stopped it at launch).
- On its first start, A writes one check value, 16 random bytes and no secret, to `Documents/continuum-check.json` and to
  a keychain item of its own. It shows a code (the first 6 hex digits) for each place.
- B only reads them. It adds "B" to the file's `seen_by`, and shows the codes it finds, or NONE.

## What it asks, all of it
- **Apple:** for A, one App ID and its profile, through the first trial's guard and the account ledger, each written down before it is
  sent. B is signed with A's profile and certificate, so B needs no sign-in and asks Apple for nothing. If A's profile has
  less than an hour left, B stops.
- **The iPhone:** one upload and one request to install for each version, each written down first. B goes only over this trial's A,
  told by its marker and version. Within each step, a restart ends the step.
- **Reads:** iOS's Lookup of the test app, and the test app's own check file through house_arrest. Only that file is read.

## What it concludes
`confirm-a` comes after the owner has opened A. The check file, its value and both codes the owner types must agree; otherwise the
trial ends.

`confirm-b` comes after the owner has opened B. It reports, in words only:
- the version iOS lists;
- whether the file holds A's value (kept as a SHA-256 only);
- whether B saw it;
- whether both typed codes are A's.

`result` is `data_kept` only if all of those agree. That shows the Documents file and the keychain item survived this one replacement of
this one app, on this iOS. It shows nothing about an app group, extensions, Continuum's own data, or other iOS versions.

## Interlock
While a trial is started and neither done nor ended, Setup's plan starts nothing. A damaged record counts as open. The trial
starts nothing while Setup has an attempt, a waiting request or an unresolved update. `update_trial end`, typed, ends it,
and the record stays.

## Not yet
- A reviewed run of `build_update.py` to set `PACKAGES`.
- A disposable branch that switches on only `UPDATE_TRIAL`.
- The owner's approval for the exact budget: 1 App ID, 1 profile, 0 devices, 0 certificates.
- An interruption run (a strictly newer C) only after a successful A to B.

# Backup of the installed Continuum's Documents (switched off, not run)

`continuum_setup/backup.py`, behind `BACKUP = False`. Commands: `look`, `take [--data-only]`, `check NAME`.

## What it reads
- **Lookup:** one Lookup of the user apps, to find exactly one app with Setup's marker, whose marker names that app as its host.
- **house_arrest VendDocuments of that app:** the same way Setup already reaches it for the pairing file. LiveContainer has
  `UIFileSharingEnabled`.
- **Only reading:** the reader wraps AFC with `read_dir`, `read_file` and AFC's GET_FILE_INFO. It has no write, mkdir or
  remove. The runner pins this, along with a list of words backup.py may not contain.

## What a backup holds
- **Full backup:** Documents as LiveContainer keeps it: `Applications` (the added apps), `Data` (their data, `Data/AppGroup`
  included) and `Tweaks`.
- **`--data-only`:** leaves the app bundles out but keeps each one's `Info.plist`, which maps data to apps.
- **Settings (`settings.json`):** 14 on/off preferences that Continuum keeps in its own settings file (`@AppStorage` with no
  store at the pinned base), chosen by name.
  - That file also holds `LCCertificateData` and `LCCertificatePassword`. It is read in memory through VendContainer, one
    path only. Only the named true/false or number values are kept, and the file itself is never written.
  - If the container can't be opened, the backup is still complete, with settings "not reachable".
- **Never included, and the report says so:** apps in the shared app-group storage; the settings kept there, which is
  most of them (multitask, dock, JIT and others use `store: LCUtils.appGroupUserDefault`); keychain items; the signing certificate.
- **Restore:** not covered. Nothing here writes to the iPhone.

## When it counts as complete
- Not while Setup has an attempt open, and it holds Setup's lock.
- There must be enough free space on this device for every file, plus 256 MB to spare.
- Every name must be a single, NFC-normalised name with no path in it. Links are listed, never followed.
- Each file is copied into a new file (O_EXCL, O_NOFOLLOW), read in full, with nothing past its end.
- Afterwards the whole listing is read again. Any file's size or time changing, a file added or removed, or the iPhone
  restarting means the copy is no backup. It is left under `.partial-…` and the owner is told to close Continuum and retry.
- `backup.json` (paths, sizes, SHA-256) is written last and synced. Then a single rename gives the folder its final
  name, which never replaces an existing one.
- `check NAME` re-reads a backup on this device: missing, extra or changed files, and links.

## Tested
20 offline tests against a pretend AFC. Seven safeguards were removed one at a time (relisting, links, space, short read,
names, list before completion, install interlock), plus four on the settings (every key, any type, the raw file,
settings unchecked by `check`), and each was caught. The short-read and settings-check cases were only caught after
tests were added for them. No iPhone was read.

## Restoring: research, nothing built
What is known from the pinned source and from what Setup has already done on the owner's iPhone:
- **Documents can be written from a-Shell.** Setup writes the pairing file into the host's Documents through house_arrest
  VendDocuments, and that worked on the real iPhone. AFC also has a rename (0x18), which BariStore doesn't expose; a restore
  would reach it the way the backup reaches GET_FILE_INFO.
- **Data belongs to apps by `LCDataUUID`,** in each app's `Info.plist` (also `LCContainers`), pointing to
  `Data/Application/<uuid>`. A full backup restores both together and keeps the mapping. A data-only backup restores
  only into apps that still have those UUIDs.
- **Saved passwords** are stored by LiveContainer's SecItem hook in the access groups `<team>.com.kdt.livecontainer.shared(.N)`, tagged
  with the container (`alis`).
  - Only Continuum itself can read them, so no outside backup can.
  - They stay through an update with the same team and groups. The update trial measures this for its own app.
  - An export from inside Continuum is possible in principle, but it would hold every app's secrets. It would need its
    own design (encryption, same-device only) and review.
- **The shared app-group storage** (shared apps, most settings, SideStore's data) is reachable only from inside Continuum.
  The same goes for an in-app export.

**A safe restore would:**
- write only while Continuum isn't running, it would only start after a fresh `check NAME` of the backup, and never over
  existing files;
- write into a staging folder in Documents, then rename into place;
- re-read every file's SHA-256 through AFC afterwards;
- be journaled like Setup's other writes, so an interruption is seen;
- leave settings alone: writing the preferences file from outside is unsafe while cfprefsd may hold them, so settings
  would be reapplied from inside Continuum.

Its first use would be on the update trial's test app, never on Continuum first.

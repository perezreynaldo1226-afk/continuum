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
- **Never included, and the report says so:** apps kept in the shared app-group storage, Continuum's own settings
  (Library/Preferences), and keychain items. A Documents read can't reach them.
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
18 offline tests against a pretend AFC. Seven safeguards were removed one at a time (relisting, links, space, short read,
names, list before completion, install interlock), and each was caught. The short-read case was only caught after a test
was added for it. No iPhone was read.

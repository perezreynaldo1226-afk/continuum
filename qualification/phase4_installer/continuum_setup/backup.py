"""python3 -m continuum_setup.backup look | take [--data-only] | check NAME

Copies what the installed Continuum keeps in its Documents to this device, before Continuum is replaced, and only reads the iPhone.
What is in Documents: the apps added to Continuum (Applications), their data (Data), and tweaks (Tweaks). `--data-only` leaves out
the apps themselves, except for each app's Info.plist, which says which data is whose.

Also Continuum's own on/off preferences, by name, from its settings file (settings.json). That file also holds Continuum's
signing certificate and its password: it is read in memory, only the named on/off values are kept, and the file itself
is never written anywhere.

It isn't in a backup, and the report says so: apps kept in the shared storage, the settings kept there (most of them),
any passwords (the keychain), and the signing certificate. Nothing reads the first three this way, and nothing here puts
a backup back on the iPhone.

A backup is complete only if every file was read in full, the folder on the iPhone was the same before and after, and its list
was written last. The folder name it gets then is the only sign that it is complete."""

import hashlib
import json
import os
import plistlib
import sys
import time
import unicodedata

from baristore.device import services, session

from . import Stop, __main__ as program, files, journal, ledger as l, phone, probe, trial

FOLDER = "Continuum Backups"            # Beside .continuum-setup in a-Shell's Documents, where Files shows it.
PARTIAL = ".partial-"                   # A backup being made, or one that never finished.
LIST = "backup.json"
ROOT = "/Documents"
APPS = ROOT + "/Applications"
# What a backup never has, in fixed words.
NOT_INCLUDED = ["apps kept in the shared storage", "settings kept in the shared storage", "passwords (keychain)",
                "the signing certificate"]
SETTINGS = "settings.json"
# Continuum's own preferences that are on/off or a number, and nothing else: never the certificate, its password, an
# address, a device's identifier, a bookmark or a state of the moment. From @AppStorage without a store, at the pinned base.
SETTINGS_KEYS = frozenset({"BKNoWatchdogs", "dynamicColors", "LCAddOnsEnabled", "LCFrameShortcutIcons", "LCIgnoreJITOnLaunch",
                           "LCKeepSelectedWhenQuit", "LCLaunchInMultitaskMode", "LCLaunchMultitaskMaximized", "LCMultiAllowGameCategory",
                           "LCMultiAllowGameMode", "LCOpenWebPageWithoutAsking", "LCSharePrivateDataWithLiveProcess",
                           "LCSwitchAppWithoutAsking", "LCWaitForDebugger"})
MOST_SETTINGS = 4 << 20
MARGIN = 256 << 20                      # Free space kept on this device beyond the backup.
CHUNK = 4 << 20
MOST_FILES, DEEPEST = 200_000, 40
# AFC's file information: key, value, key, value, each ending with a zero byte.
GET_FILE_INFO = 0x0A


def check():
    from . import BACKUP
    if not BACKUP:
        raise Stop("This is a test build. The backup can't read an iPhone yet.")


def folder():
    return os.path.join(os.path.dirname(program.folder()), FOLDER)


# The iPhone: read only.

class Reader:
    """Continuum's Documents through AFC, read only: it has no way to write, make or remove. With the one more question a copy
    needs, what a name is, which BariStore's AFC doesn't ask."""

    def __init__(self, afc):
        self._afc = afc

    def close(self):
        self._afc.close()

    def read_dir(self, path):
        return self._afc.read_dir(path)

    def read_file(self, path, limit, at=0):
        return self._afc.read_file(path, limit, at)

    def info(self, path):
        body = self._afc._op(GET_FILE_INFO, self._afc._path(path))
        parts = body.split(b"\0")
        pairs = dict(zip(parts[0::2], parts[1::2]))
        try:
            kind = pairs[b"st_ifmt"].decode()
            size, mtime = int(pairs[b"st_size"]), int(pairs.get(b"st_mtime", b"0"))
        except (KeyError, ValueError, UnicodeDecodeError):
            raise Stop("The iPhone didn't say what a file is. Nothing was kept.") from None
        return kind, size, mtime


class BackupPhone:
    """This iPhone through the pairing of the diagnostics, as the trials have it. It can only look up Continuum and read its Documents."""

    def __init__(self, pairing, where):
        check()
        if where[0] != session.LOOPBACK or session.override_endpoint() or not pairing.record or not pairing.record.peer.public_key:
            raise Stop("The backup only uses this iPhone, through a pairing that proves it. Nothing was asked.")
        real = session.host_uuid
        session.host_uuid = lambda: pairing.host
        try:
            self.session = session.Session(pairing.record, where, True)
        finally:
            session.host_uuid = real

    def close(self):
        self.session.close()

    def boot(self):
        return self.session.properties.get("BootSessionUUID")

    def continuum(self):
        """(identifier, version) of the one Continuum on the iPhone: the app with Setup's marker, whose marker names it."""
        found = probe.looked_up(self.session, {"Command": "Lookup", "ClientOptions": {
            "ApplicationType": probe.APP, "ReturnAttributes": ["CFBundleIdentifier", "CFBundleShortVersionString", "CFBundleVersion", phone.MARKER]}})
        ours = [a for a in found.values() if isinstance(a.get(phone.MARKER), dict)]
        if len(ours) != 1:
            raise Stop("The iPhone doesn't show exactly one Continuum (%d). Nothing was copied." % len(ours))
        a = ours[0]
        name = a.get("CFBundleIdentifier")
        bundles = a[phone.MARKER].get("bundles")
        if not isinstance(name, str) or not isinstance(bundles, dict) or bundles.get("host") != name:
            raise Stop("Continuum's own record on the iPhone doesn't name it. Nothing was copied.")
        return name, "%s (%s)" % (a.get("CFBundleShortVersionString"), a.get("CFBundleVersion"))

    def documents(self, name):
        check()
        return Reader(services.app_container(self.session, name, True))

    def settings(self, name):
        """The named on/off preferences of Continuum's settings file, or None. Only that one file of its container is read."""
        check()
        path = "/Library/Preferences/%s.plist" % name
        try:
            afc = Reader(services.app_container(self.session, name, False))
        except services.ServiceError:
            return None
        try:
            kind, size, _ = afc.info(path)
            if kind != "S_IFREG" or size > MOST_SETTINGS:
                return None
            return chosen(afc.read_file(path, size + 1))
        except (Stop, services.ServiceError):
            return None
        finally:
            afc.close()


def chosen(data):
    """Only SETTINGS_KEYS, only true/false or a number. The rest of the file, the certificate in it, is dropped here."""
    try:
        found = plistlib.loads(data)
    except Exception:
        return None
    if not isinstance(found, dict):
        return None
    return {k: v for k, v in found.items() if k in SETTINGS_KEYS and type(v) in (bool, int, float)}


def connect(status):
    return trial.connect(status, BackupPhone)


def good_name(name):
    """A name that is one name: no folder in it, no way out, nothing that turns into another name here."""
    return bool(name) and name not in (".", "..") and "/" not in name and "\0" not in name and "\\" not in name and \
        "\ufffd" not in name and name == unicodedata.normalize("NFC", name) and len(name.encode()) <= 255 and not name.startswith(PARTIAL)


def listing(afc, data_only):
    """({path: (size, mtime)} of the files to copy, [(path, why)] of what isn't copied). Links are never followed."""
    out, skipped = {}, []

    def walk(path, depth):
        if depth > DEEPEST:
            raise Stop("Continuum's folders go deeper than a backup follows. Nothing was kept.")
        for n in sorted(afc.read_dir(path)):
            here = path + "/" + n
            if not good_name(n):
                raise Stop("A name in Continuum's Documents can't be copied as it is. Nothing was kept.")
            kind, size, mtime = afc.info(here)
            if kind == "S_IFDIR":
                if data_only and path == APPS:
                    if "Info.plist" in afc.read_dir(here):
                        k, s, m = afc.info(here + "/Info.plist")
                        if k == "S_IFREG":
                            out[here + "/Info.plist"] = (s, m)
                    skipped.append((here, "app left out"))
                    continue
                walk(here, depth + 1)
            elif kind == "S_IFREG":
                out[here] = (size, mtime)
            else:
                skipped.append((here, "link" if kind == "S_IFLNK" else "not a file"))
            if len(out) + len(skipped) > MOST_FILES:
                raise Stop("Continuum's Documents have more files than a backup takes. Nothing was kept.")

    walk(ROOT, 0)
    return out, skipped


# This device.

def free(path):
    s = os.statvfs(path)
    return s.f_bavail * s.f_frsize


def local(base, path):
    """Where a file of the iPhone goes in the backup: only below it."""
    assert path.startswith(ROOT + "/")
    parts = path[len(ROOT) + 1:].split("/")
    if not all(good_name(p) for p in parts):
        raise Stop("A name can't be copied as it is. Nothing was kept.")
    return os.path.join(base, "Documents", *parts)


def copy_one(afc, path, size, target):
    """Reads it in full into a new file, never over one. Its SHA-256."""
    os.makedirs(os.path.dirname(target), exist_ok=True)
    fd = os.open(target, os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0), 0o600)
    digest, done = hashlib.sha256(), 0
    with os.fdopen(fd, "wb") as f:
        while done < size:
            block = afc.read_file(path, min(CHUNK, size - done), done)
            if not block:
                break
            f.write(block)
            digest.update(block)
            done += len(block)
        if done != size or afc.read_file(path, 1, done):
            raise Changed()
        f.flush()
        os.fsync(f.fileno())
    return digest.hexdigest()


class Changed(Stop):
    def __init__(self):
        super().__init__("Continuum's files changed while they were copied. Close Continuum (swipe it away) and try again. "
                         "Nothing on the iPhone was changed; the unfinished copy stays as it is, named " + PARTIAL + "…")


def sync(path):
    if os.name == "posix":
        fd = os.open(path, os.O_RDONLY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)


def backups(where):
    """(complete backups, unfinished ones), by name."""
    if not os.path.isdir(where):
        return [], []
    names = sorted(os.listdir(where))
    done = [n for n in names if not n.startswith(".") and os.path.isfile(os.path.join(where, n, LIST))]
    return done, [n for n in names if n.startswith(PARTIAL)]


def verify(base):
    """Whether a finished backup on this device still has every file it lists, with the same bytes, and nothing else."""
    data = files.read(os.path.join(base, LIST))
    try:
        listed = files.loads(data)
        entries = {e["path"]: (e["size"], e["sha256"]) for e in listed["files"]}
        assert listed["schema"] == 1 and listed["complete"] is True
    except (TypeError, ValueError, KeyError, AssertionError):
        return {"result": "unreadable list"}
    present = {}
    for d, folders, names in os.walk(os.path.join(base, "Documents")):
        for n in folders + names:
            p = os.path.join(d, n)
            if os.path.islink(p):
                return {"result": "a link was added"}
        for n in names:
            p = os.path.join(d, n)
            present[ROOT + "/" + os.path.relpath(p, os.path.join(base, "Documents")).replace(os.sep, "/")] = p
    missing = [p for p in entries if p not in present]
    extra = [p for p in present if p not in entries]
    different = 0
    for p, (size, digest) in entries.items():
        if p in present:
            with open(present[p], "rb") as f:
                h, n = hashlib.sha256(), 0
                for block in iter(lambda: f.read(CHUNK), b""):
                    h.update(block)
                    n += len(block)
            different += (n, h.hexdigest()) != (size, digest)
    s = listed.get("settings")
    at = os.path.join(base, SETTINGS)
    if s is None:
        settings = "none" if not os.path.lexists(at) else "not listed"
    else:
        data = files.read(at) if os.path.isfile(at) and not os.path.islink(at) else None
        settings = "same" if data is not None and hashlib.sha256(data).hexdigest() == s.get("sha256") else "not the same"
    ok = not (missing or extra or different) and settings in ("none", "same")
    return {"result": "same" if ok else "not the same", "files": len(entries), "missing": len(missing), "extra": len(extra), "different": different,
            "settings": settings}


# The two runs.

class Backup:
    def __init__(self, folder_=None):
        check()
        self.home = folder_ or program.folder()
        os.makedirs(self.home, exist_ok=True)
        self.ledger = l.Ledger(self.home)       # Setup's lock: nothing else of Setup runs during a backup.
        self.where = os.path.join(os.path.dirname(self.home), FOLDER)

    def close(self):
        self.ledger.close()

    def waits(self):
        if journal.Journal(self.home).attempt is not None:
            raise Stop("An installation isn't finished, so Continuum may be half replaced. Nothing was copied. Run: continuum continue")

    def look(self, phone_):
        """What a backup would take, as counts and sizes. Changes nothing anywhere."""
        name, version = phone_.continuum()
        afc = phone_.documents(name)
        try:
            everything, skipped = listing(afc, False)
            data, _ = listing(afc, True)
        finally:
            afc.close()
        done, partial = backups(self.where)
        os.makedirs(self.where, exist_ok=True)
        return {"continuum": version, "files": len(everything), "size": sum(s for s, _ in everything.values()),
                "data_only_size": sum(s for s, _ in data.values()), "not_copied": len(skipped), "free_here": free(self.where),
                "backups": len(done), "unfinished_backups": len(partial), "never_included": NOT_INCLUDED}

    def take(self, phone_, data_only=False, status=lambda text, percent=None: None, clock=time.localtime):
        self.waits()
        name, version = phone_.continuum()
        boot = phone_.boot()
        afc = phone_.documents(name)
        try:
            before, skipped = listing(afc, data_only)
            total = sum(s for s, _ in before.values())
            os.makedirs(self.where, exist_ok=True)
            if free(self.where) < total + MARGIN:
                raise Stop("This device has %d MB free; the backup needs %d MB and keeps %d MB free. Nothing was copied."
                           % (free(self.where) >> 20, total >> 20, MARGIN >> 20))
            final = os.path.join(self.where, time.strftime("Continuum %Y-%m-%d %H%M%S", clock()) + (" data only" if data_only else ""))
            if os.path.lexists(final):
                raise Stop("A backup of this name is there already. Nothing was copied.")
            base = os.path.join(self.where, PARTIAL + os.urandom(4).hex())
            os.mkdir(base, 0o700)
            kept, done = [], 0
            for path in sorted(before):
                size = before[path][0]
                kept.append({"path": path, "size": size, "sha256": copy_one(afc, path, size, local(base, path))})
                done += size
                status("Copying Continuum's files", 100 * done // max(total, 1))
            # The same folder as before, file for file, and the same start of the iPhone.
            after, skipped_after = listing(afc, data_only)
            if after != before or skipped_after != skipped or phone_.boot() != boot:
                raise Changed()
        finally:
            afc.close()
        kept_settings = phone_.settings(name)
        if kept_settings is not None:
            files.publish(os.path.join(base, SETTINGS), json.dumps(kept_settings, indent=1, sort_keys=True).encode())
        record = {"schema": 1, "complete": True, "continuum": version, "data_only": data_only, "made": files.now(),
                  "files": kept, "not_copied": [{"path": p, "why": w} for p, w in skipped], "never_included": NOT_INCLUDED,
                  "settings": None if kept_settings is None else {"file": SETTINGS, "count": len(kept_settings),
                                                                  "sha256": hashlib.sha256(json.dumps(kept_settings, indent=1, sort_keys=True).encode()).hexdigest()}}
        files.publish(os.path.join(base, LIST), json.dumps(record, indent=1, sort_keys=True).encode())
        for d, _, _ in os.walk(base, topdown=False):
            sync(d)
        os.rename(base, final)              # The one step that makes it complete. It fails if anything has the name.
        sync(self.where)
        return {"result": "complete", "name": os.path.basename(final), "continuum": version, "files": len(kept), "size": done,
                "not_copied": len(skipped), "settings": "not reachable" if kept_settings is None else len(kept_settings),
                "never_included": NOT_INCLUDED}


def show(report):
    for k, v in report.items():
        print("  %s: %s" % (k.replace("_", " "), ", ".join(v) if isinstance(v, list) else v))


def main(argv):
    check()
    if argv[:1] == ["check"] and len(argv) == 2:
        if not good_name(argv[1]):
            raise Stop("Name one backup from: python3 -m continuum_setup.backup look")
        show(verify(os.path.join(folder(), argv[1])))
        return 0
    if argv not in (["look"], ["take"], ["take", "--data-only"]):
        print(__doc__.split("\n\n")[0])
        return 2
    b = Backup()
    try:
        if argv[0] == "take":
            b.waits()
        p = connect(lambda text, percent=None: print(text, flush=True))
        try:
            show(b.look(p) if argv == ["look"] else b.take(p, data_only=argv[1:] == ["--data-only"],
                                                            status=lambda t, n=None: print("\r%s %s%%" % (t, n), end="", flush=True)))
        finally:
            p.close()
    finally:
        b.close()
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except Stop as e:
        print(e)
        sys.exit(1)

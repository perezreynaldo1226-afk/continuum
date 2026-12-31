"""The backup against a pretend iPhone: Continuum's Documents as AFC shows them. Nothing real is read."""

import json
import os
import plistlib
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import unittest

import continuum_setup
from baristore.device import services
from continuum_setup import Stop, backup as b, files, journal, phone, probe

HOST = "com.kdt.livecontainer.TEAM"
SECRET = b"PRETEND-P12-CERTIFICATE"
PREFERENCES = plistlib.dumps({"LCCertificateData": SECRET, "LCCertificatePassword": "pretend-password", "LCDeviceUDID": "UDID-1",
                              "LCSideJITServerAddress": "http://10.0.0.2", "LCSwitchAppWithoutAsking": True, "BKNoWatchdogs": False, "LCStrictHiding": True,
                              "LCWaitForDebugger": "yes", "LCAddOnsEnabled": True, "LCLaunchExtensionFileBookmark": b"bookmark"})


class Afc:
    """A folder tree of the iPhone: {path: bytes} for files, a set of folders, {path: target} for links.
    `on_read(path, at)` is called before each read."""

    def __init__(self, tree, links=()):
        self.files = {p: d for p, d in tree.items()}
        self.dirs = {"/Documents", "/Library"}
        for p in list(self.files) + list(links):
            parts = p.split("/")
            for i in range(3, len(parts)):
                self.dirs.add("/".join(parts[:i]))
        self.links = set(links)
        self.on_read = lambda path, at: None
        self.short = set()                  # Read back with its last byte missing, though listed in full.
        self.writes = 0
        self.closed = False

    def close(self):
        self.closed = True

    def read_dir(self, path):
        names = set()
        for p in list(self.files) + list(self.dirs) + list(self.links):
            if p.startswith(path + "/") and p != path:
                names.add(p[len(path) + 1:].split("/")[0])
        return sorted(names)

    @staticmethod
    def _path(p):
        return p.encode() + b"\0"

    def _op(self, op, payload):
        assert op == b.GET_FILE_INFO, "only the question of what a name is"
        path = payload[:-1].decode()
        if path in self.links:
            kind, size = "S_IFLNK", 10
        elif path in self.dirs:
            kind, size = "S_IFDIR", 64
        elif path in self.files:
            kind, size = "S_IFREG", len(self.files[path])
        else:
            raise Stop("no such file")
        out = [b"st_size", str(size).encode(), b"st_blocks", b"8", b"st_nlink", b"1", b"st_ifmt", kind.encode(),
               b"st_mtime", str(hash(self.files.get(path, b"")) & 0xFFFFFFFF).encode(), b"st_birthtime", b"1"]
        return b"\0".join(out) + b"\0"

    def read_file(self, path, limit, at=0):
        self.on_read(path, at)
        data = self.files[path]
        return (data[:-1] if path in self.short else data)[at:at + limit]

    def write_file(self, *a, **k):
        self.writes += 1

    mkdir = remove = write_file


class Phone:
    def __init__(self, afc, marker=True, others=0, container=True):
        self.afc, self.marker, self.others, self.boots, self.session = afc, marker, others, "boot-1", None
        self.container = Afc({"/Library/Preferences/%s.plist" % HOST: PREFERENCES}) if container is True else container
        self.opened = []

    def boot(self):
        return self.boots

    def continuum(self):
        found = {HOST: {"CFBundleIdentifier": HOST, "CFBundleShortVersionString": "3.4", "CFBundleVersion": "1",
                        **({phone.MARKER: {"bundles": {"host": HOST}}} if self.marker else {})}}
        for n in range(self.others):
            found["other%d" % n] = {"CFBundleIdentifier": "other%d" % n, phone.MARKER: {"bundles": {"host": "other%d" % n}}}
        real = probe.looked_up
        probe.looked_up = lambda s, q: found
        try:
            return b.BackupPhone.continuum(self)
        finally:
            probe.looked_up = real

    def vend(self, session, name, documents):
        self.opened.append((name, documents))
        if documents:
            return self.afc
        if self.container is None:
            raise services.ServiceError("cannot open the container")
        return self.container

    def documents(self, name):
        return self.through(b.BackupPhone.documents, name)

    def settings(self, name):
        return self.through(b.BackupPhone.settings, name)

    def through(self, f, name):
        real = services.app_container
        services.app_container = self.vend
        try:
            return f(self, name)
        finally:
            services.app_container = real


def tree():
    return {"/Documents/Applications/Notes.app/Info.plist": b"<plist>notes</plist>",
            "/Documents/Applications/Notes.app/Notes": b"\xcf\xfa\xed\xfe" + b"x" * 5000,
            "/Documents/Data/Application/1111/Documents/notes.db": os.urandom(9 * 1024 * 1024 + 7),   # Over two reads.
            "/Documents/Data/Application/1111/Library/Preferences/app.plist": b"<plist/>",
            "/Documents/Tweaks/one.dylib": b"tweak"}


class Case(unittest.TestCase):
    def setUp(self):
        continuum_setup.BACKUP = True
        self.addCleanup(setattr, continuum_setup, "BACKUP", False)
        self.documents = tempfile.mkdtemp(prefix="documents-")
        self.addCleanup(shutil.rmtree, self.documents, True)
        self.home = os.path.join(self.documents, ".continuum-setup")
        self.where = os.path.join(self.documents, b.FOLDER)

    def backup(self):
        x = b.Backup(self.home)
        self.addCleanup(x.close)
        return x

    def stops(self, words, f, *a, **k):
        with self.assertRaises(Stop) as e:
            f(*a, **k)
        self.assertIn(words, str(e.exception))

    def contents(self, name):
        base = os.path.join(self.where, name, "Documents")
        out = {}
        for d, _, names in os.walk(base):
            for n in names:
                with open(os.path.join(d, n), "rb") as f:
                    out["/Documents/" + os.path.relpath(os.path.join(d, n), base)] = f.read()
        return out


class Gate(unittest.TestCase):
    def test_off_in_a_fresh_process(self):
        code = ("import continuum_setup\nfrom continuum_setup import Stop, backup as b\nassert continuum_setup.BACKUP is False\n"
                "for f, a in ((b.Backup, ('/x',)), (b.BackupPhone, (None, None)), (b.main, (['look'],)), (b.main, (['check', 'x'],))):\n"
                "    try:\n        f(*a)\n    except Stop as e:\n        assert 'test build' in str(e)\n        continue\n    raise SystemExit('open')\n"
                "print('closed')\n")
        r = subprocess.run([sys.executable, "-B", "-c", code], capture_output=True, text=True)
        self.assertEqual((r.stdout, r.returncode), ("closed\n", 0), r.stderr[-600:])

    def test_the_reader_has_no_way_to_write(self):
        for name in ("write_file", "mkdir", "remove", "rename", "set_file_time", "truncate"):
            self.assertFalse(hasattr(b.Reader, name), name)
        afc = Afc(tree())
        r = b.Reader(afc)
        for name in ("write_file", "mkdir", "remove"):
            with self.assertRaises(AttributeError):
                getattr(r, name)


class Backup(Case):
    def test_everything_copied_and_complete(self):
        afc = Afc(tree())
        report = self.backup().take(Phone(afc), clock=lambda: time.struct_time((2026, 12, 31, 9, 5, 0, 3, 365, 0)))
        self.assertEqual((report["result"], report["name"], report["files"], report["not_copied"]), ("complete", "Continuum 2026-12-31 090500", 5, 0))
        self.assertEqual(self.contents(report["name"]), afc.files)
        self.assertEqual((afc.writes, afc.closed), (0, True))
        listed = json.loads(open(os.path.join(self.where, report["name"], b.LIST)).read())
        self.assertEqual((listed["complete"], len(listed["files"]), listed["never_included"]), (True, 5, b.NOT_INCLUDED))
        self.assertEqual(b.verify(os.path.join(self.where, report["name"])),
                         {"result": "same", "files": 5, "missing": 0, "extra": 0, "different": 0, "settings": "same"})
        self.assertEqual(b.backups(self.where), ([report["name"]], []))

    def test_data_only_keeps_each_apps_info(self):
        afc = Afc(tree())
        report = self.backup().take(Phone(afc), data_only=True)
        got = self.contents(report["name"])
        self.assertIn("/Documents/Applications/Notes.app/Info.plist", got)
        self.assertNotIn("/Documents/Applications/Notes.app/Notes", got)
        self.assertEqual((report["files"], report["not_copied"]), (4, 1))
        self.assertTrue(report["name"].endswith(" data only"))

    def test_a_file_that_changes_is_no_backup(self):
        afc = Afc(tree())
        big = "/Documents/Data/Application/1111/Documents/notes.db"

        def grows(path, at):
            if path == big and at > 0:
                afc.files[big] += b"more"
        afc.on_read = grows
        self.stops("changed while they were copied", self.backup().take, Phone(afc))
        done, partial = b.backups(self.where)
        self.assertEqual((done, len(partial)), ([], 1))

    def test_a_file_added_during_the_copy_is_no_backup(self):
        afc = Afc(tree())

        def adds(path, at):
            afc.files["/Documents/Data/Application/1111/Documents/new"] = b"n"
        afc.on_read = adds
        self.stops("changed while they were copied", self.backup().take, Phone(afc))
        self.assertEqual(b.backups(self.where)[0], [])

    def test_the_same_size_but_another_time_is_no_backup(self):
        afc = Afc(tree())
        f = "/Documents/Tweaks/one.dylib"

        def rewrites(path, at):
            if path == f:
                afc.files[f] = b"TWEAK"
        afc.on_read = rewrites
        self.stops("changed while they were copied", self.backup().take, Phone(afc))

    def test_a_restart_during_the_copy_is_no_backup(self):
        afc, p = Afc(tree()), None

        def restarts(path, at):
            p.boots = "boot-2"
        afc.on_read = restarts
        p = Phone(afc)
        self.stops("changed while they were copied", self.backup().take, p)

    def test_a_file_read_short_is_no_backup(self):
        afc = Afc(tree())
        afc.short.add("/Documents/Data/Application/1111/Documents/notes.db")
        self.stops("changed while they were copied", self.backup().take, Phone(afc))
        self.assertEqual(b.backups(self.where)[0], [])

    def test_only_the_named_settings_and_never_the_certificate(self):
        p = Phone(Afc(tree()))
        report = self.backup().take(p)
        base = os.path.join(self.where, report["name"])
        self.assertEqual(json.loads(open(os.path.join(base, b.SETTINGS)).read()), {"LCSwitchAppWithoutAsking": True, "BKNoWatchdogs": False, "LCAddOnsEnabled": True})
        self.assertEqual(report["settings"], 3)
        for d, _, names in os.walk(base):
            for n in names:
                data = open(os.path.join(d, n), "rb").read()
                for private in (SECRET, b"pretend-password", b"UDID-1", b"10.0.0.2", b"bookmark", PREFERENCES):
                    self.assertNotIn(private, data, n)
        self.assertEqual(p.opened, [(HOST, True), (HOST, False)])
        self.assertEqual((p.container.writes, p.afc.writes), (0, 0))

    def test_settings_out_of_reach_leave_a_complete_backup(self):
        x = self.backup()
        for container in (None, Afc({})):
            report = x.take(Phone(Afc(tree()), container=container))
            self.assertEqual((report["result"], report["settings"]), ("complete", "not reachable"))
            base = os.path.join(self.where, report["name"])
            self.assertFalse(os.path.exists(os.path.join(base, b.SETTINGS)))
            self.assertEqual(b.verify(base)["settings"], "none")
            time.sleep(1.05)                # The next backup's name has the next second.

    def test_links_are_never_followed(self):
        afc = Afc(tree(), links={"/Documents/Data/Application/1111/Documents/elsewhere"})
        report = self.backup().take(Phone(afc))
        self.assertEqual(report["not_copied"], 1)
        listed = json.loads(open(os.path.join(self.where, report["name"], b.LIST)).read())
        self.assertEqual(listed["not_copied"], [{"path": "/Documents/Data/Application/1111/Documents/elsewhere", "why": "link"}])

    def test_names_that_lead_elsewhere(self):
        x = self.backup()
        for bad in ("..", "a\\b", "caf\u0065\u0301", "x\ufffd"):
            afc = Afc(dict(tree(), **{"/Documents/Data/" + bad: b"x"}))
            self.stops("can't be copied as it is", x.take, Phone(afc))
        self.assertEqual(b.backups(self.where), ([], []))

    def test_not_enough_space(self):
        real = b.free
        b.free = lambda path: 9 * 1024 * 1024 + b.MARGIN
        self.addCleanup(setattr, b, "free", real)
        self.stops("needs", self.backup().take, Phone(Afc(tree())))
        self.assertEqual(b.backups(self.where), ([], []))

    def test_only_the_one_continuum(self):
        x = self.backup()
        self.stops("exactly one Continuum (0)", x.take, Phone(Afc(tree()), marker=False))
        self.stops("exactly one Continuum (2)", x.take, Phone(Afc(tree()), others=1))

    def test_not_while_an_installation_is_open(self):
        x = self.backup()
        real = journal.Journal.attempt
        journal.Journal.attempt = property(lambda self: {"id": "a"})
        self.addCleanup(setattr, journal.Journal, "attempt", real)
        self.stops("isn't finished", x.take, Phone(Afc(tree())))

    def test_never_over_another(self):
        clock = lambda: time.struct_time((2026, 12, 31, 9, 5, 0, 3, 365, 0))
        x = self.backup()
        first = x.take(Phone(Afc(tree())), clock=clock)
        self.stops("is there already", x.take, Phone(Afc(tree())), clock=clock)
        self.assertEqual(b.verify(os.path.join(self.where, first["name"]))["result"], "same")

    def test_check_finds_a_changed_backup(self):
        x = self.backup()
        report = x.take(Phone(Afc(tree())))
        base = os.path.join(self.where, report["name"])
        with open(os.path.join(base, "Documents/Tweaks/one.dylib"), "wb") as f:
            f.write(b"tweaK")
        os.remove(os.path.join(base, "Documents/Data/Application/1111/Library/Preferences/app.plist"))
        open(os.path.join(base, "Documents/stray"), "wb").close()
        self.assertEqual(b.verify(base), {"result": "not the same", "files": 5, "missing": 1, "extra": 1, "different": 1, "settings": "same"})
        with open(os.path.join(base, b.SETTINGS), "w") as f:
            f.write("{}")
        self.assertEqual(b.verify(base)["settings"], "not the same")
        time.sleep(1.05)                    # The next backup's name has the next second.
        fresh = x.take(Phone(Afc(tree())))  # Only its settings changed, and that alone is enough.
        fresh_base = os.path.join(self.where, fresh["name"])
        with open(os.path.join(fresh_base, b.SETTINGS), "w") as f:
            f.write("{}")
        self.assertEqual(b.verify(fresh_base)["result"], "not the same")

    def test_the_look_changes_nothing(self):
        afc = Afc(tree())
        seen = self.backup().look(Phone(afc))
        self.assertEqual((seen["files"], seen["not_copied"], seen["backups"], seen["unfinished_backups"]), (5, 0, 0, 0))
        self.assertEqual(seen["size"], sum(len(v) for v in afc.files.values()))
        self.assertLess(seen["data_only_size"], seen["size"])
        self.assertEqual(afc.writes, 0)
        for private in (HOST, "Notes", "1111"):
            self.assertNotIn(private, json.dumps(seen))

    def test_takes_setups_lock(self):
        self.backup()
        self.stops("already running", b.Backup, self.home)


if __name__ == "__main__":
    unittest.main()

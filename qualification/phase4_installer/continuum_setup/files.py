"""Files that are whole or not there, and one owner at a time."""

import base64
import json
import os
import stat
import time

from . import Stop

MAX = 1024 * 1024
APPLE_EPOCH = 978_307_200       # Swift counts seconds from 2001.


def to_swift(unix):
    return unix - APPLE_EPOCH


def from_swift(value):
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        raise ValueError("not a date")
    return value + APPLE_EPOCH


def b64(value):
    return base64.b64decode(value, validate=True)


def unique(pairs):
    """For JSON: a name that is there twice could be read in two ways."""
    out = {}
    for key, value in pairs:
        if key in out:
            raise ValueError("repeated name")
        out[key] = value
    return out


def loads(data):
    return json.loads(data, object_pairs_hook=unique)


def read(path, most=MAX):
    """The bytes of an ordinary file, or None only if there is none."""
    try:
        fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_BINARY", 0))
    except FileNotFoundError:
        return None
    with os.fdopen(fd, "rb") as f:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_size > most:
            raise OSError("not a usable file")
        data = f.read(most + 1)
    if len(data) != info.st_size:
        raise OSError("the file changed")
    return data


def write(path, data):
    """On disk before it returns."""
    temporary = path + "." + os.urandom(6).hex() + ".tmp"
    fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_BINARY", 0), 0o600)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        os.replace(temporary, path)
    except BaseException:
        try:
            os.remove(temporary)
        except OSError:
            pass
        raise
    if os.name == "posix":
        fd = os.open(os.path.dirname(path) or ".", os.O_RDONLY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)


def publish(path, data):
    """Like write, but only where nothing is, not even a broken link: a hard link from a finished temporary file fails if
    anything has the name. FileExistsError then, and nothing there is changed."""
    temporary = path + "." + os.urandom(6).hex() + ".tmp"
    fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_BINARY", 0), 0o600)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        os.link(temporary, path, follow_symlinks=False)
    finally:
        try:
            os.remove(temporary)
        except OSError:
            pass
    if os.name == "posix":
        fd = os.open(os.path.dirname(path) or ".", os.O_RDONLY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)


class Lock:
    """Held until `close`, or until the program ends."""

    def __init__(self, path):
        self.fd = os.open(path, os.O_RDWR | os.O_CREAT | getattr(os, "O_NOFOLLOW", 0), 0o600)
        try:
            if os.name == "nt":
                import msvcrt
                msvcrt.locking(self.fd, msvcrt.LK_NBLCK, 1)
            else:
                import fcntl
                fcntl.flock(self.fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            self.close()
            raise Stop("Continuum Setup is already running. Close the other window first.") from None

    def close(self):
        if self.fd is not None:
            os.close(self.fd)
            self.fd = None


def now():
    return time.time()

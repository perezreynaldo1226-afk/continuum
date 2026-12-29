"""Finds the phone: this one through its loopback VPN, or one on the same Wi-Fi as this computer."""

import os

from baristore import ashell, awake
from baristore.device import session
from baristore.pairing import flow, netinfo

from . import Stop, files, phone

LOOK = 4
OVER = "The time for pairing is over. Whether your iPhone took it is unknown. Don't pair again. Send this line."
PAIR = 5 * 60       # Seconds for all of it, also while a code is shown.


def record():
    found = flow.load_record()
    if found is None:
        raise Stop("This iPhone isn't paired yet. Run: continuum pair")
    return found


def is_paired():
    """Whether there is a pairing, also one that can't be read."""
    return os.path.lexists(flow.record_path())


class Limit:
    """What `flow.run` asks once a second. By the clock, so that time in which iOS paused a-Shell counts, too."""

    def __init__(self, seconds):
        self.start, self.seconds = files.now(), seconds

    def is_set(self):
        return not 0 <= files.now() - self.start < self.seconds


class Awake:
    """Silent audio, so that iOS doesn't pause a-Shell while the user is in Settings. Only in a-Shell, only for this pairing,
    and over before this ends, whatever happened inside."""

    def __enter__(self):
        self.release = awake.hold() if ashell.is_ashell() else None

    def __exit__(self, *_):
        if self.release:
            playing = awake._thread
            self.release()
            playing.join(10)
            if playing.is_alive():
                raise Stop("The silent audio didn't stop. Close a-Shell in the app switcher.")


def pair(say, version=None):
    """The user confirms it on the iPhone, in Settings, with a code shown here."""
    if version is not None and flow.by_file(version):
        raise Stop("iOS %s can't be paired without a computer. Make a pairing file on one once, and run: continuum pair FILE" % version)

    def event(kind, value):
        if kind == "waiting":
            say("On your iPhone open Settings, Privacy & Security, Developer Mode, and choose \"Pair with Continuum\".")
        elif kind == "code":
            say("Type this code on your iPhone: " + value[0])
        elif kind == "wrong":
            say("That code was wrong. %d tries left." % value)
        elif kind == "suspended":
            say("iOS paused a-Shell. Open it for a moment, then go on in Settings.")
    flow.DISPLAY_NAME = "Continuum"
    say("Stay on Wi-Fi. When Settings asks for a code, switch back here to read it. This stops by itself after %d minutes. Until then a-Shell plays "
        "silence, so that it isn't paused." % (PAIR // 60) if ashell.is_ashell() else "This stops by itself after %d minutes." % (PAIR // 60))
    limit = Limit(PAIR)
    try:
        with Awake():
            flow.run(event, limit)
    except flow.Failed as e:
        raise Stop(OVER if limit.is_set() else str(e)) from e


def pair_with_file(data):
    from baristore import state
    try:
        found = flow.read_file(data)
    except flow.NotAPairingFile as e:
        raise Stop(str(e)) from e
    state.write_private(flow.record_path(), found.to_xml())


def here(status, connect=phone.Phone):
    return connect(record(), session.endpoint(lambda percent: status("Looking for this iPhone", percent)), False)


def on_wifi(status, connect=phone.Phone):
    """The paired iPhone, wherever it answers. It has to prove that it is the one."""
    paired, wifi = record(), netinfo.discover()["wifi"]
    if not wifi:
        raise Stop("Connect this computer to the Wi-Fi your iPhone uses.")
    net = wifi["addr"].rsplit(".", 1)[0]
    asked = [wifi["broadcast"]] * bool(wifi["broadcast"]) + [a for a in ("%s.%d" % (net, n) for n in range(1, 255)) if netinfo.beside(wifi, a)]
    status("Looking for your iPhone")
    for host, port, _ in session.advertised(session.SERVICE, asked, LOOK, every=True):
        if netinfo.beside(wifi, host):
            try:
                return connect(paired, (host, port), True)
            except session.OpenError:
                continue
    raise Stop("Your iPhone wasn't found. Unlock it, and use the same Wi-Fi as this computer.")

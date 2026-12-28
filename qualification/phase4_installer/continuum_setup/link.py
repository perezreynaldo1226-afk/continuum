"""Finds the phone: this one through its loopback VPN, or one on the same Wi-Fi as this computer."""

from baristore.device import session
from baristore.pairing import flow, netinfo

from . import Stop, phone

LOOK = 4


def record():
    found = flow.load_record()
    if found is None:
        raise Stop("This iPhone isn't paired yet. Run: continuum pair")
    return found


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
    flow.DISPLAY_NAME = "Continuum"
    try:
        flow.run(event)
    except flow.Failed as e:
        raise Stop(str(e)) from e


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

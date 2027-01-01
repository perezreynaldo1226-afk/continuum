"""Installs Continuum for the first time, or repairs a copy that no longer opens.

It runs on the phone itself (in a-Shell), or on a computer on the same Wi-Fi.
Talking to Apple, to the phone and signing are BariStore's (../baristore.json).
What may happen, and in which order, is decided here, by the same rules as
phase4_bootstrap/BootstrapCoordinator.swift."""

# Off until the owner allows a test with a real account and a real phone.
LIVE = False
# Off until the owner allows the look of probe.py at a real phone. It opens nothing else.
PROBE = False
# Off until the owner allows the one installation of the test app in trial.py. It opens nothing else, and LIVE opens nothing of it.
TRIAL = False
# Off until the owner allows backup.py to read the installed Continuum's Documents into a copy on this device. It opens nothing else.
BACKUP = False
# Off until the owner allows update_trial.py: a separate test app, version A and then B over it. It opens nothing else.
UPDATE_TRIAL = False
# Off until the owner allows the trial's inventory alone: a sign-in that only reads. It opens no request that changes anything.
TRIAL_INVENTORY = False
# Off until the owner allows prerequisites.py's request to register this iPhone, agreed to alone. It opens nothing else.
PREREQUISITE_DEVICE = False
# Off until the owner allows prerequisites.py's one request for a certificate, agreed to alone. It opens nothing else.
PREREQUISITE_CERTIFICATE = False
# Off until the owner allows prerequisites.py's revocation of one certificate they choose, agreed to alone. It opens nothing else.
PREREQUISITE_REVOKE = False
# Off until the owner allows the owner's own anisette server (private_anisette.py), used alone. It opens nothing else: no sign-in.
PRIVATE_ANISETTE = False


class Stop(Exception):
    """Nothing more happens. The message is for the user."""


# What may let a new request go out. Each gate raises when none may: a sign-in cancelled or past its limit (signin.py). apple.Client
# asks them before each request, and every connection BariStore opens (anisette's too) before it is opened.
GATES = []


def admit():
    for gate in list(GATES):
        gate()


def check_live():
    if not LIVE:
        raise Stop("This is a test build. It can't sign in, sign apps or change a phone yet.")

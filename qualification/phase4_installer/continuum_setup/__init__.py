"""Installs Continuum for the first time, or repairs a copy that no longer opens.

It runs on the phone itself (in a-Shell), or on a computer on the same Wi-Fi.
Talking to Apple, to the phone and signing are BariStore's (../baristore.json).
What may happen, and in which order, is decided here, by the same rules as
phase4_bootstrap/BootstrapCoordinator.swift."""

# Off until the owner allows a test with a real account and a real phone.
LIVE = False
# On in this disposable branch only, which is never merged. It opens the look of probe.py, and nothing else.
PROBE = True


class Stop(Exception):
    """Nothing more happens. The message is for the user."""


def check_live():
    if not LIVE:
        raise Stop("This is a test build. It can't sign in, sign apps or change a phone yet.")

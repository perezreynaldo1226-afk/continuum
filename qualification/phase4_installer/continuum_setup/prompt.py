"""What the person types and sees while waiting: the password, signs of life, and limits that say what to do next.

Python's getpass is not used. In a-Shell its password prompt didn't respond, twice (owner, inventory, 2026-12-29), while the
Apple ID before it, read with input(), arrived. getpass reads /dev/tty whenever it can open it, not the input that input() reads;
that a-Shell's keyboard doesn't reach /dev/tty is the likely reason, not yet seen on the iPhone itself. So the password is read
from the same input as the Apple ID. Echo is switched off where the terminal allows it, and since a-Shell's screen may show
typing by itself, a test word is typed first: only if it stayed hidden is the password typed. Otherwise it is taken from the
clipboard, and the clipboard is emptied right after.

The password is never printed, logged, saved or put in an error message. Only Apple's sign-in gets it."""

import subprocess
import sys
import threading
import time
import _thread

from . import Stop

TICK = 5                # seconds without a word before a sign of life
SIGN_IN = 300           # seconds for the whole sign-in; each request is bounded by BariStore (60 s)
READING = 180           # seconds for a step that only reads
CHANGING = 180          # seconds after which a step that changes something gets advice; it is never cut off

NOTHING_TYPED = "No password was given. Nothing was sent to Apple."
NO_PASTE = ("The clipboard couldn't be read, or was empty. Nothing was sent to Apple. Copy the password, then run the same "
            "command again.")


def _quiet(stream):
    """Echo off on `stream`, if it is a terminal that allows it: (how to put it back) or None."""
    try:
        import termios
        fd = stream.fileno()
        if not stream.isatty():
            return None
        old = termios.tcgetattr(fd)
        new = list(old)
        new[3] &= ~termios.ECHO
        termios.tcsetattr(fd, termios.TCSADRAIN, new)
        back = list(old)
        return lambda: termios.tcsetattr(fd, termios.TCSADRAIN, back)
    except Exception:           # Not a terminal, no termios (a-Shell's input can be either): then not typed at all.
        return None


def _line(stream):
    """One line from `stream`, read here, on the program's own thread: the way the Apple ID reached the program in a-Shell. No
    limit: the person can take their time, and stops with control-C (a-Shell's ctrl key, then c), which sends nothing."""
    return stream.readline()


def _clipboard():
    """(the clipboard's text, whether it was emptied after). a-Shell has pbpaste and pbcopy (baristore/ashell.py); a Mac too."""
    try:
        text = subprocess.run(["pbpaste"], capture_output=True, timeout=10).stdout.decode("utf-8", "replace")
    except Exception:
        text = ""
    try:
        emptied = subprocess.run(["pbcopy"], input=b"", timeout=10).returncode == 0
    except Exception:
        emptied = False
    return text.rstrip("\r\n"), emptied


def secret(label, say, stream=None, hide=None, paste=None):
    """The password. Never shown, never kept here."""
    stream = stream or sys.stdin
    back = (hide or _quiet)(stream)
    if back is None:
        say("The letters of a password would show on this screen. So don't type it: copy it (in the Passwords app, for example),")
        say("then come back here, type the word paste and press return. It is read from the clipboard, which is emptied right after.")
        say("Or type stop.")
        typed = _ask(label.replace("Password", "Type paste"), stream)
        if typed.strip().lower() != "paste":
            raise Stop(NOTHING_TYPED)
        password, emptied = (paste or _clipboard)()
        say("Taken from the clipboard, which is empty again." if emptied else
            "Taken from the clipboard. It couldn't be emptied: copy something else over it now.")
        if not password:
            raise Stop(NO_PASTE)
        return password
    say("First a test, so that the password can't show: type the word hidden and press return.")
    try:
        sys.stdout.write("Test: ")
        sys.stdout.flush()
        tried = _line(stream)
    finally:
        back()
        sys.stdout.write("\n")
        sys.stdout.flush()
    if not tried:
        raise Stop(NOTHING_TYPED)
    if _ask("Did the letters of the test show on the screen? Type yes or no: ", stream).strip().lower() != "no":
        return secret(label, say, stream, lambda stream: None, paste)
    back = (hide or _quiet)(stream)
    if back is None:
        return secret(label, say, stream, lambda stream: None, paste)
    say("Now the password. Nothing shows while you type. Press return at the end.")
    try:
        sys.stdout.write(label)
        sys.stdout.flush()
        line = _line(stream)
    finally:
        back()
        sys.stdout.write("\n")
        sys.stdout.flush()
    password = line.rstrip("\r\n")
    if not password:
        raise Stop(NOTHING_TYPED)
    say("Got it.")
    return password


def _ask(label, stream):
    sys.stdout.write(label)
    sys.stdout.flush()
    line = _line(stream)
    if not line:
        raise Stop(NOTHING_TYPED)          # The end of the input: nothing more will come.
    return line


class Waiting:
    """Signs of life while something takes time, and a limit.

    `status` is what BariStore and Setup report through; whenever it says nothing for TICK seconds, this says the last text again
    with the time so far. With `cut`, at `limit` the program is stopped (only for steps that change nothing: signing in, reading);
    otherwise `advice` is said once and it goes on waiting, since cutting off a request that changes something makes its outcome
    unclear. While the person is asked something (`asking`), the clock stops."""

    def __init__(self, status, what, limit, cut, advice, clock=time.monotonic, tick=TICK, interrupt=_thread.interrupt_main):
        self.real, self.what, self.limit, self.cut, self.advice = status, what, limit, cut, advice
        self.clock, self.tick, self.interrupt = clock, tick, interrupt
        self.last_text, self.fired, self.advised, self.paused = what, False, False, 0
        self.lock, self.stop = threading.Lock(), threading.Event()

    def status(self, text, percent=None):
        with self.lock:
            self.last_text, self.quiet_since = text, self.clock()
        self.real(text, percent)

    def asking(self, f):
        """`f`, for something the person answers: the clock stands still meanwhile."""
        def asked(*a, **k):
            with self.lock:
                self.paused += 1
                if self.paused == 1:
                    self.paused_at = self.clock()
            try:
                return f(*a, **k)
            finally:
                with self.lock:
                    self.paused -= 1
                    if not self.paused:
                        now = self.clock()
                        self.started += now - self.paused_at
                        self.quiet_since = now
        return asked

    def beat(self):
        """One look at the clock: every second from the thread, and directly from the tests."""
        with self.lock:
            if self.paused:
                return
            now = self.clock()
            spent = now - self.started
            if spent >= self.limit:
                if self.cut:
                    if not self.fired:
                        self.fired = True
                        self.interrupt()
                    return
                if not self.advised:
                    self.advised = True
                    self.real(self.advice, None)
            if now - self.quiet_since >= self.tick:
                self.quiet_since = now
                self.real("%s … %d s" % (self.last_text, spent), None)

    def __enter__(self):
        self.started = self.quiet_since = self.clock()
        self.real(self.what, None)
        self.thread = threading.Thread(target=self._run, daemon=True)
        self.thread.start()
        return self

    def _run(self):
        while not self.stop.wait(1):
            try:
                self.beat()
            except Exception:       # A sign of life that can't be shown is no reason to stop.
                pass

    def __exit__(self, kind, error, trace):
        self.stop.set()
        if self.fired and kind is KeyboardInterrupt:
            raise Stop(self.advice) from None
        return False

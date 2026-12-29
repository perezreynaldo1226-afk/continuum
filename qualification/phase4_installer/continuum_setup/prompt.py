"""What the person types and sees while waiting: the password, signs of life, and limits that say what to do next.

Python's getpass is not used. In a-Shell its password prompt didn't respond, twice (owner, inventory, 2026-12-29), while the
Apple ID before it, read with input(), arrived. getpass reads /dev/tty whenever it can open it, not the input that input() reads;
that a-Shell's keyboard doesn't reach /dev/tty is the likely reason, not yet seen on the iPhone itself. So the password is read
from the same input as the Apple ID, on the program's own thread, with echo switched off.

The password is asked only once hidden typing is shown to work, right before it: echo is off and reads back as off, the test word
`hidden` arrives exactly as typed, and the person says it didn't show (a-Shell's screen may show typing by itself, which no
terminal setting reveals). Anything else, and the password isn't asked: nothing is sent. There is no other way in, the clipboard
included. `python3 -m continuum_setup.prompt` makes the same test alone, before anything signs in.

The password is never printed, counted, logged, saved or put into an error message. Only Apple's sign-in gets it."""

import sys
import threading
import time

from . import Stop

WORD = "hidden"
TICK = 5                # seconds without a word before a sign of life
SIGN_IN = 300           # seconds, after which signing in stops at its next step
READING = 180           # the same, for steps that only read
CHANGING = 180          # seconds after which a step that may change something gets advice; it is never stopped
REQUEST = 60            # the longest silence BariStore waits for before a request ends by itself (http.Client, tcp.read_exact)

NOT_ASKED = "The password wasn't asked, and nothing was sent to Apple."
CANT_HIDE = "Typing can't be hidden here. " + NOT_ASKED
SHOWED = "The test word showed on the screen, so the password would too. " + NOT_ASKED
NOT_THE_WORD = "The test word didn't arrive as typed, so the input can't be trusted. " + NOT_ASKED
NOT_ANSWERED = "No clear answer. " + NOT_ASKED
STOPPED_HERE = "Stopped before the password was sent. Nothing was sent to Apple."
ECHO_STUCK = ("Typing couldn't be switched back on. Close a-Shell in the app switcher and open it again. The password wasn't "
              "used: nothing was sent to Apple.")


def _quiet(stream):
    """Echo off on `stream`, and read back as off: (how to put it back), or None if that can't be had."""
    try:
        import termios
        if not stream.isatty():
            return None
        fd = stream.fileno()
        old = termios.tcgetattr(fd)
        new = list(old)
        new[3] &= ~termios.ECHO
        termios.tcsetattr(fd, termios.TCSADRAIN, new)
    except Exception:           # Not a terminal, or no termios: a-Shell's input may be either.
        return None
    back = list(old)

    def restore():
        termios.tcsetattr(fd, termios.TCSADRAIN, back)
        if back[3] & termios.ECHO and not termios.tcgetattr(fd)[3] & termios.ECHO:
            raise OSError("echo stays off")
    try:
        if termios.tcgetattr(fd)[3] & termios.ECHO:
            raise OSError("echo stays on")
    except Exception:
        try:
            restore()
        except Exception:
            pass
        return None
    return restore


def _hidden_line(stream, label, hide):
    """One line typed with echo off. Echo is put back afterwards; if it can't be, Stop, and the line is dropped."""
    back = hide(stream)
    if back is None:
        raise Stop(CANT_HIDE)
    line, error = None, None
    try:
        sys.stdout.write(label)
        sys.stdout.flush()
        line = stream.readline()
    except BaseException as e:
        error = e
    try:
        back()
    except Exception:
        line = None
        raise Stop(ECHO_STUCK) from None
    finally:
        sys.stdout.write("\n")
        sys.stdout.flush()
    if isinstance(error, KeyboardInterrupt):
        raise Stop(STOPPED_HERE) from None
    if error is not None:
        raise Stop(CANT_HIDE) from None
    return line


def _line(stream, label):
    sys.stdout.write(label)
    sys.stdout.flush()
    try:
        return stream.readline()
    except KeyboardInterrupt:
        raise Stop(STOPPED_HERE) from None


def hidden_typing_works(say, stream=None, hide=None):
    """The test, alone: True, or Stop with why not. Nothing is sent anywhere."""
    stream, hide = stream or sys.stdin, hide or _quiet
    say("A test, so that a password can't show: type the word %s and press return. It shouldn't show while you type." % WORD)
    typed = _hidden_line(stream, "Test: ", hide)
    if not typed:
        raise Stop(NOT_ANSWERED)
    if typed.rstrip("\r\n").strip() != WORD:
        raise Stop(NOT_THE_WORD)
    answer = _line(stream, "Did any letters show on the screen? Type yes or no: ")
    answer = answer.strip().lower() if answer else ""
    if answer == "yes":
        raise Stop(SHOWED)
    if answer != "no":
        raise Stop(NOT_ANSWERED)
    return True


def secret(label, say, stream=None, hide=None):
    """The password, typed hidden, right after the test showed that hiding works. Never shown, never kept here."""
    stream, hide = stream or sys.stdin, hide or _quiet
    hidden_typing_works(say, stream, hide)
    say("Now the password. Nothing shows while you type, not even dots. Press return at the end. To stop instead: ctrl, then c.")
    line = _hidden_line(stream, label, hide)
    password = line.rstrip("\r\n") if line else ""
    if not password:
        raise Stop("No password was given. Nothing was sent to Apple.")
    say("Got it.")
    return password


_ABSENT = object()


class Waiting:
    """Signs of life while something takes time, and a limit, kept by the program itself.

    `status` is what BariStore and Setup report through; whenever it says nothing for TICK seconds, this says the last text again
    with the time so far. The limit is kept where the work comes back to the program: at each status, and at each call given to
    `watch`. With `cut` (only for steps that change nothing on the developer account: signing in, reading), past the limit the
    next of these stops the work; a request already on its way isn't broken off, it ends by itself after at most REQUEST seconds
    of silence. Without `cut` (a step that may change something), `advice` is said once and nothing is stopped. While the person
    is asked something (`asking`), the clock stands still.

    Nothing comes from another thread into the work: the one thread here only prints, and has finished before the `with` ends."""

    def __init__(self, status, what, limit, cut, advice, clock=time.monotonic, tick=TICK, threaded=True):
        self.real, self.what, self.limit, self.cut, self.advice = status, what, limit, cut, advice
        self.clock, self.tick, self.threaded = clock, tick, threaded
        self.last_text, self.advised, self.paused, self.open = what, False, 0, False
        self.lock, self.stop, self.watched = threading.Lock(), threading.Event(), []

    def over(self):
        with self.lock:
            return self.open and not self.paused and self.clock() - self.started >= self.limit

    def check(self):
        """Where the work comes back to the program: past the limit, a cut step stops here."""
        if self.cut and self.over():
            raise Stop(self.advice)

    def status(self, text, percent=None):
        with self.lock:
            self.last_text, self.quiet_since = text, self.clock()
        self.real(text, percent)
        self.check()

    def watch(self, thing, *names):
        """Each of these calls keeps the limit first. Put back when the `with` ends."""
        for name in names:
            real = getattr(thing, name)
            self.watched.append((thing, name, thing.__dict__.get(name, _ABSENT)))

            def kept(*a, _real=real, **k):
                self.check()
                return _real(*a, **k)
            setattr(thing, name, kept)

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
        """One look at the clock: every second from the thread, and directly from the tests. It only ever prints."""
        with self.lock:
            if not self.open or self.paused:
                return
            now = self.clock()
            spent = now - self.started
            if spent >= self.limit and not self.advised:
                self.advised = True
                self.quiet_since = now
                self.real(self.advice if not self.cut else
                          "%s … %d s. It stops at its next step, at most %d s from now." % (self.last_text, spent, REQUEST), None)
            elif now - self.quiet_since >= self.tick:
                self.quiet_since = now
                self.real("%s … %d s" % (self.last_text, spent), None)

    def __enter__(self):
        self.started = self.quiet_since = self.clock()
        self.open = True
        self.real(self.what, None)
        if self.threaded:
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
        with self.lock:
            self.open = False       # From here on no beat says anything.
        self.stop.set()
        if self.threaded:
            self.thread.join()
        for thing, name, before in reversed(self.watched):
            if before is _ABSENT:
                delattr(thing, name)
            else:
                setattr(thing, name, before)
        self.watched = []
        return False


if __name__ == "__main__":
    # The test alone: no account, no phone, nothing sent.
    try:
        hidden_typing_works(lambda text: print(text, flush=True))
        print("Hidden typing works here. Nothing was sent anywhere.")
    except Stop as e:
        sys.exit(str(e).replace("The password wasn't asked, and nothing was sent to Apple.", "Nothing was sent anywhere."))

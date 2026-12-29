"""Signs of life while something takes time, and limits that say what to do next.

The password isn't typed in the terminal: a-Shell's can't hide typing (owner, the offline test of an earlier prompt.secret, on the
iPhone, 2026-12-29: "Typing can't be hidden here"). It is typed on a page instead (signin.py)."""

import threading
import time

from . import Stop

TICK = 5                # seconds without a word before a sign of life
SIGN_IN = 300           # seconds, after which signing in stops at its next step
READING = 180           # the same, for steps that only read
CHANGING = 180          # seconds after which a step that may change something gets advice; it is never stopped
# The limits are kept by the program itself, where the work comes back to it (Waiting): they are no strict deadline. A request
# already on its way first ends by itself, by its own timeouts (BariStore: 60 s of silence for most); a step of several requests,
# an answer that trickles in, or output that is held up can take longer.


_ABSENT = object()


class Waiting:
    """Signs of life while something takes time, and a limit, kept by the program itself.

    `status` is what BariStore and Setup report through; whenever it says nothing for TICK seconds, this says the last text again
    with the time so far. The limit is kept where the work comes back to the program: at each status, and at each call given to
    `watch`. With `cut` (only for steps that change nothing on the developer account: signing in, reading), past the limit the
    next of these stops the work; a request already on its way isn't broken off, but first ends by itself. So it is no strict
    deadline. Without `cut` (a step that may change something), `advice` is said once and nothing is stopped. While the person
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
                          "%s … %d s. It stops at its next step." % (self.last_text, spent), None)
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


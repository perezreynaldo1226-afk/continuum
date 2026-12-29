"""The password prompt, signs of life and limits (prompt.py), and how Setup and the trial use them. No account, no phone, no real
password: the typed words here are made up."""

import builtins
import contextlib
import io
import os
import pathlib
import pty
import select
import subprocess
import sys
import threading
import time
import unittest

from continuum_setup import Stop, __main__ as program, prompt

DUMMY = "not-a-real-password-7"


class Keys:
    """What the person types, one line at a time. None: the end of the input. An exception: raised there."""

    def __init__(self, *lines):
        self.lines = list(lines)

    def readline(self):
        line = self.lines.pop(0)
        if isinstance(line, BaseException):
            raise line
        return "" if line is None else line + "\n"


class Screen:
    def __init__(self, restore_fails=False):
        self.said, self.hidden, self.shown, self.restore_fails = [], 0, 0, restore_fails

    def say(self, text):
        self.said.append(text)

    def hide(self, stream):
        self.hidden += 1

        def back():
            self.shown += 1
            if self.restore_fails:
                raise OSError("stuck")
        return back


class Secret(unittest.TestCase):
    def ask(self, keys, screen, f=prompt.secret, **more):
        out = io.StringIO()
        try:
            with contextlib.redirect_stdout(out):
                return f("Password: ", screen.say, keys, **more) if f is prompt.secret else f(screen.say, keys, **more)
        finally:
            self.out = "\n".join(screen.said) + out.getvalue()

    def refused(self, keys, word, screen=None, **more):
        screen = screen or Screen()
        with self.assertRaisesRegex(Stop, word) as e:
            self.ask(keys, screen, hide=more.pop("hide", screen.hide), **more)
        self.assertNotIn(DUMMY, self.out + str(e.exception))
        self.assertEqual(screen.hidden, screen.shown)                   # Echo was put back every time it was taken.
        return keys, e.exception

    def test_typed_hidden_after_the_test(self):
        screen = Screen()
        self.assertEqual(self.ask(Keys("hidden", "no", DUMMY), screen, hide=screen.hide), DUMMY)
        self.assertEqual((screen.hidden, screen.shown), (2, 2))
        self.assertNotIn(DUMMY, self.out)
        self.assertNotIn(str(len(DUMMY)), self.out)
        self.assertIn("Got it.", self.out)

    def test_only_the_exact_test_word(self):
        for word in ("hiden", "Hidden!", "x", DUMMY, "hidden hidden"):
            keys, _ = self.refused(Keys(word, "no", DUMMY), "didn't arrive as typed")
            self.assertEqual(keys.lines, ["no", DUMMY])                 # The password was never read.

    def test_only_a_clear_no(self):
        for answer, word in (("yes", "showed on the screen"), ("", "No clear answer"), ("y", "No clear answer"), ("n", "No clear answer"),
                             (None, "No clear answer")):
            keys, e = self.refused(Keys("hidden", answer, DUMMY), word)
            self.assertEqual(keys.lines, [DUMMY])
            self.assertIn("nothing was sent to Apple", str(e))

    def test_no_terminal_no_password(self):
        keys, e = self.refused(Keys("hidden", "no", DUMMY), "can't be hidden", hide=lambda stream: None)
        self.assertEqual(len(keys.lines), 3)

    def test_echo_that_can_not_be_put_back(self):
        """After the test word: the password isn't asked. After the password: it is dropped."""
        keys, _ = self.refused(Keys("hidden", "no", DUMMY), "couldn't be switched back on", screen=Screen(restore_fails=True))
        self.assertEqual(keys.lines, ["no", DUMMY])
        screen, calls = Screen(), []

        def hide(stream):
            calls.append(1)
            back = screen.hide(stream)
            if len(calls) == 2:
                def failing():
                    back()
                    raise OSError("stuck")
                return failing
            return back
        self.refused(Keys("hidden", "no", DUMMY), "couldn't be switched back on.*wasn't used", screen=screen, hide=hide)

    def test_control_c_while_typing(self):
        for keys in (Keys(KeyboardInterrupt()), Keys("hidden", KeyboardInterrupt()), Keys("hidden", "no", KeyboardInterrupt())):
            self.refused(keys, "Stopped before the password was sent")

    def test_the_end_of_the_input(self):
        for keys in (Keys(None), Keys("hidden", "no", None), Keys("hidden", "no", "")):
            self.refused(keys, "Nothing was sent to Apple|nothing was sent to Apple")

    def test_the_test_alone(self):
        screen = Screen()
        self.assertTrue(self.ask(Keys("hidden", "no"), screen, f=prompt.hidden_typing_works, hide=screen.hide))
        with self.assertRaisesRegex(Stop, "showed"):
            self.ask(Keys("hidden", "yes"), screen, f=prompt.hidden_typing_works, hide=screen.hide)

    def test_a_pipe_is_no_terminal(self):
        r, w = os.pipe()
        with os.fdopen(r) as stream:
            self.assertIsNone(prompt._quiet(stream))
        os.close(w)


@unittest.skipUnless(sys.platform == "darwin" or sys.platform.startswith("linux"), "needs a pseudo-terminal")
class RealTerminal(unittest.TestCase):
    """prompt.secret in a pseudo-terminal, with made-up words: what reaches the screen."""

    def run_in_terminal(self, lines, code):
        pid, fd = pty.fork()
        if pid == 0:
            try:
                exec(code, {"prompt": prompt, "DUMMY": DUMMY})
            except BaseException as e:
                print("RAISED", type(e).__name__, str(e), flush=True)
            os._exit(0)
        out = b""

        def read(t):
            nonlocal out
            end = time.time() + t
            while time.time() < end:
                if select.select([fd], [], [], 0.05)[0]:
                    try:
                        out += os.read(fd, 4096)
                    except OSError:
                        return
        for line in lines:
            read(0.5)
            os.write(fd, line.encode() + b"\n")
        read(1.5)
        os.waitpid(pid, 0)
        os.close(fd)
        return out.decode(errors="replace")

    def test_hidden_on_a_real_terminal(self):
        text = self.run_in_terminal(["hidden", "no", DUMMY], "print('RESULT', prompt.secret('Password: ', print) == DUMMY, flush=True)")
        self.assertIn("RESULT True", text)
        self.assertNotIn(DUMMY, text)
        self.assertEqual(text.count("hidden"), text.count("the word hidden"))      # Only the instruction, never the typed word.

    def test_echo_back_on_afterwards(self):
        text = self.run_in_terminal(["hidden", "no", DUMMY, "visible-after"],
                                    "import termios\nprompt.secret('Password: ', print)\n"
                                    "print('ECHO', bool(termios.tcgetattr(0)[3] & termios.ECHO), flush=True)\ninput()")
        self.assertIn("ECHO True", text)
        self.assertIn("visible-after", text)


class Source(unittest.TestCase):
    def test_no_getpass_tty_or_clipboard(self):
        here = pathlib.Path(prompt.__file__).parent
        for f in here.glob("*.py"):
            text = f.read_text()
            body = text.split('"""', 2)[2] if f.name == "prompt.py" else text
            for word in ("getpass", "/dev/tty", "pbpaste", "pbcopy", "interrupt_main", "print(password", "log(password"):
                self.assertNotIn(word, body, f.name)

    def test_the_test_alone_as_a_command(self):
        r = subprocess.run([sys.executable, "-B", "-m", "continuum_setup.prompt"], input="hidden\nno\n", capture_output=True, text=True,
                           cwd=pathlib.Path(prompt.__file__).parents[1], timeout=30)
        self.assertEqual(r.returncode, 1)               # A pipe is no terminal: refused, and it says nothing was sent.
        self.assertIn("Nothing was sent anywhere", r.stderr)


class Clock:
    def __init__(self):
        self.now = 0.0

    def __call__(self):
        return self.now


class Waiting(unittest.TestCase):
    def waiting(self, cut, limit=60):
        self.said, self.clock = [], Clock()
        w = prompt.Waiting(lambda text, percent=None: self.said.append(text), "Signing in", limit, cut, "advice", clock=self.clock,
                           threaded=False)
        w.__enter__()
        self.said.clear()
        return w

    def test_signs_of_life_only_when_quiet(self):
        w = self.waiting(True)
        self.clock.now = 3
        w.beat()
        self.assertEqual(self.said, [])
        w.status("Signing in to Apple (attempt 2)")
        self.clock.now = 7
        w.beat()
        self.assertEqual(self.said, ["Signing in to Apple (attempt 2)"])
        self.clock.now = 8
        w.beat()
        self.assertEqual(self.said[-1], "Signing in to Apple (attempt 2) … 8 s")

    def test_stops_at_its_next_step(self):
        w = self.waiting(True)
        self.clock.now = 59
        w.status("Signing in to Apple")
        w.check()
        self.clock.now = 61
        w.beat()
        self.assertIn("It stops at its next step, at most 60 s from now", self.said[-1])
        with self.assertRaisesRegex(Stop, "advice"):
            w.status("Signing in to Apple (attempt 2)")
        w.__exit__(None, None, None)

    def test_a_watched_call_keeps_the_limit(self):
        w = self.waiting(True)

        class Thing:
            def call(self, x):
                return x * 2
        thing = Thing()
        w.watch(thing, "call")
        self.assertEqual(thing.call(2), 4)
        self.clock.now = 61
        with self.assertRaisesRegex(Stop, "advice"):
            thing.call(2)
        w.__exit__(None, None, None)
        self.assertEqual(thing.call(2), 4)                              # Put back.
        self.assertNotIn("call", thing.__dict__)

    def test_never_stopped_when_it_may_change_something(self):
        w = self.waiting(False)
        for t in (61, 70, 200):
            self.clock.now = t
            w.beat()
            w.status("Sending", 50)
            w.check()
        self.assertEqual(self.said.count("advice"), 1)

    def test_the_clock_stands_while_asked(self):
        w = self.waiting(True)

        def answer():
            self.clock.now = 500
            w.beat()
            w.check()
            return "123456"
        self.clock.now = 10
        self.assertEqual(w.asking(answer)(), "123456")
        self.clock.now = 505
        w.check()
        self.clock.now = 551
        with self.assertRaises(Stop):
            w.check()

    def test_nothing_after_the_end(self):
        """No sign of life and no stop once the step is over, whatever the clock says."""
        w = self.waiting(True)
        w.__exit__(None, None, None)
        self.clock.now = 1000
        w.beat()
        w.check()
        w.status("next step")
        self.assertEqual(self.said, ["next step"])

    def test_the_thread_has_ended_with_the_step(self):
        said = []
        gate = threading.Event()

        def slow(text, percent=None):
            said.append(text)
            if "…" in text:
                gate.wait(2)
        w = prompt.Waiting(slow, "Reading", 0.5, True, "advice", tick=0)
        with w:
            time.sleep(1.3)                 # A beat is printing, and waits.
            gate.set()
        self.assertFalse(w.thread.is_alive())
        count = len(said)
        time.sleep(1.5)
        self.assertEqual(len(said), count)
        self.assertNotIn("advice", said)


class SignIn(unittest.TestCase):
    def setUp(self):
        self.said, self.typed = [], ["someone@example.com"]
        for where, name, value in ((program, "say", self.said.append), (program, "status", lambda text, percent=None: self.said.append(text)),
                                   (program.prompt, "secret", lambda label, say: DUMMY), (builtins, "input", lambda text: self.typed.pop(0))):
            self.addCleanup(setattr, where, name, getattr(where, name))
            setattr(where, name, value)
        self.addCleanup(setattr, prompt, "SIGN_IN", prompt.SIGN_IN)

    def test_the_password_goes_to_the_sign_in_only(self):
        got = []

        def signer(email, password, ask, status):
            status("Signing in to Apple")
            got.append((email, password))
            return "account"
        self.assertEqual(program.sign_in(signer), "account")
        self.assertEqual(got, [("someone@example.com", DUMMY)])
        self.assertNotIn(DUMMY, "\n".join(self.said))

    def test_no_apple_id(self):
        self.typed = [""]
        with self.assertRaisesRegex(Stop, "No Apple ID"):
            program.sign_in(lambda *a: self.fail("signed in"))

    def test_a_slow_sign_in_stops_at_its_next_step(self):
        prompt.SIGN_IN = 0.3
        steps = []

        def slow(email, password, ask, status):
            for n in range(1, 6):
                status("Signing in to Apple (attempt %d)" % n)
                steps.append(n)
                time.sleep(0.2)
            return "account"
        with self.assertRaises(Stop) as e:
            program.sign_in(slow)
        self.assertEqual(steps, [1, 2])
        text = str(e.exception)
        for words in ("isn't known", "no certificate, App ID or device", "Don't sign in again"):
            self.assertIn(words, text)
        self.assertNotIn("run the same command again", text.lower())

    def test_control_c_while_signing_in(self):
        def cut(*a):
            raise KeyboardInterrupt
        with self.assertRaisesRegex(Stop, "stopped here.*isn't known.*Don't sign in again"):
            program.sign_in(cut)

    def test_a_code_from_apple_has_all_the_time_it_needs(self):
        prompt.SIGN_IN = 0.3
        self.typed.append("123456")

        def asks(email, password, ask, status):
            code = ask("Apple sent a code.", [])
            status("Signing in to Apple")
            return code
        real = program.ask_code
        self.addCleanup(setattr, program, "ask_code", real)
        program.ask_code = lambda message, ways: (time.sleep(0.8), real(message, ways))[1]
        self.assertEqual(program.sign_in(asks), "123456")


if __name__ == "__main__":
    unittest.main()

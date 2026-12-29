"""The password prompt, signs of life and limits (prompt.py), and how Setup and the trial use them. No account, no phone."""

import builtins
import contextlib
import io
import os
import pathlib
import sys
import threading
import time
import unittest

from continuum_setup import Stop, __main__ as program, prompt

SECRET = "correct horse battery staple"


class Keys:
    """What the person types, one line at a time."""

    def __init__(self, *lines):
        self.lines = list(lines)

    def readline(self):
        line = self.lines.pop(0)
        return "" if line is None else line + "\n"          # None: the end of the input.


class Screen:
    def __init__(self):
        self.said, self.hidden, self.shown = [], 0, 0

    def say(self, text):
        self.said.append(text)

    def hide(self, stream):
        self.hidden += 1

        def back():
            self.shown += 1
        return back

    def text(self, out):
        return "\n".join(self.said) + out


class Secret(unittest.TestCase):
    def ask(self, keys, screen, **more):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            try:
                got = prompt.secret("Password: ", screen.say, keys, **more)
            finally:
                self.out = screen.text(out.getvalue())
        return got

    def test_typed_hidden_after_a_hidden_test(self):
        screen = Screen()
        self.assertEqual(self.ask(Keys("hidden", "no", SECRET), screen, hide=screen.hide), SECRET)
        self.assertEqual((screen.hidden, screen.shown), (2, 2))         # Echo is back after each, also the test.
        self.assertNotIn(SECRET, self.out)
        self.assertNotIn(str(len(SECRET)), self.out)
        self.assertIn("Got it.", self.out)

    def test_a_test_word_that_showed_means_no_typing(self):
        screen = Screen()
        got = self.ask(Keys("hidden", "yes", "paste"), screen, hide=screen.hide, paste=lambda: (SECRET, True))
        self.assertEqual(got, SECRET)
        self.assertEqual(screen.hidden, 1)
        self.assertIn("would show on this screen", self.out)
        self.assertIn("which is empty again", self.out)
        self.assertNotIn(SECRET, self.out)

    def test_anything_but_no_counts_as_shown(self):
        screen = Screen()
        self.assertEqual(self.ask(Keys("hidden", "", "paste"), screen, hide=screen.hide, paste=lambda: (SECRET, True)), SECRET)

    def test_no_terminal_then_the_clipboard(self):
        screen = Screen()
        self.assertEqual(self.ask(Keys("paste"), screen, hide=lambda s: None, paste=lambda: (SECRET, True)), SECRET)
        self.assertNotIn(SECRET, self.out)

    def test_a_clipboard_that_stays(self):
        screen = Screen()
        self.ask(Keys("paste"), screen, hide=lambda s: None, paste=lambda: (SECRET, False))
        self.assertIn("couldn't be emptied", self.out)

    def test_stopped_or_empty(self):
        for keys, paste, word in ((Keys("stop"), lambda: (SECRET, True), "No password was given"),
                                  (Keys("paste"), lambda: ("", True), "clipboard couldn't be read"),
                                  (Keys("hidden", "no", ""), None, "No password was given")):
            screen = Screen()
            with self.assertRaisesRegex(Stop, word + ".*Nothing was sent to Apple|Nothing was sent to Apple.*") as e:
                self.ask(keys, screen, hide=screen.hide if paste is None else lambda s: None, paste=paste)
            self.assertIn(word, str(e.exception))

    def test_the_end_of_the_input(self):
        for keys in (Keys(None), Keys("hidden", None), Keys("hidden", "no", None)):
            screen = Screen()
            with self.assertRaisesRegex(Stop, "Nothing was sent to Apple"):
                self.ask(keys, screen, hide=screen.hide)
            self.assertEqual(screen.hidden, screen.shown)                # Echo is back.

    def test_echo_comes_back_after_control_c(self):
        screen = Screen()
        keys = Keys("hidden")

        def cut():
            raise KeyboardInterrupt
        keys.readline = cut
        with self.assertRaises(KeyboardInterrupt):
            self.ask(keys, screen, hide=screen.hide)
        self.assertEqual((screen.hidden, screen.shown), (1, 1))

    def test_real_echo_switch_on_a_pipe(self):
        r, w = os.pipe()
        with os.fdopen(r) as stream:
            self.assertIsNone(prompt._quiet(stream))                     # Not a terminal: never typed, taken from the clipboard.
        os.close(w)


class Source(unittest.TestCase):
    def test_no_getpass_and_no_tty(self):
        here = pathlib.Path(prompt.__file__).parent
        for f in here.glob("*.py"):
            text = f.read_text()
            body = text.split('"""', 2)[2] if f.name == "prompt.py" else text
            for word in ("getpass", "/dev/tty", "log(password", "print(password"):
                self.assertNotIn(word, body, f.name)


class Clock:
    def __init__(self):
        self.now = 0.0

    def __call__(self):
        return self.now


class Waiting(unittest.TestCase):
    def waiting(self, cut, limit=60):
        self.said, self.cuts, self.clock = [], [], Clock()
        w = prompt.Waiting(lambda text, percent=None: self.said.append(text), "Signing in", limit, cut, "advice", clock=self.clock,
                           interrupt=lambda: self.cuts.append(1))
        w.started = w.quiet_since = 0.0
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

    def test_cut_at_the_limit_when_it_only_reads(self):
        w = self.waiting(True)
        self.clock.now = 61
        w.beat()
        w.beat()
        self.assertEqual(self.cuts, [1])
        with self.assertRaisesRegex(Stop, "advice"):
            with w:
                raise KeyboardInterrupt
        self.assertTrue(w.stop.is_set())

    def test_never_cut_when_it_changes_something(self):
        w = self.waiting(False)
        for t in (61, 70, 200):
            self.clock.now = t
            w.beat()
        self.assertEqual((self.cuts, self.said.count("advice")), ([], 1))

    def test_the_clock_stands_while_asked(self):
        w = self.waiting(True)

        def answer():
            self.clock.now = 500
            w.beat()
            return "123456"
        self.clock.now = 10
        self.assertEqual(w.asking(answer)(), "123456")
        self.clock.now = 505
        w.beat()
        self.assertEqual(self.cuts, [])
        self.clock.now = 551
        w.beat()
        self.assertEqual(self.cuts, [1])

    def test_a_stop_of_the_persons_own_is_theirs(self):
        w = self.waiting(True)
        with self.assertRaises(KeyboardInterrupt):
            with w:
                raise KeyboardInterrupt


class SignIn(unittest.TestCase):
    def setUp(self):
        self.said, self.typed = [], ["someone@example.com"]
        for where, name, value in ((program, "say", self.said.append), (program, "status", lambda text, percent=None: self.said.append(text)),
                                   (program.prompt, "secret", lambda label, say: SECRET), (builtins, "input", lambda text: self.typed.pop(0))):
            self.addCleanup(setattr, where, name, getattr(where, name))
            setattr(where, name, value)

    def test_the_password_goes_to_the_sign_in_only(self):
        got = []

        def signer(email, password, ask, status):
            status("Signing in to Apple")
            got.append((email, password))
            return "account"
        self.assertEqual(program.sign_in(signer), "account")
        self.assertEqual(got, [("someone@example.com", SECRET)])
        self.assertNotIn(SECRET, "\n".join(self.said))
        self.assertIn("Signing in to Apple", self.said)

    def test_no_apple_id(self):
        self.typed = [""]
        with self.assertRaisesRegex(Stop, "No Apple ID"):
            program.sign_in(lambda *a: self.fail("signed in"))

    def test_a_sign_in_that_hangs_is_stopped(self):
        kept = prompt.SIGN_IN
        prompt.SIGN_IN = 1
        self.addCleanup(setattr, prompt, "SIGN_IN", kept)

        def hangs(email, password, ask, status):
            for _ in range(100):
                time.sleep(0.05)
            self.fail("not stopped")
        started = time.monotonic()
        with self.assertRaisesRegex(Stop, "Nothing was changed on your Apple account"):
            program.sign_in(hangs)
        self.assertLess(time.monotonic() - started, 4)

    def test_a_code_from_apple_has_all_the_time_it_needs(self):
        kept = prompt.SIGN_IN
        prompt.SIGN_IN = 1
        self.addCleanup(setattr, prompt, "SIGN_IN", kept)
        self.typed.append("123456")

        def asks(email, password, ask, status):
            return ask("Apple sent a code.", [])
        real = program.ask_code
        self.addCleanup(setattr, program, "ask_code", real)
        program.ask_code = lambda message, ways: (time.sleep(2.5), real(message, ways))[1]
        self.assertEqual(program.sign_in(asks), "123456")


if __name__ == "__main__":
    unittest.main()

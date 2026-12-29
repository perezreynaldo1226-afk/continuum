"""Signs of life and limits (prompt.py). No account, no phone."""

import threading
import time
import unittest

from continuum_setup import Stop, prompt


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
        self.assertIn("It stops at its next step.", self.said[-1])
        self.assertNotIn("at most", self.said[-1])                      # No strict bound is promised.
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



if __name__ == "__main__":
    unittest.main()

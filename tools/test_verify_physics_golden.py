#!/usr/bin/env python3
"""Regression tests for the 04_physics tolerant state gate."""

import contextlib
import io
import unittest

from verify_physics_golden import verify_state


class PhysicsStateTest(unittest.TestCase):
    def setUp(self):
        self.state = ("PHYS_STATE char=0 0 3.08 crates_y=0.4 1.2 2.0 "
                      "box_y=0.5 box_move2=28.0 plank_move2=3.0")

    def rejected(self, state):
        with contextlib.redirect_stdout(io.StringIO()), self.assertRaises(SystemExit):
            verify_state(state)

    def test_valid_and_small_variations(self):
        verify_state(self.state)
        verify_state(self.state.replace("0.4 1.2 2.0", "0.39 1.19 1.99"))

    def test_missing_duplicate_and_invalid(self):
        self.rejected("")
        self.rejected(self.state + "\n" + self.state)
        self.rejected(self.state.replace("box_y=0.5", "box_y=bad"))
        self.rejected(self.state.replace("box_y=0.5", "box_y=nan"))

    def test_each_body_and_character(self):
        for before, after in (("char=0 0 3.08", "char=0 0 5"),
                              ("0.4 1.2 2.0", "-1 1.2 2.0"),
                              ("0.4 1.2 2.0", "0.4 -1 2.0"),
                              ("0.4 1.2 2.0", "0.4 1.2 -1"),
                              ("box_y=0.5", "box_y=-1")):
            with self.subTest(after=after):
                self.rejected(self.state.replace(before, after))

    def test_stationary_or_escaped_bodies(self):
        for field, initial, boundary in (("box_move2", "28.0", "16.0"),
                                         ("plank_move2", "3.0", "0.25")):
            for value in ("0", boundary, "inf"):
                with self.subTest(field=field, value=value):
                    self.rejected(self.state.replace(f"{field}={initial}", f"{field}={value}"))

    def test_box_without_scripted_shove(self):
        self.rejected(self.state.replace("box_move2=28.0", "box_move2=12.86"))


if __name__ == "__main__":
    unittest.main()

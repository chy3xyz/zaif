#!/usr/bin/env python3
"""Unit tests for the zedit prototype (stdlib only, no model, no network)."""

import json
import os
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
ZEDIT = os.path.join(HERE, "zedit.py")


def run(*args):
    return subprocess.run([sys.executable, ZEDIT, *args], capture_output=True, text=True)


class ZeditTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="zedit-test-")
        self.path = os.path.join(self.dir, "f.txt")
        with open(self.path, "w") as f:
            f.write("alpha\nbeta\ngamma\nbeta\n")

    def read(self):
        with open(self.path) as f:
            return f.read()

    def payload(self, proc):
        return json.loads(proc.stdout.strip().splitlines()[-1])

    def test_replaces_one_occurrence(self):
        proc = run("replace", "--file", self.path, "--old", "gamma", "--new", "GAMMA")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(self.payload(proc)["replacements"], 1)
        self.assertEqual(self.read().count("GAMMA"), 1)

    def test_refuses_ambiguous_without_all(self):
        proc = run("replace", "--file", self.path, "--old", "beta", "--new", "x")
        self.assertEqual(proc.returncode, 1)
        self.assertEqual(self.payload(proc)["error"], "ambiguous")
        self.assertEqual(self.read().count("beta"), 2)

    def test_all_replaces_every_occurrence(self):
        proc = run("replace", "--file", self.path, "--old", "beta", "--new", "x", "--all")
        self.assertEqual(proc.returncode, 0)
        self.assertEqual(self.payload(proc)["replacements"], 2)
        self.assertNotIn("beta", self.read())

    def test_missing_text_is_reported(self):
        proc = run("replace", "--file", self.path, "--old", "nope", "--new", "x")
        self.assertEqual(proc.returncode, 1)
        self.assertEqual(self.payload(proc)["error"], "not-found")

    def test_expect_mismatch_is_reported(self):
        proc = run("replace", "--file", self.path, "--old", "beta", "--new", "x", "--expect", "1")
        self.assertEqual(proc.returncode, 1)
        self.assertEqual(self.payload(proc)["error"], "unexpected-count")

    def test_multiline_files(self):
        old = os.path.join(self.dir, "old.txt")
        new = os.path.join(self.dir, "new.txt")
        with open(old, "w") as f:
            f.write("alpha\nbeta\n")
        with open(new, "w") as f:
            f.write("ALPHA\nBETA\n")
        proc = run("replace", "--file", self.path, "--old-file", old, "--new-file", new)
        self.assertEqual(proc.returncode, 0, proc.stdout)
        self.assertTrue(self.read().startswith("ALPHA\nBETA\n"))

    def test_read_range(self):
        proc = run("read", "--file", self.path, "--start", "2", "--end", "3")
        self.assertEqual(proc.returncode, 0)
        self.assertIn("2\tbeta", proc.stdout)
        self.assertIn("3\tgamma", proc.stdout)


if __name__ == "__main__":
    unittest.main(verbosity=1)

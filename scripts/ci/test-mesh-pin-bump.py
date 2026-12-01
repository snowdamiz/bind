#!/usr/bin/env python3
"""Exercise the bump's gitlink-only invariant against actual Git objects."""
import importlib.util
import os
from pathlib import Path
import subprocess
import unittest

spec = importlib.util.spec_from_file_location("bump", Path(__file__).with_name("mesh-pin-bump.py"))
bump = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bump)


class BumpTests(unittest.TestCase):
    def setUp(self):
        self.base = bump.git("rev-parse", "HEAD")
        self.fake = "a" * 40 if bump.pin(self.base) != "a" * 40 else "b" * 40
        self.environ = {
            "GIT_AUTHOR_NAME": "Bind bump test",
            "GIT_AUTHOR_EMAIL": "test@example.invalid",
            "GIT_COMMITTER_NAME": "Bind bump test",
            "GIT_COMMITTER_EMAIL": "test@example.invalid",
        }

    def test_candidate_is_exact_gitlink_only_direct_child(self):
        from unittest.mock import patch
        before = bump.git("status", "--porcelain")
        with patch.dict(os.environ, self.environ):
            head = bump.candidate(self.base, self.fake)
        bump.validates(self.base, head, self.fake)
        self.assertEqual(bump.pin(head), self.fake)
        self.assertEqual(bump.git("status", "--porcelain"), before)
        self.assertEqual(bump.git("rev-parse", "HEAD"), self.base)
        with self.assertRaisesRegex(ValueError, "requested new Mesh pin"):
            bump.validates(self.base, head, "c" * 40)

    def test_non_pin_commit_is_rejected(self):
        tree = bump.git("rev-parse", f"{self.base}^{{tree}}")
        env = dict(os.environ, **self.environ)
        head = bump.git("commit-tree", tree, "-p", self.base, "-m", "not a bump", env=env)
        with self.assertRaisesRegex(ValueError, "modify only"):
            bump.validates(self.base, head, self.fake)

    def test_equal_or_invalid_sha_cannot_create_candidate(self):
        with self.assertRaisesRegex(ValueError, "already records"):
            bump.candidate(self.base, bump.pin(self.base))
        with self.assertRaisesRegex(ValueError, "Expected full"):
            bump.candidate(self.base, "main")


if __name__ == "__main__":
    unittest.main()

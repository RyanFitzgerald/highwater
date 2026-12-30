"""Small tests only. Does not run the full fixture."""
import os
from pathlib import Path
import unittest
from unittest.mock import patch

import fixture


class FixtureTests(unittest.TestCase):
    def setUp(self):
        self.fixture = fixture.Fixture(False)
        self.root = Path(self.fixture.root)

    def test_cleanup_keeps_unowned_file(self):
        self.fixture.make_dir(("project",))
        other = self.root / "project" / "unrelated"
        other.write_text("keep")
        try:
            with self.assertRaises(RuntimeError):
                self.fixture.clean()
            self.assertEqual(other.read_text(), "keep")
        finally:
            other.unlink()
            other.parent.rmdir()
            self.root.rmdir()

    def test_cleanup_keeps_replacement_and_rejects_symlink(self):
        self.fixture.create(("file",), self.fixture.fd)
        original = self.root / "file"
        other = self.root / "other"
        original.rename(other)
        original.symlink_to(other)
        try:
            with self.assertRaises(OSError):
                with self.fixture.log(("file",)):
                    self.fail("Opened a link")
            with self.assertRaises(RuntimeError):
                self.fixture.clean()
            self.assertTrue(original.is_symlink())
            self.assertTrue(other.is_file())
        finally:
            original.unlink()
            other.unlink()
            self.root.rmdir()

    def test_limits_precede_writes(self):
        try:
            with self.assertRaises(ValueError):
                self.fixture.check(self.fixture.limit + 1)
            with patch("fixture.os.fstatvfs") as info:
                info.return_value.f_bavail = 0
                info.return_value.f_frsize = 4096
                with self.assertRaises(ValueError):
                    self.fixture.create(("file",), self.fixture.fd, b"x")
            self.assertEqual(os.listdir(self.root), [])
            self.fixture.deadline = 0
            with self.assertRaises(TimeoutError):
                self.fixture.make_dir(("dir",))
        finally:
            self.fixture.clean()

    def test_small_index(self):
        try:
            args = type("Args", (), dict(mode="index", full=False, prepare=0, hold=0))
            fixture.run(self.fixture, args)
            self.assertEqual(self.fixture.created, 42)
            self.assertEqual(self.fixture.written, 32)
        finally:
            self.fixture.clean()
        self.assertFalse(self.root.exists())


if __name__ == "__main__":
    unittest.main()

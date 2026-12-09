import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "PaneDeskLocal/app"))
from grants import resolve_location, snapshot, supports_picker


class GrantTest(unittest.TestCase):
    def test_reorder_and_revocation(self):
        with tempfile.TemporaryDirectory() as directory:
            dirs = [str(Path(directory).resolve() / name) for name in ("A", "B")]
            for path in dirs:
                os.mkdir(path)
            location = {"root":dirs[1], "parts":[]}
            with snapshot(dirs[::-1]) as view:
                where = resolve_location(view, location)
                with view.directory(where) as (_, path):
                    self.assertEqual(path, dirs[1])
            with snapshot(dirs[:1]) as view:
                with self.assertRaises(ValueError):
                    resolve_location(view, location)

    def test_old_system(self):
        for version, expected in (("1.1.3100", False), ("1.2.0401", True), ("1.3.0", True)):
            with patch.dict(os.environ, {"TRIM_SYS_VERSION": version}):
                self.assertEqual(supports_picker(), expected)

import argparse
import contextlib
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "app"))
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from control import change


def options(operation, **changes):
    result = dict(operation=operation, run_id=None, fault="db_operation_exception",
                  target="local:app-a", percentage=20, delay_ms=0, seconds=120)
    result.update(changes)
    return argparse.Namespace(**result)


class LocalControlTests(unittest.TestCase):
    def test_overlap_stale_cleanup_and_setup_cannot_replace_active_run(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "active.json"
            change(path, options("init"))
            first = change(path, options("enable", run_id="first"))
            with self.assertRaises(ValueError):
                change(path, options("enable", run_id="second"))
            self.assertEqual(change(path, options("init")), first)
            with self.assertRaises(ValueError):
                change(path, options("disable", run_id="stale-owner"))
            self.assertEqual(json.loads(path.read_text()), first)
            disabled = change(path, options("disable", run_id="first"))
            self.assertFalse(disabled["enabled"])
            second = change(path, options("enable", run_id="second"))
            self.assertEqual(second["run_id"], "second")

    def test_invalid_enable_leaves_disabled_file_unchanged(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "active.json"
            initial = change(path, options("init"))
            with self.assertRaises(ValueError):
                change(path, options("enable", seconds=121))
            self.assertEqual(json.loads(path.read_text()), initial)


if __name__ == "__main__":
    unittest.main()

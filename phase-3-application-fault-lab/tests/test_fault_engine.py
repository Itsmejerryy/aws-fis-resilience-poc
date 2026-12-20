import contextlib
import io
import json
import sys
import tempfile
import time
import unittest
from datetime import datetime, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "app"))
from fault_config import ENVIRONMENT, Reader, selected, validate
from faults import processing_delay


def raw(now=1000, **changes):
    value = dict(schema_version=1, environment=ENVIRONMENT, version="v1", run_id="run1",
                 enabled=True, fault="db_operation_exception", target_task_arn="local:app-a",
                 request_percentage=20, delay_ms=0,
                 issued_at=datetime.fromtimestamp(now, timezone.utc).isoformat(),
                 expires_at=datetime.fromtimestamp(now + 120, timezone.utc).isoformat())
    value.update(changes)
    return value


class EngineTests(unittest.TestCase):
    def test_rejects_invalid_controls(self):
        for change in [dict(environment="original-kit"), dict(enabled="true"),
                       dict(schema_version=True), dict(request_percentage=True),
                       dict(request_percentage=101), dict(delay_ms=-1),
                       dict(target_task_arn="original-task"), dict(fault="arbitrary_code"),
                       dict(issued_at="1970-01-01T00:00:00"),
                       dict(expires_at="1970-01-01T00:20:01+00:00")]:
            with self.subTest(change=change), self.assertRaises(ValueError):
                validate(raw(**change), now=1000)
        with self.assertRaises(ValueError):
            validate(raw(now=1100), now=1000)
        with self.assertRaises(ValueError):
            validate(raw(), now=1120)

    def test_hash_selection_is_reproducible_and_bounded(self):
        control = validate(raw(), now=1000)
        decisions = [selected(control, str(i)) for i in range(1000)]
        self.assertEqual(decisions, [selected(control, str(i)) for i in range(1000)])
        self.assertTrue(120 < sum(decisions) < 280)
        all_requests = validate(raw(request_percentage=100), now=1000)
        self.assertTrue(all(selected(all_requests, str(i)) for i in range(100)))

    def test_freshness_expiry_invalid_and_disabled(self):
        with tempfile.TemporaryDirectory() as directory, contextlib.redirect_stdout(io.StringIO()):
            path = Path(directory) / "active.json"
            path.write_text(json.dumps(raw()))
            clock = [1000, 10]
            reader = Reader(path, "local:app-a", True, lambda: clock[0], lambda: clock[1])
            reader.poll()
            self.assertIsNotNone(reader.active())
            clock[1] += 5.01
            self.assertIsNone(reader.active())
            reader.poll()
            self.assertIsNotNone(reader.active())
            clock[0] = 1120
            self.assertIsNone(reader.active())
            clock[0] = 1000
            path.write_text("{")
            reader.poll()
            self.assertIsNone(reader.active())
            path.write_text(json.dumps(raw(enabled=False)))
            reader.poll()
            self.assertIsNone(reader.active())

    def test_monotonic_deadline_cannot_extend_after_wall_clock_rollback(self):
        with tempfile.TemporaryDirectory() as directory, contextlib.redirect_stdout(io.StringIO()):
            path = Path(directory) / "active.json"
            path.write_text(json.dumps(raw()))
            clock = [1000, 0]
            reader = Reader(path, "local:app-a", True, lambda: clock[0], lambda: clock[1])
            reader.poll()
            clock[:] = [1050, 50]
            reader.poll()
            # Still after issued_at, so validation succeeds; only the original
            # monotonic deadline prevents extending expiry after this rollback.
            clock[:] = [1001, 120]
            reader.poll()
            self.assertIsNone(reader.active())

    def test_missing_identity_and_disabled_switch(self):
        with tempfile.TemporaryDirectory() as directory, contextlib.redirect_stdout(io.StringIO()):
            path = Path(directory) / "active.json"
            path.write_text(json.dumps(raw()))
            for task, enabled in [("", True), ("original-task", True), ("local:app-a", False)]:
                reader = Reader(path, task, enabled, lambda: 1000)
                reader.poll()
                self.assertIsNone(reader.active())

    def test_delay_completes_or_interrupts_without_holding_dependency(self):
        control = validate(raw(fault="processing_delay", delay_ms=100), now=1000)
        class Active:
            def same_active(self, item):
                return True
        waited, interrupted = processing_delay(Active(), control)
        self.assertGreaterEqual(waited, 100)
        self.assertFalse(interrupted)
        class Disabled:
            def same_active(self, item):
                return False
        waited, interrupted = processing_delay(Disabled(), control)
        self.assertTrue(interrupted)
        self.assertLess(waited, 50)


if __name__ == "__main__":
    unittest.main()

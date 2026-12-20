import contextlib
import io
import os
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "app"))
os.environ.update(LAB_ENVIRONMENT="fis-app-lab-local", LAB_TASK_ID="local:app-a",
                  DB_HOST="db", REDIS_HOST="redis", DB_PASSWORD="test")
import app as module
from fault_config import validate
from test_fault_engine import raw


class HTTPTests(unittest.TestCase):
    def setUp(self):
        self.client = module.app.test_client()
        self.logs = io.StringIO()
        self.output = contextlib.redirect_stdout(self.logs)
        self.output.__enter__()

    def tearDown(self):
        self.output.__exit__(None, None, None)

    def test_simulated_exception_is_503_and_unselected_request_executes_sql(self):
        control = validate(raw(request_percentage=100), now=1000)
        with patch.object(module.reader, "active", return_value=control), \
             patch.object(module.reader, "same_active", return_value=True), \
             patch.object(module, "check_redis", return_value=("ok", 1)), \
             patch.object(module.psycopg2, "connect") as connect:
            failed = self.client.get("/status")
            self.assertEqual(failed.status_code, 503)
            connect.assert_not_called()
            with patch.object(module, "selected", return_value=False):
                success = self.client.get("/status")
            self.assertEqual(success.status_code, 200)
            connect.assert_called_once()
            connect.return_value.cursor.return_value.__enter__.return_value.execute.assert_called_with("SELECT 1")
            connect.return_value.close.assert_called_once()
            self.assertNotEqual(failed.headers["X-Request-ID"], success.headers["X-Request-ID"])
            self.assertIn('"db_origin":"simulated"', self.logs.getvalue())

    def test_health_does_not_consult_control_or_dependencies(self):
        with patch.object(module.reader, "active") as active, \
             patch.object(module, "check_db") as db, patch.object(module, "check_redis") as cache:
            response = self.client.get("/health")
            self.assertEqual(response.status_code, 200)
            active.assert_not_called()
            db.assert_not_called()
            cache.assert_not_called()

    def test_other_task_is_not_injected(self):
        control = validate(raw(target_task_arn="local:app-b", request_percentage=100), now=1000)
        with patch.object(module.reader, "active", return_value=control), \
             patch.object(module, "check_db", return_value=("ok", 1, "real", None)) as db, \
             patch.object(module, "check_redis", return_value=("ok", 1)):
            self.assertEqual(self.client.get("/status").status_code, 200)
            db.assert_called_once_with(False)


if __name__ == "__main__":
    unittest.main()

"""AWS-mode checks. Each case runs in a child interpreter because the mode is
fixed at import time from LAB_ENVIRONMENT (the local-mode tests share this process)."""
import json
import os
import subprocess
import sys
import textwrap
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
LAB_TASK = "arn:aws:ecs:ap-southeast-1:123456789012:task/fis-app-lab-cluster/" + "a" * 32
TSERIES_TASK = "arn:aws:ecs:ap-southeast-1:123456789012:task/fis-ecs-cluster/" + "b" * 32


def run_aws(code, **env):
    environment = dict(os.environ, LAB_ENVIRONMENT="fis-app-lab-aws", FAULT_LAB_ENABLED="true",
                       DB_HOST="127.0.0.1", REDIS_HOST="127.0.0.1", DB_PASSWORD="test-only",
                       PYTHONPATH=str(ROOT / "app"))
    environment.pop("ECS_CONTAINER_METADATA_URI_V4", None)
    environment.update(env)
    result = subprocess.run([sys.executable, "-c", textwrap.dedent(code)], env=environment,
                            capture_output=True, text=True, timeout=60)
    if result.returncode != 0:
        raise AssertionError(result.stderr)
    return json.loads(result.stdout.strip().splitlines()[-1])


class AwsModeTests(unittest.TestCase):
    def test_only_lab_cluster_tasks_are_valid_targets(self):
        out = run_aws(f"""
            import json, fault_config as f
            print(json.dumps([f.ENVIRONMENT, f.valid_task({LAB_TASK!r}),
                              f.valid_task({TSERIES_TASK!r}), f.valid_task("local:app-a")]))
        """)
        self.assertEqual(out, ["fis-app-lab-aws", True, False, False])

    def test_parameter_source_applies_and_read_errors_disable(self):
        out = run_aws(f"""
            import io, json, contextlib, time
            from datetime import datetime, timedelta, timezone
            import fault_config as f
            now = datetime.now(timezone.utc)
            control = dict(schema_version=1, environment="fis-app-lab-aws", version="v1",
                           run_id="r1", enabled=True, fault="db_operation_exception",
                           target_task_arn={LAB_TASK!r}, request_percentage=50, delay_ms=0,
                           issued_at=now.isoformat(), expires_at=(now + timedelta(seconds=60)).isoformat())
            state = dict(fail=False)
            def source():
                if state["fail"]:
                    raise TimeoutError("ssm unreachable")
                return json.dumps(control)
            with contextlib.redirect_stdout(io.StringIO()):
                reader = f.Reader(source, {LAB_TASK!r}, True)
                reader.poll(); applied = reader.active() is not None
                state["fail"] = True
                reader.poll(); after_error = reader.active() is not None
                control["target_task_arn"] = {TSERIES_TASK!r}; state["fail"] = False
                reader.poll(); tseries = reader.active() is not None
            print(json.dumps([applied, after_error, tseries]))
        """)
        self.assertEqual(out, [True, False, False])

    def test_dependency_guard_and_missing_task_identity(self):
        out = run_aws("""
            import io, json, contextlib, os
            import app
            from unittest.mock import patch
            ok = True
            try:
                app.validate_dependencies()
            except RuntimeError:
                ok = False
            os.environ["DB_HOST"] = "fis-ecs-db.example.rds.amazonaws.com"
            try:
                app.validate_dependencies(); rds = "allowed"
            except RuntimeError:
                rds = "refused"
            os.environ["DB_HOST"] = "127.0.0.1"
            logs = io.StringIO()
            with contextlib.redirect_stdout(logs), patch.object(app.reader, "start"):
                app.start_control()
            print(json.dumps([ok, rds, app.reader.task, "task_identity_error" in logs.getvalue(),
                              type(app.CONTROL_SOURCE).__name__]))
        """)
        self.assertEqual(out, [True, "refused", "", True, "ParameterSource"])

    def test_task_identity_from_metadata(self):
        out = run_aws(f"""
            import json, threading
            from http.server import BaseHTTPRequestHandler, HTTPServer
            class Handler(BaseHTTPRequestHandler):
                def do_GET(self):
                    body = json.dumps(dict(TaskARN={LAB_TASK!r})).encode()
                    self.send_response(200); self.end_headers(); self.wfile.write(body)
                def log_message(self, *args):
                    pass
            server = HTTPServer(("127.0.0.1", 0), Handler)
            threading.Thread(target=server.serve_forever, daemon=True).start()
            import os
            os.environ["ECS_CONTAINER_METADATA_URI_V4"] = "http://127.0.0.1:%d/v4" % server.server_port
            import app
            print(json.dumps(app.resolve_aws_task()))
        """)
        self.assertEqual(out, LAB_TASK)


if __name__ == "__main__":
    unittest.main()

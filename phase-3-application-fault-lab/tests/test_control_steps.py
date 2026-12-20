"""Tests for the SSM Automation step handlers, the probe and the rendered template."""
import contextlib
import io
import json
import re
import sys
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "infrastructure"))
sys.path.insert(0, str(ROOT / "scripts"))
sys.path.insert(0, str(ROOT / "app"))
import control_steps as steps
import probe

NOW = datetime(2026, 12, 14, 8, 0, tzinfo=timezone.utc)
TASKS = ["arn:aws:ecs:ap-southeast-1:123456789012:task/fis-app-lab-cluster/" + c * 32
         for c in ("b", "a")]


class FakeSsm:
    def __init__(self, value):
        self.value = json.dumps(value) if isinstance(value, dict) else value
        self.writes = []

    def get_parameter(self, Name):
        return {"Parameter": {"Value": self.value}}

    def put_parameter(self, Name, Value, Type, Overwrite):
        self.writes.append(json.loads(Value))
        self.value = Value


class FakeEcs:
    def __init__(self, tasks):
        self.tasks = tasks

    def list_tasks(self, cluster, desiredStatus):
        assert cluster == "fis-app-lab-cluster" and desiredStatus == "RUNNING"
        return {"taskArns": list(self.tasks)}


def events(**changes):
    value = dict(Cluster="fis-app-lab-cluster", ParameterName="/fis-app-lab/control/active-fault",
                 RunId="exec-1", Fault="db_operation_exception", Percentage="50",
                 DelayMs="0", DurationSeconds="90", TargetTaskArn="auto")
    value.update(changes)
    return value


OFF = dict(schema_version=1, environment="fis-app-lab-aws", version="initial",
           run_id="initial", enabled=False)


def quiet(function, *args, **kwargs):
    with contextlib.redirect_stdout(io.StringIO()):
        return function(*args, **kwargs)


class ControlStepTests(unittest.TestCase):
    def test_publish_targets_first_sorted_task_with_bounded_expiry(self):
        ssm = FakeSsm(OFF)
        result = quiet(steps.publish, events(), None, (ssm, FakeEcs(TASKS)), NOW)
        written = ssm.writes[-1]
        self.assertEqual(result["target_task_arn"], sorted(TASKS)[0])
        self.assertEqual(result["untargeted_tasks"], [sorted(TASKS)[1]])
        self.assertEqual(written["version"], "exec-1:on")
        self.assertEqual(written["request_percentage"], 50)
        expires = datetime.fromisoformat(written["expires_at"].replace("Z", "+00:00"))
        self.assertLessEqual((expires - NOW).total_seconds(), steps.MAX_DURATION)

    def test_published_control_passes_application_validation(self):
        import fault_config
        ssm = FakeSsm(OFF)
        quiet(steps.publish, events(Fault="processing_delay", DelayMs="500"), None,
              (ssm, FakeEcs(TASKS)), NOW)
        control = dict(ssm.writes[-1], environment=fault_config.ENVIRONMENT,
                       target_task_arn="local:app-a")  # this process runs in local mode
        parsed = fault_config.validate(control, now=NOW.timestamp())
        self.assertEqual((parsed.fault, parsed.delay_ms), ("processing_delay", 500))

    def test_publish_refuses_overlap_bad_target_and_one_task(self):
        active = dict(OFF, enabled=True, run_id="other",
                      expires_at=(NOW + timedelta(seconds=60)).isoformat())
        cases = [(FakeSsm(active), FakeEcs(TASKS), events()),
                 (FakeSsm(OFF), FakeEcs(TASKS), events(TargetTaskArn=TASKS[0][:-1] + "c")),
                 (FakeSsm(OFF), FakeEcs(TASKS[:1]), events()),
                 (FakeSsm(OFF), FakeEcs(TASKS), events(DurationSeconds="110")),
                 (FakeSsm(OFF), FakeEcs(TASKS), events(DelayMs="5"))]
        for ssm, ecs, payload in cases:
            with self.subTest(payload=payload), self.assertRaises((RuntimeError, ValueError)):
                quiet(steps.publish, payload, None, (ssm, ecs), NOW)
            self.assertEqual(ssm.writes, [])

    def test_publish_allows_expired_previous_run(self):
        expired = dict(OFF, enabled=True, run_id="old",
                       expires_at=(NOW - timedelta(seconds=1)).isoformat())
        ssm = FakeSsm(expired)
        quiet(steps.publish, events(), None, (ssm, FakeEcs(TASKS)), NOW)
        self.assertTrue(ssm.writes[-1]["enabled"])

    def test_disable_is_owner_aware(self):
        other = dict(OFF, enabled=True, run_id="other",
                     expires_at=(NOW + timedelta(seconds=60)).isoformat())
        ssm = FakeSsm(other)
        result = quiet(steps.disable, events(), None, (ssm, None), NOW)
        self.assertTrue(result["result"].startswith("skipped"))
        self.assertEqual(ssm.writes, [])
        mine = dict(other, run_id="exec-1")
        ssm = FakeSsm(mine)
        self.assertEqual(quiet(steps.disable, events(), None, (ssm, None), NOW)["result"], "disabled")
        self.assertEqual(ssm.writes[-1], dict(OFF, version="exec-1:off", run_id="exec-1"))
        ssm = FakeSsm("not json")
        quiet(steps.disable, events(), None, (ssm, None), NOW)
        self.assertFalse(ssm.writes[-1]["enabled"])

    def test_script_has_no_ssm_variable_syntax(self):
        self.assertNotIn("{{", (ROOT / "infrastructure" / "control_steps.py").read_text())


class ProbeTests(unittest.TestCase):
    def test_records_status_body_and_http_errors(self):
        import urllib.error

        class Response(io.BytesIO):
            code = 200
            headers = {"X-Request-ID": "rid"}

        body = json.dumps(dict(task="t", db="down", db_origin="simulated", injected=True)).encode()

        def failing(url, timeout):
            raise urllib.error.HTTPError(url, 503, "x", {"X-Request-ID": "rid"}, io.BytesIO(body))

        record = probe.probe_once(opener=failing)
        self.assertEqual((record["http_status"], record["db_origin"], record["injected"]),
                         (503, "simulated", True))
        record = probe.probe_once(opener=lambda url, timeout: Response(body))
        self.assertEqual(record["http_status"], 200)

        def refused(url, timeout):
            raise ConnectionRefusedError()

        self.assertEqual(probe.probe_once(opener=refused)["transport_error"],
                         "ConnectionRefusedError")


class TemplateTests(unittest.TestCase):
    """The rendered Automation document and the kit's FIS templates (kit/ssm, kit/fis-templates)."""

    def setUp(self):
        try:
            import yaml
        except ImportError:
            self.skipTest("PyYAML not installed")
        import render_console_document
        self.content = yaml.safe_load(render_console_document.render())

    def test_document_embeds_handlers_and_fis_parameters_are_valid(self):
        content = self.content
        stepmap = {s["name"]: s for s in content["mainSteps"]}
        self.assertEqual(list(stepmap), ["Publish", "Hold", "Disable"])
        for name, handler in (("Publish", "publish"), ("Disable", "disable")):
            script = stepmap[name]["inputs"]["Script"]
            self.assertEqual(stepmap[name]["inputs"]["Handler"], handler)
            compile(script, name, "exec")
            self.assertIn("def %s(" % handler, script)
        for step in ("Publish", "Hold"):
            self.assertEqual(stepmap[step]["onCancel"], "step:Disable")
            self.assertEqual(stepmap[step]["onFailure"], "step:Disable")
        declared = set(content["parameters"])
        templates = sorted(p for p in (ROOT / "kit" / "fis-templates").glob("*.json")
                           if not p.name.endswith(".filled.json"))
        self.assertEqual(len(templates), 1)
        for path in templates:
            action = next(iter(json.loads(path.read_text(encoding="utf-8"))["actions"].values()))
            raw = action["parameters"]["documentParameters"]
            params = json.loads(raw.replace("<ACCOUNT_ID>", "123456789012"))
            self.assertEqual(set(params) - declared, set())
            for name, value in params.items():
                pattern = content["parameters"][name].get("allowedPattern")
                if pattern:
                    self.assertRegex(value, pattern.replace("\\d", "[0-9]"))
                allowed = content["parameters"][name].get("allowedValues")
                if allowed:
                    self.assertIn(value, allowed)
            self.assertLessEqual(int(params["DurationSeconds"]),
                                 steps.MAX_DURATION - steps.EXPIRY_MARGIN)


if __name__ == "__main__":
    unittest.main()

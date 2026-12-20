"""The console kit (kit/) is self-consistent: every name and ARN one file relies on matches
the file that creates it, so the manual console build (CONSOLE-DEPLOY.md) fits together."""
import json
import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
KIT = ROOT / "kit"
sys.path.insert(0, str(ROOT / "scripts"))
import render_console_document

REGION = "ap-southeast-1"
ACCOUNT = "<ACCOUNT_ID>"
SWITCH = "/fis-app-lab/control/active-fault"
SWITCH_ARN = "arn:aws:ssm:%s:%s:parameter%s" % (REGION, ACCOUNT, SWITCH)
LOG_GROUP = "/fis-app-lab"
CLUSTER_ARN = "arn:aws:ecs:%s:%s:cluster/fis-app-lab-cluster" % (REGION, ACCOUNT)
DOCUMENT = "fis-app-lab-control"
ROLES = ("fis-app-lab-exec", "fis-app-lab-task", "fis-app-lab-automation", "fis-app-lab-fis")


def read_json(*parts):
    return json.loads(KIT.joinpath(*parts).read_text(encoding="utf-8"))


def role_arn(name):
    return "arn:aws:iam::%s:role/%s" % (ACCOUNT, name)


def inline_policies(role):
    # *.filled.json are local copies with real values (git-ignored); test the templates only.
    return sorted(p for p in (KIT / "iam" / role).glob("*-inline-*.json") if not p.name.endswith(".filled.json"))


def statements(role):
    return [s for path in inline_policies(role)
            for s in json.loads(path.read_text(encoding="utf-8"))["Statement"]]


def as_list(value):
    return value if isinstance(value, list) else [value]


def allows(role, action, resource):
    return any(action in as_list(s["Action"]) and resource in as_list(s["Resource"])
               for s in statements(role) if s["Effect"] == "Allow")


class ConsoleKitTests(unittest.TestCase):
    def test_placeholders_are_the_documented_ones(self):
        for path in KIT.rglob("*.json"):
            found = set(re.findall(r"<[A-Z_]+>", path.read_text(encoding="utf-8")))
            self.assertLessEqual(found, {"<ACCOUNT_ID>", "<DB_SECRET_ARN>", "<IMAGE_URI>"}, path.name)

    def test_automation_document_is_up_to_date(self):
        try:
            import yaml
        except ImportError:
            self.skipTest("PyYAML not installed")
        current = (KIT / "ssm" / "fis-app-lab-control.yaml").read_text(encoding="utf-8")
        self.assertEqual(current, render_console_document.render(),
                         "rerun: python scripts/render_console_document.py")
        document = yaml.safe_load(current)
        self.assertEqual([s["name"] for s in document["mainSteps"]], ["Publish", "Hold", "Disable"])
        self.assertIn(SWITCH, current)

    def test_role_files_are_paste_ready_policies(self):
        self.assertEqual(sorted(p.name for p in (KIT / "iam").iterdir() if p.is_dir()), sorted(ROLES))
        for name in ROLES:
            with self.subTest(role=name):
                trust = read_json("iam", name, "1-trust-policy.json")
                self.assertEqual(set(trust), {"Version", "Statement"})
                for statement in trust["Statement"]:
                    self.assertEqual(statement["Condition"]["StringEquals"]["aws:SourceAccount"], ACCOUNT)
                self.assertTrue(inline_policies(name))
                for path in inline_policies(name):
                    self.assertEqual(set(json.loads(path.read_text(encoding="utf-8"))), {"Version", "Statement"})

    def test_task_definition_fits_roles_switch_and_logs(self):
        task = read_json("task-definitions", "fis-app-lab.json")
        self.assertEqual(task["executionRoleArn"], role_arn("fis-app-lab-exec"))
        self.assertEqual(task["taskRoleArn"], role_arn("fis-app-lab-task"))
        containers = {c["name"]: c for c in task["containerDefinitions"]}
        self.assertEqual(set(containers), {"db", "redis", "app", "probe"})
        for name, container in containers.items():
            options = container["logConfiguration"]["options"]
            self.assertEqual(options["awslogs-group"], LOG_GROUP, name)
            self.assertEqual(options["awslogs-create-group"], "true", name)
            self.assertEqual(options["awslogs-region"], REGION, name)
            for secret in container.get("secrets", []):
                self.assertTrue(allows("fis-app-lab-exec", "secretsmanager:GetSecretValue", secret["valueFrom"]))
        self.assertTrue(allows("fis-app-lab-exec", "logs:CreateLogGroup",
                               "arn:aws:logs:%s:%s:log-group:%s:*" % (REGION, ACCOUNT, LOG_GROUP)))
        env = {e["name"]: e["value"] for e in containers["app"]["environment"]}
        self.assertEqual(env["FAULT_CONTROL_PARAMETER"], SWITCH)
        self.assertEqual(env["LAB_ENVIRONMENT"], "fis-app-lab-aws")

    def test_switch_permissions(self):
        self.assertTrue(allows("fis-app-lab-task", "ssm:GetParameter", SWITCH_ARN))
        self.assertFalse(allows("fis-app-lab-task", "ssm:PutParameter", SWITCH_ARN))
        self.assertTrue(allows("fis-app-lab-automation", "ssm:PutParameter", SWITCH_ARN))
        list_tasks = [s for s in statements("fis-app-lab-automation") if s["Action"] == "ecs:ListTasks"]
        self.assertEqual(list_tasks[0]["Condition"]["ArnEquals"]["ecs:cluster"], CLUSTER_ARN)

    def test_fis_templates_fit_roles_and_document(self):
        document_arn = "arn:aws:ssm:%s:%s:document/%s" % (REGION, ACCOUNT, DOCUMENT)
        self.assertTrue(allows("fis-app-lab-fis", "ssm:StartAutomationExecution",
                               "arn:aws:ssm:%s:%s:automation-definition/%s:*" % (REGION, ACCOUNT, DOCUMENT)))
        self.assertTrue(allows("fis-app-lab-fis", "iam:PassRole", role_arn("fis-app-lab-automation")))
        for path, name in (("a01-status-endpoint.json", "fis-app-lab-A01"),):
            with self.subTest(template=path):
                template = read_json("fis-templates", path)
                self.assertEqual(template["roleArn"], role_arn("fis-app-lab-fis"))
                self.assertEqual(template["tags"], {"Name": name, "Project": "fis-app-lab"})
                self.assertEqual(template["targets"], {})
                self.assertNotIn("logConfiguration", template)  # no FIS log group to create by hand
                (action,) = template["actions"].values()
                self.assertEqual(action["actionId"], "aws:ssm:start-automation-execution")
                self.assertEqual(action["parameters"]["documentArn"], document_arn)
                params = json.loads(action["parameters"]["documentParameters"])
                self.assertEqual(params["AutomationAssumeRole"], role_arn("fis-app-lab-automation"))


if __name__ == "__main__":
    unittest.main()

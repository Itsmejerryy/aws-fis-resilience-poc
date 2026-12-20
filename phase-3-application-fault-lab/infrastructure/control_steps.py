"""SSM Automation step handlers for the fis-app-lab-control document.

scripts/render_console_document.py embeds this whole file into the Publish and Disable steps
of infrastructure/control-document.yaml (output: kit/ssm/fis-app-lab-control.yaml); each step selects its handler. Keep it free of
double curly braces: SSM Automation would treat them as variables.

Publish: pick a target lab task, refuse if another unexpired run owns the switch,
         write a bounded fault (expiry <= 120 s) to Parameter Store.
Disable: write the switch off, unless a different run owns it and is still active.
"""
import json
from datetime import datetime, timedelta, timezone

ENVIRONMENT = "fis-app-lab-aws"
MAX_DURATION = 120     # must match the application's MAX_DURATION
EXPIRY_MARGIN = 15     # the app-side expiry outlives the Hold step by this much


def _clients():
    import boto3
    return boto3.client("ssm"), boto3.client("ecs")


def _iso(moment):
    return moment.isoformat().replace("+00:00", "Z")


def _read(ssm, name):
    try:
        return json.loads(ssm.get_parameter(Name=name)["Parameter"]["Value"])
    except ValueError:
        return None


def _owned_by_other_active_run(current, run_id, now):
    if not isinstance(current, dict) or current.get("enabled") is not True:
        return False
    if current.get("run_id") == run_id:
        return False
    try:
        expires = datetime.fromisoformat(str(current.get("expires_at")).replace("Z", "+00:00"))
    except ValueError:
        return True  # enabled but unreadable: refuse; clear with scripts/Disable-Fault.ps1
    return expires > now


def publish(events, context, clients=None, now=None):
    ssm, ecs = clients or _clients()
    now = now or datetime.now(timezone.utc)
    name, run_id = events["ParameterName"], events["RunId"]
    fault = events["Fault"]
    percentage, delay = int(events["Percentage"]), int(events["DelayMs"])
    duration = int(events["DurationSeconds"])
    if fault not in ("db_operation_exception", "processing_delay"):
        raise ValueError("unsupported fault " + fault)
    if not 1 <= percentage <= 100:
        raise ValueError("percentage must be 1-100")
    if fault == "db_operation_exception" and delay != 0:
        raise ValueError("db_operation_exception takes DelayMs 0")
    if fault == "processing_delay" and not 1 <= delay <= 2000:
        raise ValueError("processing_delay needs DelayMs 1-2000")
    if not 10 <= duration <= MAX_DURATION - EXPIRY_MARGIN:
        raise ValueError("DurationSeconds must be 10-%d" % (MAX_DURATION - EXPIRY_MARGIN))

    tasks = sorted(ecs.list_tasks(cluster=events["Cluster"],
                                  desiredStatus="RUNNING")["taskArns"])
    if len(tasks) < 2:
        raise RuntimeError("need 2 running lab tasks (one target, one control); found %d"
                           % len(tasks))
    target = events["TargetTaskArn"]
    if target == "auto":
        target = tasks[0]
    elif target not in tasks:
        raise RuntimeError("target is not a running lab task: " + target)

    current = _read(ssm, name)
    if _owned_by_other_active_run(current, run_id, now):
        raise RuntimeError("refused: run %s still owns the fault switch until %s"
                           % (current.get("run_id"), current.get("expires_at")))

    control = dict(schema_version=1, environment=ENVIRONMENT, version=run_id + ":on",
                   run_id=run_id, enabled=True, fault=fault, target_task_arn=target,
                   request_percentage=percentage, delay_ms=delay, issued_at=_iso(now),
                   expires_at=_iso(now + timedelta(seconds=duration + EXPIRY_MARGIN)))
    ssm.put_parameter(Name=name, Value=json.dumps(control), Type="String", Overwrite=True)
    print(json.dumps(dict(step="publish", control=control)))
    return dict(target_task_arn=target, expires_at=control["expires_at"],
                untargeted_tasks=[task for task in tasks if task != target])


def disable(events, context, clients=None, now=None):
    ssm, _ = clients or _clients()
    now = now or datetime.now(timezone.utc)
    name, run_id = events["ParameterName"], events["RunId"]
    current = _read(ssm, name)
    if _owned_by_other_active_run(current, run_id, now):
        print(json.dumps(dict(step="disable", result="skipped", owner=current.get("run_id"))))
        return dict(result="skipped: switch owned by run " + str(current.get("run_id")))
    control = dict(schema_version=1, environment=ENVIRONMENT, version=run_id + ":off",
                   run_id=run_id, enabled=False)
    ssm.put_parameter(Name=name, Value=json.dumps(control), Type="String", Overwrite=True)
    print(json.dumps(dict(step="disable", control=control)))
    return dict(result="disabled")

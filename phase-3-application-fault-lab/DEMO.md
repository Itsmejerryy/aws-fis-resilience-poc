# Demo runbook: code-level fault injection with AWS FIS

The minimal AWS POC from [IMPLEMENTATION-PLAN.md](IMPLEMENTATION-PLAN.md). AWS FIS starts an SSM Automation, which turns on a fault switch in Parameter Store. A hook inside the application code then fails or delays a share of requests on **one** ECS task. The other task is the control. All lab resources are named and tagged `fis-app-lab`; nothing touches the T-series `fis-ecs` resources.

```text
FIS experiment ─► SSM Automation (fis-app-lab-control) ─► Parameter Store /fis-app-lab/control/active-fault
                    Publish → Hold → Disable                       │ each worker checks every 2 s
                    (stop/fail → Disable)                          ▼
                                     task A (target): hook fails every /status call for 30 s
                                     task B (control): unaffected
```

Run every command from **local PowerShell** in `application-fault-lab`. Region defaults to `ap-southeast-1`; add `-Region <name>` to every script to change it.

## 0. Prerequisites (once)

| Check | Command | Expected |
|---|---|---|
| AWS credentials for the intended account | `aws sts get-caller-identity --region ap-southeast-1` | The account you mean to use |
| Docker Desktop running (Linux containers) | `docker info --format '{{.ServerVersion}}'` | A version number |
| First POC VPC and NAT gateway | VPC console (CONSOLE-DEPLOY.md step 4) | NAT gateway **Available** |

Cost: about $0.06 per hour for the two tasks plus about $0.20–0.50 per FIS run. The first POC's NAT gateway adds about $0.06 per hour plus data while it exists. Tear down the same day.

## 1. Set up (day before the demo, about 1–2 hours by hand)

Build the lab manually in the AWS console with [CONSOLE-DEPLOY.md](CONSOLE-DEPLOY.md), Parts A to C (steps 1–14), using the files in [kit/](kit/). Only the image push (step 7) runs in local PowerShell.
**Expected:** 2 running tasks in `fis-app-lab-cluster` that pass the step 11 baseline check; the Automation test in step 13 succeeds; template `fis-app-lab-A01` exists.
**If not:** use the **If not** notes under the failing step.

## 2. Dry run (day before; repeat the demo once end to end)

Do sections 3 to 5 once, then check that `Collect-Evidence.ps1` shows the expected split. Delete nothing; the same resources are used for the demo.

## 3. Demo: baseline (A00, about 1 minute)

Window 1, keep it visible on screen the whole demo:

```powershell
& .\scripts\Watch-Lab.ps1
```

**Show:** `### FAULT SWITCH OFF`, then green `200 ok` lines from two different tasks, both `[control]`.
**Say:** "Two copies of the same app on ECS. Each one is probed every second. The fault switch is off."

## 4. Demo: A01, simulated DB exception in code on /status (about 1.5 minutes)

Window 2:

```powershell
& .\scripts\Run-Experiment.ps1 -Experiment A01
```

**Show in window 1:**
- `### FAULT SWITCH ON | DB-operation exception on 100% of requests | target task ...xxxxxx`, within a few seconds of the experiment starting.
- The `[TARGET]` task: red `503 simulated DB exception (code-level fault)` on every line. ECS still shows the task **Healthy**, because `/health` has no hook.
- The `[control]` task: green throughout.
- After about 30 s: `### FAULT SWITCH OFF`, and both tasks return to all green.

**Say:** "FIS has no built-in action that breaks a line of code. So FIS starts an Automation, the Automation flips a switch, and a hook inside the app raises the database error on the /status endpoint of one task only. /health on the same task keeps working. When the experiment ends, the switch turns off. Nothing is restarted."

Window 2 ends with `Final: completed` and `Fault switch now: enabled=False`.

## 5. Evidence (after each run, wait about 2 minutes of green first)

```powershell
& .\scripts\Collect-Evidence.ps1 -ExperimentId <ID printed by Run-Experiment>
```

Saves the FIS record, Automation step history, switch history, app and probe logs, and `summary.txt` to `evidence\a01\<id>\`.
**Expected A01 summary:** in `2-during`, the target has `503-simulated`; the control has only `200`. In `3-after`, both have only `200`. Any `503-REAL` or `transport-error` must be investigated, not presented as a result.

## 6. Tear down (same day)

Delete the resources in the console, in the order in [CONSOLE-DEPLOY.md](CONSOLE-DEPLOY.md) Part E.

Local `evidence\` is kept.

## If something goes wrong during the demo

| Symptom | Action |
|---|---|
| Fault looks stuck on | `& .\scripts\Disable-Fault.ps1` (workers pick it up within 2 s) |
| FIS experiment needs stopping | `aws fis stop-experiment --id <id> --region ap-southeast-1` |
| Experiment `failed` with "refused: run ... still owns the fault switch" | Expected if a previous run is still active (overlap check). Wait until its expiry or run `Disable-Fault.ps1`, then rerun. |
| Watch window shows nothing | Logs arrive with a few seconds of delay; check that the 2 tasks are running in ECS > `fis-app-lab-cluster` |
| Experiment `failed` immediately | FIS console > the experiment > action error; then Systems Manager > Automation > the latest `fis-app-lab-control` execution > failed step output |

## What this demo does and does not show

- It shows that FIS can trigger, bound and stop a fault inside application code, on one selected task, for a chosen share of requests.
- The simulated DB exception does not contact the database on selected requests, and the delay is not network latency.
- Each probe calls its own task over localhost, so the demo does not show load-balancer traffic distribution.
- The overlap check is read-then-write, not an atomic lock; that is fine for one operator running one experiment at a time.

# FIS-APP-LAB Console Kit

Plug-and-play files for building the code-level fault-injection lab from the AWS console. It follows the first POC's kit (`..\..\kit\`): the same file formats, placeholders and build order. Every file maps to a step in [CONSOLE-DEPLOY.md](../CONSOLE-DEPLOY.md), which is this lab's runbook. Region: `ap-southeast-1`.

The infrastructure is smaller than the first POC: there is no RDS, NAT, ALB or Cloud Map. Postgres and Redis run as sidecars in each task, the tasks run in the first POC's VPC (private subnets, through its NAT gateway), and a probe sidecar replaces the ALB request loop. The only change to a `fis-ecs` resource is one inbound rule on `fis-ecs-endpoints`, if that endpoint still exists; it's removed at teardown.

## Contents

| Path | Runbook step | What to do with it |
|------|--------------|--------------------|
| `../app/` (`app.py`, `fault_config.py`, `Dockerfile`, `requirements.txt`) | 7 | The Flask app with the fault hook, plus the probe. Build from the `application-fault-lab` folder and push as `fis-app-lab` to ECR. |
| `iam/<role>/` (4 role folders) | 6 | IAM > Roles > Create role > **Custom trust policy**. `1-trust-policy.json` is the trust policy; each `N-inline-<name>.json` is one inline policy named `<name>`. Paste each file whole. See [iam/README.md](iam/README.md). |
| `task-definitions/fis-app-lab.json` | 9 | ECS > Task definitions > **Create new task definition with JSON**. Containers: `db`, `redis`, `app` and `probe`. |
| `ssm/fis-app-lab-control.yaml` | 12 | Systems Manager > Documents > Create > **Automation** (YAML). Paste it unchanged; it has no placeholders. |
| `fis-templates/a01-status-endpoint.json` | 14 | The one experiment. CLI: `aws fis create-experiment-template --cli-input-json file://fis-templates/a01-status-endpoint.filled.json`, or enter the same values in the FIS console wizard. |
| `scripts/create-templates.ps1` | 14 | Creates the FIS template, after the placeholders are filled. |
| `scripts/status-loop.ps1` | Part D | The request loop. It follows the probe log lines (`aws logs tail`) and appends them to a file. |

## Step 0: fill in the placeholders

Search and replace across `iam/`, `task-definitions/` and `fis-templates/`:

| Placeholder | Where it comes from |
|-------------|--------------------|
| `<ACCOUNT_ID>` | Your 12-digit AWS account ID |
| `<DB_SECRET_ARN>` | Secrets Manager console > `fis-app-lab/db-password` > Secret ARN (runbook step 3) |
| `<IMAGE_URI>` | `<ACCOUNT_ID>.dkr.ecr.ap-southeast-1.amazonaws.com/fis-app-lab@sha256:<digest>` (runbook step 7) |

Tip: `Get-ChildItem -Recurse -Include *.json | ForEach-Object { (Get-Content $_.FullName -Raw) -replace '<ACCOUNT_ID>','123456789012' | Set-Content $_.FullName -Encoding utf8 -NoNewline }`. Run one `-replace` per placeholder.

Filling the placeholders in place makes `tests\test_console_files.py` fail. Restore the files before committing or rerunning the tests.

## Build order (maps to CONSOLE-DEPLOY.md steps 1–19)

1. **Log groups** (step 1): none to create. ECS creates `/fis-app-lab` automatically, as in the first POC (`awslogs-create-group` plus the `logs:CreateLogGroup` statement in the `fis-app-lab-exec-secret-and-logs` policy). FIS log delivery is off, so no FIS log group is needed.
2. **Fault switch** (step 2): Parameter Store `/fis-app-lab/control/active-fault`, set to the disabled JSON.
3. **DB password secret** (step 3): `fis-app-lab/db-password`, plaintext. Note its ARN, then do Step 0.
4. **Network and security group** (steps 4–5): reuse the first POC's VPC and private subnets, and check its NAT gateway is **Available**. Create `fis-app-lab-tasks` with no inbound rules and outbound 443 only. If the Secrets Manager endpoint exists, allow `fis-app-lab-tasks` into `fis-ecs-endpoints` on 443.
5. **IAM roles** (step 6), using the folders in `iam/`. Create in this order: `fis-app-lab-automation` (referenced by ARN in the FIS role), then `fis-app-lab-exec`, `fis-app-lab-task` and `fis-app-lab-fis`.
6. **Image** (step 7): `aws ecr get-login-password ... | docker login ...`, then build, tag and push `fis-app-lab` (`linux/amd64`). Note the digest and fill in `<IMAGE_URI>`.
7. **Cluster** (step 8): `fis-app-lab-cluster`, Fargate.
8. **Task definition** (step 9): paste the JSON.
9. **Service** (step 10): `fis-app-lab-service`, desired 2, the first POC's private subnets, public IP off, no load balancer. Then set the auto-created `/fis-app-lab` log group's retention to 1 week and tag it.
10. **Baseline check** (step 11). Do not skip it. Check:
    - 2 running tasks, with `db`, `redis` and `app` healthy
    - probe lines show `http_status` 200 and `db_origin` `real`
    - each app stream shows `worker_ready` and `config_disabled`, and no `task_identity_error`
11. **SSM document** (step 12): paste `ssm/fis-app-lab-control.yaml`, then run it once without FIS (step 13).
12. **FIS template** (step 14): run `scripts/create-templates.ps1` (or the CloudShell command in step 14), or create it in the console.
13. **Run the test** (steps 15–16): A00 baseline, then A01:
    - Start the status loop and wait 60 s for a baseline.
    - Start the experiment.
    - Keep the loop running 2 more minutes after the experiment ends.
    - Check everything is back to baseline.
14. **Evidence** (step 17), then **cleanup** (Part E).

## Verification notes

- There is no CloudFormation: this kit plus [CONSOLE-DEPLOY.md](../CONSOLE-DEPLOY.md) is the only build method. `..\tests\test_console_files.py` checks that the files agree with each other: role names and ARNs, the switch path, the log group, the cluster and the document name.
- `ssm/fis-app-lab-control.yaml` is generated by `..\scripts\render_console_document.py` from `..\infrastructure\control-document.yaml` and `..\infrastructure\control_steps.py`. Don't edit it by hand.
- There are no stop conditions. The first POC used the `fis-ecs-app-down` ALB alarm, but this lab has no ALB. The fault stays bounded in three ways:
  - the 90 s hold
  - the switch's own `expires_at`, at most 120 s
  - the Automation's cancel path, which disables the switch when the experiment is stopped
- If a run is interrupted, the switch expires on its own. To turn it off sooner, use the quick reference in CONSOLE-DEPLOY.md, or run `..\scripts\Disable-Fault.ps1`.

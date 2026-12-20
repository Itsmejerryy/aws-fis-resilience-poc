# FIS-2-ECS Console Kit

Plug-and-play artifacts for executing the *"FIS resilience runbook: ECS, RDS and Redis"* from the AWS console. Every file maps to a runbook section. Region: `ap-southeast-1`.

## Contents

| Path | Runbook section | What to do with it |
|------|-----------------|--------------------|
| `app/app.py`, `app/Dockerfile`, `app/requirements.txt` | 0, 4 | The minimal Flask app. Build and push as `fis-ecs-app` to ECR. |
| `task-definitions/fis-ecs-app.json` | 8 | ECS > Task definitions > **Create new task definition with JSON**. App container + SSM Agent sidecar (registration command included, verified against the AWS `cdk-ecs-fargate-task-fis` reference). |
| `task-definitions/fis-ecs-redis.json` | 8 | Same console path for the Redis task definition. |
| `iam/*.json` (5 roles) | 6 | IAM > Roles > Create role > **Custom trust policy**. Each file holds `trustPolicy`, `managedPolicies` and named `inlinePolicies`. |
| `ssm/fis-ecs-deny-secret.yaml` | 12 | Systems Manager > Documents > Create > **Automation** (YAML). |
| `cloudwatch/fis-ecs-app-down.json` | 11 | CLI: `aws cloudwatch put-metric-alarm --cli-input-json file://cloudwatch/fis-ecs-app-down.json` (or create the alarm in the console with the same values). |
| `fis-templates/t01–t14 .json` (13 files) | 13 | CLI: `aws fis create-experiment-template --cli-input-json file://fis-templates/tNN-....json`, or enter the same values in the FIS console wizard. `t11` covers tests 11 and 12. |
| `scripts/status-loop.ps1` / `.sh` | 14 | The request loop. Windows version uses `curl.exe` (ships with Windows 10+). |
| `scripts/create-templates.ps1` | 13 | Creates all 13 FIS templates in one run, after placeholders are filled. |

## Step 0 — Fill in the placeholders

Search and replace across `task-definitions/`, `iam/`, `cloudwatch/`, `fis-templates/`:

| Placeholder | Where it comes from |
|-------------|--------------------|
| `<ACCOUNT_ID>` | Your 12-digit AWS account ID |
| `<RDS_ENDPOINT_HOSTNAME>` | RDS console > the DB instance endpoint (host part only) |
| `<DB_SECRET_ARN>` | Secrets Manager console > the RDS-managed secret ARN (starts with `arn:aws:secretsmanager:ap-southeast-1:<ACCOUNT_ID>:secret:rds!...`) |
| `<MASTER_USERNAME>` | The RDS master username you chose |
| `<TARGET_GROUP_ARN>` / `<ALB_ARN>` | EC2 console > Target groups / Load Balancers (full ARNs, for the alarm JSON) |

`<ALB_DNS>` is only needed at runtime: `.\scripts\status-loop.ps1 -AlbDns <alb-dns>`.

Tip: `Get-ChildItem -Recurse -Include *.json,*.yaml,*.ps1 | ForEach-Object { (Get-Content $_.FullName -Raw) -replace '<ACCOUNT_ID>','123456789012' | Set-Content $_.FullName }` — run one `-replace` per placeholder.

## Build order (maps to runbook sections 0–16)

1. **SGs, NAT, Secrets Manager endpoint** — sections 1–2, console only (5 SGs from the table; NAT gateway; interface endpoint `com.amazonaws.ap-southeast-1.secretsmanager`).
2. **RDS** — section 3. PostgreSQL, Multi-AZ DB instance, `db.t4g.micro`, `appdb`, SG `fis-ecs-rds`, master credentials managed by Secrets Manager. **Tag the instance `Name = fis-ecs-db`** — the FIS templates target the DB by this tag. Note the endpoint and secret ARN, then do Step 0.
3. **IAM roles** — section 6, using `iam/*.json`. Create in this order: `fis-ecs-managed-instance`, `fis-ecs-automation` (referenced by ARN in others), then `fis-ecs-exec`, `fis-ecs-task`, `fis-ecs-experiment`.
4. **Image** — section 4: `aws ecr get-login-password ... | docker login ...`, then build/tag/push `fis-ecs-app` from the `app/` folder (x86_64).
5. **Cert / target group / ALB** — section 5 (openssl one-liner, import to ACM, `fis-ecs-tg`, internal `fis-ecs-alb`).
6. **Cluster + Cloud Map namespace** — section 7 (`fis.local`, `fis-ecs-cluster`).
7. **Task definitions** — section 8, paste the two JSONs.
8. **Services** — section 9 (Redis first: desired 1, service discovery on; then app: desired 2, ALB + TG, grace period 60 s).
9. **Baseline check** — section 10. Do not skip: 2 healthy targets, `/status` shows `db: ok` + `redis: ok` and alternating `task` values, **Fleet Manager shows 2 managed instances** (if not, the sidecar did not register and the CPU/network tests will fail), logs flow.
10. **Alarm + log groups** — section 11: create log groups `/fis-ecs/experiments` (alarm via `cloudwatch/fis-ecs-app-down.json`).
11. **SSM document** — section 12: paste `ssm/fis-ecs-deny-secret.yaml`.
12. **FIS templates** — section 13: fill placeholders, then run `scripts/create-templates.ps1` (or create each in the console).
13. **Run tests** — section 14 order: `1, 11, 2, 3, 13, 4, 14, 8, 9, 5, 6, 7, 10` (lowest impact first, IAM and RDS last). Start the status loop, wait 60 s for baseline, start the experiment, keep the loop running 2 extra minutes after it ends, verify baseline before the next test.
14. **Cleanup** — section 16.

## Verification notes

- Read the [case study](../docs/CASE-STUDY.md) for the architecture, consolidated results, resilience explanations, limitations and recommendations. Raw evidence (logs, screenshots, CloudTrail exports) is not published.

- See the [results catalogue](../docs/CASE-STUDY.md#8-experiment-catalogue-and-results) for recorded outcomes and follow-up priorities. T11/T12 share one report, one experiment, and the historical `t11-kill-redis` AWS template.

- For the T08 rerun, use [the secret-probe preparation guide](app/T08-SECRET-PROBE.md). The supplied task definition enables a separate diagnostic reader that logs success or exception type without exposing secret values. Rebuild the image and deploy new tasks before starting the experiment; editing local files does not change running containers.

- Action IDs, parameter names (`percent`, `delayMilliseconds`, `jitterMilliseconds`, `sources`, `useEcsFaultInjectionEndpoints`, `port`, `trafficType`, `forceFailover`, `documentParameters`, `maxDuration`), target slot names (`Tasks`, `DBInstances`), and the SSM sidecar container definition were verified against the AWS FIS actions reference, the official `aws-samples/sample-network-faults-on-ECS-Fargate-with-FIS` repository, and the `cdk-ecs-fargate-task-fis` reference construct (Nov 2026).
- The app intentionally opens a **fresh DB connection and Redis client per request** so RDS failover (T05–T07) and Redis replacement (T11/T12) recover with no app restart, and so `db_ms` / `redis_ms` measure the injected latency directly.
- `SECRET_ARN` + the background refresh thread make T08/T09 observable on running tasks (the app logs `secret refresh failed, keeping last good value` while the fault is active). T09 denies `fis-ecs-task`; T10 denies `fis-ecs-exec`.
- If the automation in T09/T10 is interrupted, the inline policy `fis-ecs-deny-secret` stays on the role — remove it by hand (IAM takes up to a minute to propagate).

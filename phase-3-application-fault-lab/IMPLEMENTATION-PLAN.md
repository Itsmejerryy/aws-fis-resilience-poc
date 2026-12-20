# Application fault-injection lab — implementation plan

Date: November 24, 2026 (Asia/Manila). Status: planned; no implementation, AWS deployment or experiment execution is recorded by this document.

**Update, December 8, 2026:** The minimal AWS POC below is the current plan for the AWS phase. It reduces the AWS scope of the original plan (sections 1–11, kept unchanged below for reference) to the smallest setup that still proves code-level fault injection through AWS FIS. Nothing in this update has been deployed or executed.

## Minimal AWS POC plan (current)

### Objective

Prove that **AWS FIS can trigger a fault inside application code** on one chosen ECS task, for a chosen share of requests, and that the fault switches off cleanly. FIS has no built-in action that breaks a specific code path, so the route is:

```text
FIS experiment ──► SSM Automation document ──► Parameter Store "fault switch"
                                                        │ (each app worker checks every 2 s)
                                                        ▼
                                      ECS task's code hook fires on selected requests
```

### Minimal architecture

The original plan calls for a dedicated VPC, ALB, RDS, a DynamoDB lease and VPN access. For the POC these are replaced as follows:

| Piece | Minimal choice | Why |
|---|---|---|
| Network | The first POC's VPC: private subnets, outbound through its NAT gateway, **no inbound rules** | Reuses the existing network; no ALB or VPN needed |
| Compute | 1 ECS Fargate service, **2 tasks** (0.5 vCPU / 1 GB each), cluster `fis-app-lab-cluster` | 2 tasks show the fault hits only the targeted one |
| Database / cache | PostgreSQL and Redis as **sidecar containers in each task** | No RDS cost; the fault is in code, so a real RDS adds nothing |
| Traffic and evidence | A **probe sidecar** in each task calls `/status` every second and logs to CloudWatch | No ALB or VPN; each task's probe shows its own result |
| Fault switch | 1 SSM Parameter Store parameter, `/fis-app-lab/control/active-fault` | Free; read by every worker |
| Orchestration | 1 custom SSM Automation document, started by FIS | Turns the fault on, holds it, then turns it off |
| DB password | Stored in Secrets Manager (`fis-app-lab/db-password`) and injected by ECS | Keeps the password out of the task definition |
| Build method | Manual build in the AWS console from paste-ready files in `kit/` ([CONSOLE-DEPLOY.md](CONSOLE-DEPLOY.md)); no CloudFormation | Each resource is built by hand, so you see how the layers fit; same kit layout as the first POC |

All resources are named and tagged `fis-app-lab` (`Project=fis-app-lab`, `Campaign=application-code`). No T-series roles or tags are used. The first POC's VPC, private subnets and NAT gateway are shared but not changed. The one exception is an inbound rule on `fis-ecs-endpoints` (Secrets Manager endpoint), which is removed at teardown.

### Work items

**1. Application changes** (`application-fault-lab/app/`):
- Read the fault switch from Parameter Store in AWS mode (`LAB_ENVIRONMENT=fis-app-lab-aws`), and keep the file source for the local lab. Create the boto3 client only inside the worker's polling thread, after Gunicorn forks, with 1 s timeouts and no retries.
- Get the task's own identity from the ECS task metadata endpoint (v4). If it is missing, injection stays disabled.
- Accept only task ARNs in `fis-app-lab-cluster`, so the original `fis-ecs-cluster` can never be targeted.
- Take DB and Redis hosts from environment variables, with a guard that allows only the in-task sidecars (`127.0.0.1`) in AWS mode and the Compose names `db`/`redis` locally.
- Add a `scripts/probe.py` request loop for the probe sidecar, and pin `boto3` in `requirements.txt`.
- Add unit tests for the AWS mode: task ARN validation, the parameter source, missing task identity, and read errors disabling the fault. Keep the existing 12 tests passing.

**2. SSM Automation document** with three steps:

1. **Publish:** pick the target task (the first running lab task by sorted ARN, unless one is given), refuse if another unexpired run owns the switch, and write the fault switch with an expiry of 120 s or less. The run ID is the Automation execution ID.
2. **Hold:** `aws:sleep` for the experiment duration.
3. **Disable:** turn the switch off, but only if this run still owns it.

If any step fails, or the automation is cancelled, it goes straight to the Disable step (`onFailure` / `onCancel`). Stopping the FIS experiment cancels the automation, which triggers that same cleanup. The app's own expiry check (120 s at most) is the fallback if cleanup never runs.

**3. FIS experiment templates** using `aws:ssm:start-automation-execution`, no resource targets, `maxDuration` PT5M, and experiment logging to CloudWatch Logs:
- **A01:** `db_operation_exception` on 50% of requests on one task, for 90 s.
- **A02:** `processing_delay` of 500 ms on 50% of requests on one task, for 90 s.

**4. IAM**, with 4 roles scoped to lab resources only:

| Role | Permissions |
|---|---|
| Task execution role | Pull the image from ECR, write logs, read the lab DB secret |
| Task role | `ssm:GetParameter` on the control parameter only |
| Automation role | `ssm:GetParameter` / `ssm:PutParameter` on the control parameter, `ecs:ListTasks` for the lab cluster |
| FIS role | Start, get and stop the lab Automation, pass the Automation role, set up experiment log delivery |

**5. Scripts:**

| Script | What it does |
|---|---|
| Run experiment | Start an FIS experiment from a template and wait for it to finish |
| Collect evidence | Export the FIS record, Automation step history, parameter history, and app and probe logs into `evidence/aNN/<run-id>/` |

### Experiments and pass criteria

| ID | What | Pass if |
|---|---|---|
| **A00** | Baseline with the switch off | Both tasks return HTTP 200 and no injections are logged |
| **A01** | DB exception, 50%, one task | Target task: a mix of simulated 503s and real DB successes. Other task: 100% HTTP 200. After cleanup: both healthy, no new injections |
| **A02** | 500 ms delay, 50%, one task | Selected requests log at least 500 ms of injected wait, kept separate from DB/Redis timings. Other task unaffected |
| **A03** | Safety | Stopping FIS mid-run turns the fault off. The fault also expires by itself after 120 s at most if cleanup never runs. A second run is refused while one is active |

**Evidence for each run:** the FIS experiment record, the Automation step history, the parameter's versions, worker `config_applied` / `config_disabled` log lines, and probe logs per task. Collect at least 60 s of baseline before each run and 120 s of healthy coverage after cleanup.

### Known limits of the minimal design

- The overlap check in the Publish step is a read-then-write, not an atomic lock. That is acceptable while only one person runs experiments one at a time; the DynamoDB lease in the original plan is needed for anything beyond that.
- Each probe calls its own task directly, so the POC does not show ALB traffic distribution.
- The simulated DB exception does not contact the database on selected requests, and the processing delay is not network latency. Reports must state both.

### Cost estimate

| Item | Cost |
|---|---|
| 2 Fargate tasks | about \$0.06 per hour |
| FIS | \$0.10 per action-minute, about \$0.20–0.50 per run |
| Secrets Manager | about \$0.40 per month, pro-rated |
| **Total** | **under \$2** for a few hours of testing, if torn down the same day |

### Prerequisites

1. Working AWS credentials on the machine that builds and deploys.
2. Docker Desktop running, to build the image and push it to ECR.
3. Confirmed account and Region. Earlier work used `ap-southeast-1`.

### Open decisions

1. **Account:** the same AWS account as the T-series tests, or a separate one.
2. **Who runs AWS commands:** Claude from the local machine once credentials work, or the user in CloudShell. CloudShell cannot build the image without uploading files, which is not allowed, so at least the image build has to run locally.
3. **Simplifications:** approval to leave out the ALB, DynamoDB lease and dedicated VPC from the original plan.

### Implementation status

| Item | Status |
|---|---|
| Application AWS mode (`app/`, `scripts/probe.py`) | Done December 15, 2026; unit-tested |
| Console kit: Automation document, FIS templates, IAM, task definition (`kit/`, `infrastructure/`) | Done December 15, 2026; Automation logic unit-tested; kit files checked for consistency. CloudFormation was dropped and moved to `archive/cloudformation/`. |
| Watch, run, evidence and disable scripts (`scripts/*.ps1`, `kit/scripts/*.ps1`) | Done December 15, 2026; syntax-checked only. Build steps in [CONSOLE-DEPLOY.md](CONSOLE-DEPLOY.md), demo steps in [DEMO.md](DEMO.md) |
| AWS deployment and experiments | Not started |

---

The sections below are the original plan from November 24, 2026, kept unchanged.

## 1. Purpose and scope

Build a separate Flask/ECS lab for code-level fault injection orchestrated by AWS FIS. Select a function, task and fraction of requests; inject a bounded fault; correlate its effects with HTTP responses; and prove recovery without restarting the application.

The initial release covers two faults: a simulated database-operation exception and a delay in application processing. It tests exception handling and request latency. It does not claim an actual RDS outage, real network latency, automatic retries, cache fallback or transaction durability.

Use experiment IDs `A01`, `A02`, etc. These belong to a new campaign and do not extend, replace or change the verdicts of T01–T14.

## 2. Isolation contract

| Boundary | Implementation decision |
|---|---|
| Source | All new work stays under `application-fault-lab/`. Copy the inspected minimal application as a starting point; do not modify or import the mutable `kit/app/` implementation at runtime. Record the source hash. |
| Documentation | Separate runbook, report template, evidence register and status register. Do not edit the original runbook, executive summary, test register or reports for this campaign. |
| Local execution | Separate Compose project, Python environment, host port, local PostgreSQL/Redis volumes and capture process. Every capture gets a unique directory and recorded writer PID. |
| AWS application | Dedicated ECS cluster, app service, task-definition family, ECR repository and internal ALB/target group. Two app tasks, each with two Gunicorn workers and four threads, initially match the original process model. |
| Dependencies | Dedicated PostgreSQL instance, Redis service/service-discovery namespace and database secret. Do not point the lab at `fis-ecs-db`, `redis.fis.local` or the original secret. A single-AZ lab DB is sufficient for these initial code tests; it makes no Multi-AZ resilience claim. |
| Network | Dedicated lab VPC, subnets and security groups; plan explicit access to ECR, logging, Parameter Store and Secrets Manager. Existing workstation VPN connectivity must be checked before choosing routing. |
| Fault control | Dedicated parameter path, coordination table, Automation document, roles, FIS templates, alarms and log groups. |
| Target selection | Exact lab task ARN and validated lab cluster/service identity. No original campaign tags, service names or broad shared-role policies. |
| Execution | Build locally with Docker. Future AWS commands are visible instructions for the user's CloudShell session; no CloudShell file uploads. Deployment and experiment execution are separate from creating this plan. |

Proposed resource prefix: `fis-app-lab`. Tag all resources `Project=fis-app-lab` and `Campaign=application-code`. Account and Region must be verified when deployment is prepared; previous account IDs are not live verification.

## 3. Architecture

```mermaid
flowchart LR
    Client[Lab request capture] --> ALB[Dedicated internal ALB]
    ALB --> App[Two lab ECS app tasks]
    App --> DB[Lab PostgreSQL]
    App --> Redis[Lab Redis]
    FIS[Lab FIS experiment] --> Automation[Custom SSM Automation]
    Automation --> Lease[Conditional run lease]
    Automation --> Parameter[Temporary fault configuration]
    Parameter -. Background reads .-> App
    App --> Logs[Structured logs and metrics]
    Automation --> Cleanup[Disable and verify cleanup]
    Cleanup --> Parameter
```

Use the supported FIS action `aws:ssm:start-automation-execution`. The custom Automation publishes configuration; application hooks apply it. There is no assumption that FIS can directly call an arbitrary Python function. An SSM Agent sidecar or ECS Exec is not required for this configuration-polling design.

Store configuration in a dedicated Parameter Store String parameter, for example `/fis-app-lab/control/active-fault`. Store only experiment controls, never credentials. Use a small dedicated DynamoDB coordination table for an atomic single-run lease; Parameter Store read-then-write is not a concurrency lock.

## 4. Planned file layout

Only this plan is created initially. The following are implementation deliverables:

```text
application-fault-lab/
  IMPLEMENTATION-PLAN.md
  README.md
  app/
    app.py
    faults.py
    fault_config.py
    telemetry.py
    Dockerfile
    requirements.txt
  local/
    compose.yaml
    env.example
  infrastructure/
    README.md
    resources.yaml
    parameters.example.json
  automation/
    fis-app-lab-run-fault.yaml
  experiments/
    a01-db-operation-exception.json
    a02-processing-delay.json
  scripts/
    capture.py
    analyze.py
  tests/
    test_fault_selection.py
    test_expiry_and_control.py
    test_http_behavior.py
    test_multiworker.py
  docs/
    RUNBOOK.md
    REPORT-TEMPLATE.md
    TEST-STATUS.md
  evidence/
    a01/<unique-run-id>/
    a02/<unique-run-id>/
```

Use infrastructure as code for reproducible lab resources; select exact sizing and network routing in the deployment milestone. Example parameter files contain placeholders only. Build and push a unique image tag, verify that it exists in ECR, and pin deployment/evidence to its digest before updating the lab service.

## 5. Application design

### Configuration and worker lifecycle

- Fault injection is disabled by default. Enable only when both `FAULT_LAB_ENABLED=true` and the expected lab identity are present.
- Start the configuration reader after each Gunicorn worker forks; do not create AWS clients or polling threads in the pre-fork master. Keep preloading disabled initially.
- Every worker polls the shared parameter approximately every two seconds with staggered reads and bounded SDK timeouts/retries. HTTP handlers read an immutable in-memory snapshot and never call Parameter Store directly.
- Reject malformed, unsupported, wrong-environment, future-invalid or expired controls. Missing task metadata disables injection rather than selecting an arbitrary task.
- Check expiry and configuration age at each injection decision. Stop new injections if the last successful configuration read is older than five seconds. Failed reads must not refresh this age.
- Combine UTC timestamps with a monotonic local deadline so clock changes cannot extend an accepted fault. Initial maximum configured duration: 120 seconds. One active fault per lab.
- Emit per-worker readiness, configuration-applied, disabled, expired and configuration-read-error events. A changed worker PID must produce a new readiness/application record.

Proposed control schema:

```json
{
  "schema_version": 1,
  "run_id": "<unique-run-id>",
  "environment": "fis-app-lab",
  "enabled": true,
  "fault": "db_operation_exception",
  "target_task_arn": "<verified-lab-task-arn>",
  "request_percentage": 20,
  "delay_ms": 0,
  "issued_at": "<UTC timestamp>",
  "expires_at": "<UTC timestamp within 120 seconds>"
}
```

Generate a UUID request ID in the application. Select requests with a stable hash of run ID, request ID and fault name. Record the decision so the analyzer can reproduce it. Twenty percent is a selection rule, not a promise of an exact finite-sample count; the overall ALB percentage also depends on traffic reaching the selected task. Use 100% selection on that task for initial hook validation, then the 20% experiment.

### Fault placement

| Hook | Placement | Expected behavior |
|---|---|---|
| `db_operation_exception` | Immediately before the DB operation, inside its existing try/except handling boundary | Raise a distinct simulated DB exception. That check becomes `down`, `/status` returns 503, and subsequent unselected requests still execute real DB checks. |
| `processing_delay` | In `/status` processing, outside DB/Redis timing measurements | Add a bounded, interruptible delay. Record processing-delay time separately from dependency time. Check disable/expiry while waiting and stop waiting when the fault ends. |

Leave `/health` dependency-independent and outside all fault hooks. Keep task, dependency and state fields useful to readers; detailed fault diagnostics belong in logs rather than exposing control internals in the normal response body. Return a request ID header for correlation.

A delay experiment consumes worker capacity but does not emulate packet delay. A simulated DB exception exercises the application's error path but does not contact RDS on that selected operation. Both distinctions must appear in reports.

## 6. FIS and Automation lifecycle

1. Validate lab account, Region, resource identity, target task membership, configuration bounds and baseline readiness. Resolve the concrete target before publishing the fault.
2. Acquire the lab lease through a conditional DynamoDB write. Reject concurrent runs. Track owner and lease validity; do not rely on asynchronous DynamoDB TTL deletion to decide whether a lease is valid.
3. Publish the run-owned configuration and record the returned parameter version and publication timestamp. Reject publication if ownership has been lost. Keep the lease valid through cleanup.
4. Observe application acknowledgements for both workers of the selected task. Allow up to 20 seconds. No acknowledgement means injection is unconfirmed: clean up and mark the execution failed/incomplete, rather than counting publication as proof.
5. Observe the fault until the fixed expiry. Record actual per-worker application times, not just the requested two-minute duration. Verify requests reach selected and unselected tasks.
6. Publish a disabled configuration for this run, verify worker disable records, and release the lease only after cleanup is confirmed. Make cleanup idempotent and ownership-aware so an older run cannot disable a newer run.
7. Route Automation failure and cancellation paths to cleanup. Retain a separate explicit disable operation. Validate actual FIS stop and Automation cancellation behavior during implementation; do not assume stopping FIS automatically reverses this custom configuration.
8. If control access or cleanup fails, application-enforced configuration freshness and expiry still stop new injections. Treat missing cleanup confirmation as an evidence gap and prevent a new run until it is resolved.

Use a bounded Automation maximum duration that includes acknowledgement and cleanup time, rather than equating it with the injection duration. Use lease-owner checks/conditional operations for acquisition, renewal and release; test cancellation, duplicate cleanup and a stale owner attempting cleanup.

## 7. Initial experiment definitions and acceptance

| Scenario | Injection | Required evidence and success criteria |
|---|---|---|
| A00 — Baseline and targeting validation | Disabled controls, followed by a brief 100%-on-one-task hook check | Disabled controls produce no injections; both tasks and all workers are identified; the selected hook fires only on the exact selected task and never on `/health`. This is a setup check, not a T-series test. |
| A01 — Controlled DB-operation failures | 20% selection on one task, up to 120 seconds | At least one selected failure, unselected real DB successes on that task, and healthy checks on the other task. Selected responses correlate with simulated exceptions and controlled 503s; no unexplained 500s or app replacements. After cleanup both tasks return healthy checks with no new injections. |
| A02 — Processing delay | Start with 500 ms on 20% of one task's requests, up to 120 seconds | Selected requests log the configured delay; the analyzer separates injected waiting from DB/Redis durations. Require at least five completed injected samples. In a low-concurrency check the recorded injected waiting is at least 500 ms, except explicitly interrupted waits. HTTP checks remain successful; no unexpected target loss; baseline behavior returns after cleanup. |
| A03 — Control failure and abort validation | Configuration read failure, malformed/expired controls, restart, overlap attempt, explicit disable and FIS stop | No expired/stale fault remains active; concurrent ownership is rejected; every termination route is observable. This validates the mechanism before broader faults are attempted. |

Collect at least 60 seconds of healthy baseline and 120 seconds of healthy post-cleanup coverage. The post-cleanup interval starts after the latest worker disable confirmation and completion of affected in-flight requests. A process remaining alive or FIS showing Completed is insufficient for a functional pass.

Keep the first delay run sequential/low-concurrency. Treat sustained parallel traffic and longer delays as later experiments with separate concurrency and latency objectives. Queuing time prevents a universal assertion that HTTP duration rises by exactly 500 ms.

## 8. Evidence and stop conditions

Each request event should include UTC start/end, run ID when applicable, request ID, task ARN, worker PID, config version, hook/selection decision, injected delay, real dependency results, HTTP status and elapsed time. Log exception class and origin (`simulated` or `real`) without secrets or raw credentials. Capture interrupted waits and in-flight requests that finish after disable separately from new injections.

The new capture tool writes one complete structured record per request: client UTC timestamps, response body, response/request IDs, HTTP status, elapsed time and transport error. Use unique run paths and identify the writer process; do not overwrite historical captures or reuse T-series log filenames. Preserve raw records alongside derived summaries.

Retain deployed configuration, image digest, FIS execution/target identity, Automation steps, control versions, lease events, worker acknowledgements, request capture, logs, alarms and cleanup outcome in each run folder. Screenshots supplement the exported records. Report publication, application, last injection, disable and recovery as separate timestamps.

Create lab-specific metrics for expected injected failures, unexpected errors, successful checks, injection counts and latency. Stop on loss of all healthy targets, unexpected error thresholds, lease loss or failed acknowledgements. Define numerical alarm evaluation periods and missing-data behavior in the runbook before execution. An intended A01 503 must not be counted as an unexplained exception; excessive total impact still needs its own agreed stop threshold. Healthy target counts alone do not establish functional health.

Baseline must verify log delivery and alarm/metric delivery, including deliberate validation signals. Prove that an alarm stop leads to actual application disable; expiry remains the independent fallback. Do not claim that this plan has already verified any stop integration.

## 9. Implementation milestones

| Milestone | Deliverables | Completion gate |
|---|---|---|
| 1 — Separate local application | Copied source with provenance, isolated Docker Compose, local DB/Redis, disabled-by-default control interface and structured request logs | Baseline real DB/Redis checks succeed; original kit hashes remain unchanged; lab cannot accidentally use original endpoints. |
| 2 — Fault engine | Validated schema, deterministic targeting, post-fork readers, expiry/freshness checks and the two hooks | Meaningful automated tests pass for targeting, exception placement, interruptible delay, malformed/stale controls and recovery. |
| 3 — Local integration | Two-worker/two-instance exercise, capture/analyzer and ownership tests using injected/local adapters | Every worker observes enable/disable; wrong-task and health requests are unaffected; failure/control-recovery behavior is reproducible. |
| 4 — Isolated AWS package | Infrastructure definition, scoped IAM, digest-pinned image workflow, Automation, FIS templates, observability and deployment/runbook instructions | Reviewable resource inventory and cleanup procedure; no original endpoints, roles, tag selectors or resource references. Account/network/access values are resolved before deployment. |
| 5 — Deployment and mechanism validation | Deploy the separate lab through an explicitly prepared deployment step; execute baseline and A03 controls before functional fault runs | Healthy baseline, target selection, worker acknowledgements, expiry, manual stop, alarm stop and cleanup are evidenced. |
| 6 — First experiments and reports | Execute A01/A02, reconcile raw records, author independent reports and campaign register | Results meet stated criteria or carry explicit failed/unproven findings. Distinguish expected HTTP failures from unexpected failures. |

Test exception handling and selection rather than merely asserting that a configured value was stored. Include a two-worker integration test because a single-process Flask test cannot establish Gunicorn-wide control. Test that a delayed request releases any acquired DB/Redis resources and responds to disable/expiry. Compare AWS baseline behavior with the locally verified baseline before injection.

All future user-facing execution blocks must identify Where, Why, Use case, Expected output and If not. Keep local Docker builds in LOCAL PowerShell, local captures in their designated local shell, and AWS instructions in CLOUDSHELL/CONSOLE. No file-upload-dependent CloudShell steps.

## 10. Subsequent code-level experiments

These are follow-on work, not initial-release commitments or existing features:

| Extension | Required application capability | What would be measured |
|---|---|---|
| Retry behavior | Explicit bounded retry policy around a real operation | Attempts, backoff, elapsed time, final success/failure and absence of duplicate side effects. |
| Cache fallback | Real record read with implemented cache-to-database fallback | Correct record returned despite a simulated cache failure; a Redis PING alone cannot prove this. |
| Secret refresh validation | Refactored candidate-validation/update boundary | Malformed candidate rejected, last-good credentials preserved, later valid refresh accepted; no real password corruption or rotation. |
| Transaction rollback | Dedicated lab tables and a multi-step transaction | Failure between statements leaves no partial commit, verified by querying persisted records. |
| Idempotency | Write endpoint, idempotency key and persistence rule | Repeated operation produces one intended state change, including failure around commit/response boundaries. |

Broader code faults should follow a real business-operation endpoint. Do not infer retry, fallback, circuit-breaker or data-loss behavior from the current dependency-check endpoint.

## 11. Plan completion and implementation handoff

This plan is complete when scope, isolation, component responsibilities, milestones and acceptance evidence are reviewable. Building the fault engine, creating AWS resources and running experiments remain subsequent work. No existing test verdict or evidence is changed by the plan.

Deployment preparation must provide a resource/cost inventory for the dedicated lab and an explicit shutdown/removal procedure for its resources and generated data. Delete only lab-owned resources after verifying ownership. Preserve final evidence outside disposable runtime storage.

## References and inspected baseline

- [Original application](../phase-2-ecs-rds-redis/app/app.py), inspected November 24, 2026. SHA-256: `44F394675256B817A8D7E03C3EE1EF31CDCDFDF4A7CBB19BC05D9AD41A1F3587`. Its `/status` performs SELECT 1 and Redis PING; it has no transaction endpoint or retry/fallback policy.
- [Original Dockerfile](../phase-2-ecs-rds-redis/app/Dockerfile), inspected November 24, 2026: two Gunicorn workers and four threads per worker.
- [Existing custom Automation pattern](../phase-2-ecs-rds-redis/ssm/fis-ecs-deny-secret.yaml). Reference for orchestration only; do not modify or reuse its runtime-role target in this lab.
- [AWS FIS Automation action](https://docs.aws.amazon.com/fis/latest/userguide/fis-actions-reference.html#ssm-start-automation-execution): supported action, parameters and duration allowance.
- [SSM Automation step controls](https://docs.aws.amazon.com/systems-manager/latest/userguide/automation-actions.html): failure/cancellation routing; cancellation workflows have execution limits.
- [Parameter Store throughput](https://docs.aws.amazon.com/systems-manager/latest/userguide/parameter-store-throughput.html): account/Region quotas motivate bounded background polling rather than reads on each HTTP request.
- [FIS stop conditions](https://docs.aws.amazon.com/fis/latest/userguide/stop-conditions.html): alarms stop experiments; the custom application-control path still requires explicit disable/expiry verification.

# Chaos Engineering on AWS: Fault Injection Experiments on ECS, RDS and Redis

**Technical documentation of a resilience-testing program built with AWS Fault Injection Service (FIS)**

> Identifiers (account IDs, hostnames, resource IDs) are redacted, and raw evidence such as screenshots, probe logs and CloudTrail exports is not published. See [REDACTION.md](REDACTION.md).

| | |
|---|---|
| **Role** | Designed, built, ran and documented every experiment, end to end |
| **Cloud / Region** | AWS, `ap-southeast-1` (Singapore) |
| **Timeline** | November – December 2026 |
| **Scope** | 3 phases · 18 fault scenarios · 13 FIS experiment templates on the main platform · more than 2,400 logged probe requests |
| **Outcome** | 12 of 13 ECS experiments passed. 1 was reported honestly as PARTIAL, with its root cause and timing found and written down |

---

## Contents

1. [Summary](#1-summary)
2. [Highlights](#2-highlights)
3. [Technology stack](#3-technology-stack)
4. [Program overview: three phases](#4-program-overview-three-phases)
5. [Phase 1: EC2 baseline with Terraform](#5-phase-1-ec2-baseline-with-terraform)
6. [Phase 2: ECS, RDS and Redis platform](#6-phase-2-ecs-rds-and-redis-platform)
7. [Experiment methodology](#7-experiment-methodology)
8. [Experiment catalogue and results](#8-experiment-catalogue-and-results)
9. [Engineering findings](#9-engineering-findings)
10. [Phase 3: application-level fault lab](#10-phase-3-application-level-fault-lab)
11. [Safety, security and guardrails](#11-safety-security-and-guardrails)
12. [Tooling and automation I built](#12-tooling-and-automation-i-built)
13. [Recommendations for production use](#13-recommendations-for-production-use)
14. [Skills demonstrated](#14-skills-demonstrated)

---

## 1. Summary

I ran a chaos-engineering program to test how a containerized application on AWS behaves when its infrastructure fails. I used **AWS Fault Injection Service (FIS)** to cause controlled, reversible failures. These included killed containers, CPU saturation, network latency and blackholes, database reboots and Multi-AZ failovers, cache outages, and IAM permission removal. While each fault was active, I measured how users would be affected.

The work moved through three phases:

1. **EC2 baseline:** a Terraform-provisioned Docker/nginx workload, used to learn how FIS behaves.
2. **Production-style platform:** a Multi-AZ ECS Fargate application with RDS PostgreSQL, Redis, Secrets Manager and an internal ALB. I wrote 13 FIS experiments covering 14 test cases.
3. **Application-level fault lab:** a separate harness that injects faults inside the application code, with 27 automated tests.

Every experiment followed the same evidence-based runbook: baseline, continuous probing, fault injection, observation and recovery. Each one produced a written report with timestamped logs, CloudWatch and console evidence, and an explicit verdict.

---

## 2. Highlights

- **Wrote 13 FIS experiment templates** using 6 FIS action types (`aws:ecs:stop-task`, `aws:ecs:task-cpu-stress`, `aws:ecs:task-network-latency`, `aws:ecs:task-network-blackhole-port`, `aws:rds:reboot-db-instances`, `aws:ssm:start-automation-execution`).
- **Showed zero user-facing errors** under app-task loss, 80% CPU stress, Redis loss, Redis latency, Redis blackhole, and Secrets Manager outages. For example, all **538 of 538** requests succeeded while the only Redis task was killed and replaced.
- **Measured database recovery in seconds.** The app recovered from an RDS reboot in **less than 10 s** and from a forced **Multi-AZ failover in less than 14 s**, with no restart and no manual action.
- **Built a custom SSM Automation runbook** that temporarily denies a role access to a secret through IAM, then removes the deny automatically. This let me test credential-loss scenarios that FIS does not support natively.
- **Found the cause of a failed expectation.** Under 200 ms of injected database latency, requests failed where the template predicted they would not. I traced this to per-request connection setup: each round trip received the delay, so the total grew to 1.2–2.0 s and exceeded a 2 s timeout. The fix is connection pooling.
- **Kept verdicts strict.** T07 is recorded as **PARTIAL**, not PASS. RDS Multi-AZ refuses connections while a failover is in progress, so the test needed a new task to start inside that roughly 35 s window. Millisecond-level RDS event timestamps proved the replacement started about 13 s *after* the failover finished, so the scenario I wanted to test never happened.
- **Backed every verdict with two kinds of evidence:** client-side probe logs, plus AWS-side records from FIS, ECS, RDS events, CloudWatch metrics and CloudTrail. [Section 8](#per-experiment-detail-services-used-and-how-each-result-was-proven) lists the evidence for each test.
- **Applied guardrails to every experiment:** a CloudWatch stop-condition alarm, least-privilege IAM roles, tag-based targeting, FIS experiment logging and an audit trail in CloudTrail.

---

## 3. Technology stack

| Area | Technologies |
|---|---|
| Chaos engineering | AWS Fault Injection Service (FIS), FIS experiment templates, stop conditions, experiment logging |
| Compute | Amazon ECS on Fargate (`awsvpc`), Amazon EC2, Auto Scaling Groups, Docker |
| Data | Amazon RDS for PostgreSQL (Multi-AZ), Redis on ECS |
| Networking | VPC across 2 AZs, public and private subnets, internal Application Load Balancer, NAT Gateway, VPC interface endpoints, AWS Cloud Map service discovery, security groups |
| Security | IAM (5 purpose-specific least-privilege roles), AWS Secrets Manager, self-signed TLS, VPN-only access |
| Operations | AWS Systems Manager (Run Command, Automation, SSM Agent sidecars, Session Manager, Fleet Manager) |
| Observability | Amazon CloudWatch (alarms, metrics, Logs), AWS CloudTrail, ALB target metrics |
| Infrastructure as code | Terraform (Phase 1), JSON FIS templates and IAM policy documents, YAML SSM documents |
| Application | Python 3.12, Flask, Gunicorn, psycopg2, redis-py, boto3 |
| Scripting | Bash, PowerShell, Python, AWS CLI |

---

## 4. Program overview: three phases

| Phase | Target | Faults | Status |
|---|---|---|---|
| **1. EC2 baseline** | Terraform-built EC2 + Docker nginx, ALB, Auto Scaling Group | 4 (process kill, CPU, single and dual instance stop) | Complete: 4 of 4 passed |
| **2. ECS platform** | ECS Fargate app + RDS Multi-AZ + Redis + Secrets Manager | 14 test cases in 13 experiments | Complete: 12 passed, 1 partial |
| **3. App-code fault lab** | Local multi-worker Flask harness (Docker Compose) | Simulated DB exception, processing delay | Built and tested (27 automated tests); AWS console kit prepared, not yet run |

---

## 5. Phase 1: EC2 baseline with Terraform

**Goal:** learn how FIS works and test basic self-healing on a simple workload before moving to a more complex platform.

**Infrastructure (Terraform):** a `t3.medium` Amazon Linux 2023 instance running `nginx` in Docker with `--restart always`, served over self-signed TLS on port 443. The host had no inbound internet exposure: HTTPS was allowed only from VPN CIDRs, shell access went through SSM Session Manager, and no SSH keys were used. A systemd unit published an `AppHealth` metric, and a CloudWatch alarm on that metric was the FIS stop condition. I later extended the setup with an ALB and an Auto Scaling Group for the multi-node tests.

| Test | FIS action | Result | Recovery |
|---|---|---|---|
| A: kill app process | `aws:ssm:send-command` → `pkill -9 -x nginx` | PASS: Docker restarted the container | < 3 s |
| B: CPU stress (120 s) | SSM CPU stress | PASS: CPU reached 99.94%, app stayed responsive | No impact |
| C1: stop both instances | EC2 stop/start | PASS with recovery: ASG replaced the nodes | ~2 min 50 s (HTTP 502 during the gap) |
| C2: stop one instance | `aws:ec2:stop-instances` | PASS: ALB sent traffic to the healthy node | 0 s, no errors |

**Key insight:** `docker stop` or `docker kill` counts as an intentional stop, so Docker's restart policy does **not** fire. To simulate a real crash, I sent `SIGKILL` to the process inside the container with `pkill -9`, which does trigger the restart policy. I also set the stop-condition alarm to require consecutive unhealthy datapoints. A fast self-heal then *completes* the experiment instead of aborting it, so a completed run is itself proof of recovery.

I also wrote a cost model for the program. FIS costs **$0.10 per action-minute**, so a full test cycle costs about **$1.10**. Most of the cost comes from the always-on infrastructure, not from FIS.

---

## 6. Phase 2: ECS, RDS and Redis platform

### Architecture

![AWS architecture for the FIS ECS resilience experiments](assets/fis-ecs-architecture.svg)

*Application infrastructure (left) and experiment infrastructure (right).*

The application runs in a VPC across **two Availability Zones**, each with a public and a private subnet.

| Component | Configuration | Role in resilience |
|---|---|---|
| Internal ALB | HTTPS 443 from VPN only; health checks `/health` on port 8080 | Sends traffic only to healthy tasks |
| ECS app service | 2 Fargate tasks (0.5 vCPU / 1 GB), Gunicorn with 2 workers × 4 threads | Keeps 2 tasks running and replaces any that stop |
| RDS PostgreSQL | Multi-AZ, port 5432 | Fails over to a standby in the other AZ |
| Redis ECS service | 1 task, discovered through Cloud Map as `redis.fis.local` | Optional cache; the app degrades gracefully without it |
| Secrets Manager | Reached through a VPC interface endpoint, private DNS | Supplies the DB password at startup and refreshes it in the background |
| SSM Agent sidecar | Non-essential container in each app task | Lets FIS inject CPU and network faults inside the task |

**FIS-specific task configuration:** `enableFaultInjection: true` and `pidMode: task` on the task definition. The SSM Agent sidecar was marked `essential: false`, so a sidecar failure can never take down the application.

### AWS services used and how each was used

| AWS service | How I used it | Role in the experiments |
|---|---|---|
| **AWS Fault Injection Service (FIS)** | 13 experiment templates, 6 action types, stop conditions, experiment logging | Injected every fault |
| **Amazon ECS on Fargate** | App service (2 tasks) and Redis service (1 task); `enableFaultInjection`, `pidMode: task` | Fault target; replaced stopped tasks automatically |
| **Amazon ECR** | Stored the Flask app container image | Image pulls for replacement tasks |
| **Elastic Load Balancing (internal ALB)** | HTTPS 443 listener; target group health checks `/health` on port 8080 | Routed traffic only to healthy tasks; supplied target-health and 5XX metrics |
| **Amazon RDS for PostgreSQL (Multi-AZ)** | Primary and standby in different AZs | Fault target for reboot and forced failover; RDS events used as evidence |
| **AWS Cloud Map** | Private DNS name `redis.fis.local` | Let app tasks find a replacement Redis task |
| **AWS Secrets Manager** | Stored the DB password; reached through a VPC interface endpoint | Dependency faulted in T08–T10 |
| **AWS IAM** | 5 least-privilege roles; temporary inline deny policy | Ran FIS safely; the deny policy was the fault in T09–T10 |
| **AWS Systems Manager** | SSM Agent sidecar, managed instances (Fleet Manager), custom Automation document | Carried CPU and network faults into tasks; ran the IAM deny-and-restore |
| **Amazon CloudWatch** | `fis-ecs-app-down` alarm, ALB metrics, ECS Container Insights, log groups `/fis-ecs/app`, `/fis-ecs/redis`, `/fis-ecs/experiments` | Stop condition, metrics graphs and logs used as evidence |
| **AWS CloudTrail** | Event history for `GetSecretValue`, `StopTask`, `RebootDBInstance`, `PutRolePolicy`, `DeleteRolePolicy` | API-level proof of when a fault started, was denied and recovered |
| **Amazon VPC** | 2 AZs, public and private subnets, NAT Gateway, security groups, interface endpoint | Network isolation; the port-level blackholes acted on this traffic |
| **AWS CloudShell** | Read-only AWS CLI queries only, with no file uploads | Pulled exact RDS failover event timestamps (T07) and template details |

### Test application design

I wrote a small Flask service whose design choices make each failure mode observable and recoverable:

| Design choice | Why it matters |
|---|---|
| `/health` never touches dependencies | The ALB keeps tasks in service during DB or Redis faults, so a dependency failure does not take the whole fleet out of the load balancer |
| `/status` checks the DB (`SELECT 1`) and Redis (`PING`) on every request | Gives each probe request a dependency-level answer: `healthy`, `degraded`, or `unhealthy` (HTTP 503) |
| New DB connection per request, 2 s timeout | The app recovers automatically after a reboot or failover, with no stale connection pool |
| New Redis client per request | Resolves Cloud Map DNS each time, so the app finds a replacement Redis task without a restart |
| Background secret refresh every 30 s that keeps the last good value | Running tasks survive Secrets Manager outages and IAM denials |
| Task ARN in every response | Each probe result can be matched to a specific task |

---

## 7. Experiment methodology

Every experiment followed the same runbook, so results are comparable and repeatable.

```mermaid
flowchart LR
    A[1. Baseline check<br/>2 healthy targets,<br/>DB + Redis OK] --> B[2. Start probe<br/>/status every ~1 s,<br/>60 s clean baseline]
    B --> C[3. Inject fault<br/>Start FIS experiment,<br/>record ID + time]
    C --> D[4. Observe<br/>Probe log, target health,<br/>ECS events, app logs]
    D --> E[5. Recovery<br/>Probe ≥ 2 min after,<br/>confirm baseline]
    E --> F[6. Report<br/>Evidence + verdict]
```

**Measurement.** A probe script on a VPN-connected workstation called `/status` through the ALB about once per second. It logged a timestamp, the JSON body, the HTTP code and the latency for each request:

```text
2026-11-10T07:49:06Z {"db":"ok","db_ms":34,"redis":"ok","redis_ms":3,"state":"healthy","task":"…/3d7e…"}  http=200 t=0.59
2026-11-10T07:50:32Z {"db":"down","db_ms":2003,"redis":"ok","redis_ms":2,"state":"unhealthy","task":"…/3d7e…"}  http=503 t=2.84
```

| Response | Meaning |
|---|---|
| HTTP 200, `healthy` | DB and Redis both working |
| HTTP 200, `degraded` | Redis down, DB working; users are still served |
| HTTP 503, `db=down` | DB unavailable; the app fails fast and does not hang |

**Evidence kept for each experiment:** experiment ID and action states, the full probe log with the fault window marked, target-health and ECS-event screenshots, the stop-condition alarm graph, CloudTrail events (`StopTask`, `RebootDBInstance`, `PutRolePolicy`, `DeleteRolePolicy`), and application log excerpts.

**Verdict definitions.** I used three verdicts:

- **PASS:** every expectation was met.
- **PASS with observations:** the functional outcome was shown, but there are documented gaps in the evidence or deviations from the plan.
- **PARTIAL:** a required objective was not met or could not be proven.

An FIS experiment reaching *Completed* is never treated as a resilience verdict on its own.

---

## 8. Experiment catalogue and results

| # | Scenario | FIS action | Key result | Verdict |
|---|---|---|---|---|
| T01 | Kill 1 of 2 app tasks | `ecs:stop-task` | The surviving task served all traffic; ECS restored 2 tasks in about 1–2 min | PASS |
| T02 | 80% CPU stress on both tasks, 5 min | `ecs:task-cpu-stress` | 100% HTTP 200; worst latency 1.857 s (normally 0.2–0.4 s) | PASS |
| T03 | +200 ± 50 ms latency to the DB, 5 min | `ecs:task-network-latency` | 24 of 141 requests returned a fast 503 instead of hanging; recovered 22 s after the fault ended | PASS w/ obs. |
| T04 | Blackhole DB port 5432, 5 min | `ecs:task-network-blackhole-port` | Clean 503 responses with no hangs; Redis unaffected; recovered 25 s after the fault ended | PASS |
| T05 | RDS reboot | `rds:reboot-db-instances` | 6 of 146 requests returned 503; recovered in < 10 s | PASS w/ obs. |
| T06 | Forced Multi-AZ failover | `rds:reboot-db-instances` (`forceFailover`) | Primary moved from AZ 1b to 1a; 8 of 148 requests returned 503; recovered in < 14 s | PASS w/ obs. |
| T07 | Failover plus new task startup | RDS failover + `ecs:stop-task` | Existing tasks recovered (93 of 100 requests returned 200); replacement started 13 s after the failover ended | **PARTIAL** |
| T08 | Block HTTPS 443 (Secrets Manager), 2 min | `ecs:task-network-blackhole-port` | 157 of 157 requests returned 200; secret reads resumed after the block | PASS w/ obs. |
| T09 | IAM-deny secret access for running tasks | `ssm:start-automation-execution` | 297 of 297 requests returned 200 using the cached credential; the deny was removed automatically | PASS w/ obs. |
| T10 | IAM-deny secret access at startup, plus stop a task | SSM Automation + `ecs:stop-task` | New tasks were correctly blocked; the remaining task served 399 of 399 requests; a replacement started once access returned | PASS w/ obs. |
| T11/T12 | Kill the only Redis task | `ecs:stop-task` | 538 of 538 requests returned 200 (degraded); app tasks reconnected to the replacement in 34 s | PASS |
| T13 | +200 ± 50 ms latency to Redis, 5 min | `ecs:task-network-latency` | 361 of 361 requests returned 200; Redis checks peaked at 947 ms, under the 2 s timeout | PASS |
| T14 | Blackhole Redis port 6379, 5 min | `ecs:task-network-blackhole-port` | 204 of 204 requests returned 200 (96 degraded); recovered 28 s after the experiment ended | PASS w/ obs. |

**The application handled every fault in one of three ways:**

1. **No user impact:** task loss, CPU stress, every Redis fault and every secret-access fault.
2. **Fail fast, then recover automatically:** database faults produced clear HTTP 503 responses for exactly the duration of the fault, never hangs or crashes.
3. **Automatic replacement:** ECS replaced every stopped app or Redis task without manual action.

### Example: a multi-action FIS template (T07)

The template targets resources by **tag**, uses `COUNT(1)` to limit the blast radius to a single task, and attaches a CloudWatch stop condition. Account identifiers are removed below.

```json
{
  "description": "Forced RDS failover and one app-task stop at experiment start.",
  "roleArn": "arn:aws:iam::<account-id>:role/fis-ecs-experiment",
  "stopConditions": [
    { "source": "aws:cloudwatch:alarm",
      "value": "arn:aws:cloudwatch:ap-southeast-1:<account-id>:alarm:fis-ecs-app-down" }
  ],
  "targets": {
    "rds":       { "resourceType": "aws:rds:db",   "selectionMode": "ALL",
                   "resourceTags": { "Name": "fis-ecs-db" } },
    "app-tasks": { "resourceType": "aws:ecs:task", "selectionMode": "COUNT(1)",
                   "parameters": { "cluster": "fis-ecs-cluster", "service": "app" } }
  },
  "actions": {
    "reboot-db":     { "actionId": "aws:rds:reboot-db-instances",
                       "parameters": { "forceFailover": "true" },
                       "targets": { "DBInstances": "rds" } },
    "stop-app-task": { "actionId": "aws:ecs:stop-task",
                       "targets": { "Tasks": "app-tasks" } }
  }
}
```

### Per-experiment detail: services used and how each result was proven

Before each run I wrote down the success criteria in a run sheet. The result was then judged against those criteria using at least two independent sources of evidence:

- **Client side:** the probe transcript, which is the authoritative source for request counts and timestamps.
- **AWS side:** FIS experiment state, ECS, ALB, RDS, CloudWatch and CloudTrail records.

#### T01: Kill one ECS app task (PASS)

- **Services:** FIS (`aws:ecs:stop-task`), ECS Fargate, ALB target group, CloudWatch Logs.
- **Hypothesis:** if one of the two tasks stops, the other keeps serving and ECS restores the second task.
- **How I proved it:**
  - **FIS:** the experiment report showed the action *Completed*, with the ARN of the task it stopped.
  - **ECS:** the service task list showed the stopped task as *Stopped*, the surviving task as *Running*, and a newly created replacement. The service returned to 2 running and 0 pending, and the deployment showed *Success*.
  - **Probe log:** responses were HTTP 200 throughout, with `db`/`redis` healthy and the answering task ARN alternating between tasks.
  - **CloudWatch Logs:** the stopped task's log stream went silent at the moment of the kill, and the replacement's stream started fresh. ECS service events showed `TASK_STOPPED`, then a new task launching and registering with the target group.

#### T02: CPU stress on both app tasks (PASS)

- **Services:** FIS (`aws:ecs:task-cpu-stress`, 80% for 5 min), SSM Agent sidecar, ECS Container Insights, ALB target group.
- **Hypothesis:** under heavy CPU load the app slows down but does not fail.
- **How I proved it:**
  - **FIS:** the experiment report showed *Completed*, with 2 resources targeted.
  - **Container Insights:** `CPUUtilization` plateaued for exactly the length of the action, which confirms the stress actually landed.
  - **ALB monitoring:** 2 of 2 targets stayed healthy, and there were no target 5XX responses.
  - **Probe log:** 578 probes, all HTTP 200. The slowest took 1.857 s, against 0.2–0.4 s normally, and latency returned to normal after the action ended.

#### T03: Database latency +200 ± 50 ms (PASS with observation)

- **Services:** FIS (`aws:ecs:task-network-latency`, aimed only at the RDS endpoint), SSM sidecar, RDS, ALB metrics, CloudWatch alarm.
- **Hypothesis:** DB latency slows `/status` but keeps it at HTTP 200.
- **How I proved it:**
  - **Probe log:** 141 probes. `db_ms` rose to 1.2–2.0 s, and 24 requests returned HTTP 503 with `db=down` once the 2 s connect timeout was reached.
  - **ALB metrics:** `HTTPCode_Target_5XX` was non-zero, which means the 503s came *from the app*. Target connection errors and TLS-negotiation errors showed no data, so the load balancer itself was not failing.
  - **ALB metrics:** Healthy Hosts (Minimum) stayed at 2. Because `/health` never touches the DB, no task was taken out of service.
  - **Alarm history:** `fis-ecs-app-down` never fired during the run.
- **Observation:** the template predicted HTTP 200 throughout, and that prediction was wrong. Section 9.1 explains why.

#### T04: Database port 5432 blackholed (PASS)

- **Services:** FIS (`aws:ecs:task-network-blackhole-port`), SSM sidecar, RDS, ALB target group.
- **Hypothesis:** without the DB, the app fails *fast and clearly* (503 rather than hanging), Redis is unaffected, and the app recovers by itself.
- **How I proved it:**
  - **FIS:** the experiment and Actions tab showed *Completed*, with action start and end times and the port parameters. An export of the deployed template confirmed the configuration.
  - **Probe log (260 probes):** I captured the exact moment requests went from healthy to 503, with `db_ms` near 2003 ms (the timeout, not a hang), and the moment they went from 503 back to 200. The first success came 25 s after the block ended, on the *same* tasks.
  - **ALB metrics:** `HealthyHostCount` Minimum stayed flat at 2 across a 3-hour window.

#### T05: RDS reboot (PASS with observations)

- **Services:** FIS (`aws:rds:reboot-db-instances`), RDS, ECS, CloudWatch.
- **Hypothesis:** a DB reboot causes a short, clear outage, and the app recovers without being restarted.
- **How I proved it:**
  - **ECS:** screenshots of the services before and after showed app 2/2 and Redis 1/1, with no task replaced.
  - **FIS:** the experiment showed *Completed*, with action timings.
  - **RDS events:** shutdown and restart events, followed by *Available*.
  - **Probe log (146 probes):** healthy, then 6 HTTP 503 responses, then recovery 8 s after the first failure, with both tasks recovering.
- **Observation:** the healthy-host graph covered only part of the run, so capacity across the full window is not fully corroborated.

#### T06: Forced Multi-AZ failover (PASS with observations)

- **Services:** FIS (`aws:rds:reboot-db-instances` with `forceFailover: true`), RDS Multi-AZ, ECS, CloudWatch.
- **Hypothesis:** the standby is promoted in the other AZ, and the app reconnects by itself.
- **How I proved it:**
  - **AZ change:** I saved the baseline placement (primary in `1b`, secondary in `1a`). After the run, RDS showed the instance *Available* in `1a`, which proves the primary really moved.
  - **RDS events and FIS:** the event log recorded the failover, and FIS showed the action *Completed* with forced failover.
  - **Probe log (148 probes):** 8 HTTP 503 responses, then recovery within 14 s of the first failure.

#### T07: RDS failover while a new app task starts (PARTIAL)

- **Services:** FIS (`aws:rds:reboot-db-instances` with `forceFailover` plus `aws:ecs:stop-task`), RDS Multi-AZ, ECS, Secrets Manager, CloudWatch, CloudShell (read-only CLI).
- **Hypothesis:** a *new* app task that starts while the database is failing over will wait and then connect once the DB is back.
- **Why it is PARTIAL:** an RDS Multi-AZ database **does not accept connections while a failover is in progress**. That is how RDS works: it moves the endpoint's DNS record to the promoted standby, and until promotion and the DNS change finish, the endpoint cannot accept connections ([AWS documentation](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/Concepts.MultiAZ.Failover.html)). The window in which a new task could meet this was only about 35 s. Two things followed:
  1. **The startup did not overlap the failover.** The replacement's Gunicorn started at 06:05:21, about 13 s *after* RDS finished failing over at 06:05:07.981, so the new task never had to start against an unavailable database.
  2. **The replacement's DB connection was not captured.** Its logs show successful Secrets Manager reads only, and no successful SQL query from that task.
- **What was proven:**
  - **RDS events from CloudShell:** exact failover start and finish at 06:04:33.029 and 06:05:07.981 (34.95 s). Before and after screenshots show the primary moving from AZ `1b` to `1a`.
  - **Probe log (100 probes):** 93 HTTP 200 and 7 HTTP 503. The original tasks recovered, and Redis was OK in every probe.
  - **ECS lifecycle:** the original task was stopped by FIS, according to its stop reason. The replacement was created at 06:04 and running by 06:05, after a 9 s image pull.
  - **Healthy-host graph:** 2 → 1 → 2, showing capacity was restored.

#### T08: Secrets Manager unreachable (PASS with observations)

- **Services:** FIS (`aws:ecs:task-network-blackhole-port` on 443, 2 min), Secrets Manager with a VPC endpoint, SSM sidecar, ECS, CloudWatch.
- **Hypothesis:** running tasks keep serving with the password they already hold.
- **How I proved it:**
  - **App logs:** I turned on a diagnostic probe in the app that logs each Secrets Manager read *without printing the secret*. It recorded network failures on both tasks during the block, then eight successful reads across both workers in both tasks afterwards.
  - **FIS:** the experiment showed *Completed*, and resolved both task ARNs as targets.
  - **ECS metrics:** `RunningTaskCount` stayed at 2 and `PendingTaskCount` at 0, so no task was replaced.
  - **Probe log:** 157 of 157 requests returned HTTP 200.

#### T09: IAM denies the running tasks' secret access (PASS with observation)

- **Services:** FIS (`aws:ssm:start-automation-execution`), SSM Automation, IAM, Secrets Manager, CloudTrail, CloudWatch.
- **Hypothesis:** when the task role loses access to the secret, the app keeps using its last good password, and the deny is cleaned up automatically.
- **How I proved it:**
  - **IAM:** the inline deny policy appeared on the role, and the SSM execution showed the hold step running.
  - **App logs:** both tasks logged `AccessDenied` on the secret refresh, followed by "keeping last good value".
  - **SSM:** the Automation execution finished with an overall *Success*, all 3 steps successful, and exact hold and cleanup times. This proves the deny was removed.
  - **CloudTrail:** I exported 176 `GetSecretValue` events covering both task identities, showing the switch from *denied* to *successful*.
  - **Probe log:** 297 of 297 requests returned HTTP 200.

#### T10: New tasks cannot load the secret at startup (PASS with observations)

- **Services:** FIS (SSM Automation + `aws:ecs:stop-task`), IAM (deny on the *execution* role), ECS, Secrets Manager, CloudTrail, CloudWatch.
- **Hypothesis:** ECS refuses to start tasks that cannot load their secret, the surviving task carries all traffic, and a replacement starts once access returns.
- **How I proved it:**
  - **Template:** the deployed action sequence showed the execution-role parameter, a 5-minute hold, and the task stop depending on the deny.
  - **CloudTrail:** 479 events exported. From them I extracted 9 execution-role events: **4 denied replacement attempts**, then a successful startup read, interleaved with the original task's successful runtime reads.
  - **ALB metrics:** `HealthyHostCount` went 2 → 1 → 2, and the response-time trend supports it.
  - **Probe log:** 399 of 399 requests returned HTTP 200, followed by healthy responses from the replacement.

#### T11/T12: Kill the Redis task, then reconnect (PASS)

- **Services:** FIS (`aws:ecs:stop-task`), ECS Redis service, Cloud Map, CloudWatch Logs and alarm.
- **Hypothesis:** without Redis the app degrades but keeps serving (T11), then reconnects to the replacement without a restart (T12).
- **How I proved it:**
  - **Alarm:** the `fis-ecs-app-down` alarm was *OK* before the run.
  - **ECS:** the Redis service showed the stopped task as *Stopped* and the replacement as *Running*.
  - **Redis logs:** the stopped task's stream went silent at the kill, and the replacement's stream started.
  - **Probe log (538 probes):** I captured the switch from healthy to `degraded` and from `degraded` back to healthy. All 538 requests returned HTTP 200, and reconnection took 34 s with no app task replaced.

#### T13: Redis latency +200 ± 50 ms (PASS)

- **Services:** FIS (`aws:ecs:task-network-latency`, aimed only at `redis.fis.local`), SSM sidecar, ALB metrics.
- **Hypothesis:** Redis slows down but stays under the 2 s timeout, so no request fails.
- **How I proved it:**
  - **FIS:** the Actions tab showed a 5 m 00 s window and the full parameters, including `sources`. Through the CLI I confirmed the template was unchanged since creation (`created == lastUpdateTime`).
  - **Probe log (361 probes):** `redis_ms` went from 1–7 ms to 812 ms at onset, peaked at 947 ms, and returned to 1–5 ms afterwards. All 361 requests returned HTTP 200.
  - **ALB metrics:** Healthy Hosts flat at 2; target response time rose to about 833 ms and then fell back.

#### T14: Redis port 6379 blackholed (PASS with observations)

- **Services:** FIS (`aws:ecs:task-network-blackhole-port`), SSM sidecar, ECS Redis, ALB target group, CloudWatch alarm.
- **Hypothesis:** with Redis cut off, the app returns `degraded` with HTTP 200, and recovers by itself.
- **How I proved it:**
  - **Before the run:** the alarm was *OK* and the targets were registered.
  - **FIS:** a template export and the completed experiment details.
  - **ALB metrics:** a `HealthyHostCount` graph.
  - **Probe log (204 probes):** all HTTP 200, 96 of them `degraded` with the DB healthy, then 64 healthy probes from the original tasks after the fault ended.
- **Observation:** the recovery window recorded was shorter than the runbook asked for, and there are gaps in the action-level records.

---

## 9. Engineering findings

### 9.1 Why latency became errors (T03)

**Expectation:** 200 ms of DB latency would slow responses but keep HTTP 200.
**Observed:** 24 of 141 requests returned HTTP 503.

**Root cause:** the app opens a new PostgreSQL connection on every request. Setting up a connection takes several round trips (TCP handshake, TLS and authentication exchange, then the query), and FIS adds the delay to **each** round trip. The 200 ms therefore grew to **1.2–2.0 s** in total. Whenever that passed the 2 s connect timeout, the app correctly failed fast with a 503. ALB metrics confirmed the 5XXs came *from the target* and were not load-balancer or TLS errors.

**Recommendation:** use a connection pool, which keeps the cost of the delay close to one round trip. Tune the connect timeout separately from the request deadline.

### 9.2 Testing credential loss without native FIS support (T09, T10)

FIS has no built-in action to remove IAM permissions. I wrote a **custom SSM Automation document** that FIS starts through `aws:ssm:start-automation-execution`:

```yaml
mainSteps:
  - name: attachDeny      # iam:PutRolePolicy: Deny secretsmanager:GetSecretValue
  - name: hold            # aws:sleep for HoldDuration (e.g. PT5M)
  - name: removeDeny      # iam:DeleteRolePolicy: automatic cleanup
```

Targeting different roles separated two different failure modes:

- **Task role (T09):** running tasks kept serving traffic using the last good credential.
- **Execution role (T10):** ECS correctly refused to start new tasks that could not load their secret. The task that was already running absorbed all traffic.

### 9.3 Graceful degradation by design (T11–T14)

Because Redis is treated as an optional dependency, all four Redis fault types (kill, latency, blackhole, replacement) produced **zero failed requests**. Creating a new client per request means every request resolves Cloud Map DNS again, so the app moved to the replacement Redis task in **34 s with no restart**.

### 9.4 Reporting a negative result: T07

T07 tried to prove that a *new* task could start while the database was failing over. The difficulty comes from how RDS works: **a Multi-AZ database does not accept connections while a failover is in progress.** RDS moves the endpoint's DNS record to the promoted standby, and until that finishes the endpoint refuses connections ([AWS documentation](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/Concepts.MultiAZ.Failover.html)). The scenario can only happen if the new task boots inside that short window. I scheduled both actions at experiment start and then compared timestamps:

| Event | Time (UTC+8) |
|---|---|
| RDS failover start | 06:04:33.029 |
| RDS failover complete | 06:05:07.981 (34.95 s total) |
| Replacement Gunicorn starts | 06:05:21, **about 13 s after completion** |

The existing tasks recovered as expected, but the scenario I set out to test (a startup *during* the failover) did not happen. I therefore recorded **PARTIAL** rather than PASS, documented the gap, and prepared a revised template and capture helper for a rerun. FIS starting two actions at the same moment does not guarantee their *effects* overlap, and only timestamps can show whether they did.

---

## 10. Phase 3: application-level fault lab

Infrastructure faults cannot test code paths such as exception handling. I designed and built a separate lab that injects faults **inside the application**, controlled at runtime:

```mermaid
flowchart LR
    FIS[FIS experiment] --> Auto[Custom SSM Automation<br/>Publish → Hold → Disable]
    Auto --> Param[Parameter Store<br/>fault switch]
    Param -. polled by workers every 2 s .-> App[ECS app tasks]
    App --> Logs[Structured logs<br/>+ request IDs]
```

**What I built (local, with Docker Compose):**

- 2 app instances × 2 Gunicorn workers each, plus PostgreSQL and Redis containers.
- Fault hooks for a **simulated DB-operation exception** and an **interruptible processing delay**, targeted at an exact task and a fraction of requests.
- Safety controls: faults are off by default; each enable expires after at most 120 s; workers reject config older than 5 s; any read or validation error disables the fault immediately; the operator can disable at any time; and file locks prevent overlapping runs.
- Structured worker and request logs, request-ID headers, a capture tool and an analyzer.

**Verification: automated test suite (27 tests).** They cover malformed, expired and future-dated controls; monotonic expiry across a wall-clock rollback; exact-task isolation; keeping the health endpoint separate from faults; propagation across real Gunicorn workers; and ownership-aware disable. I also confirmed the original application stayed untouched by checking its SHA-256 hash.

The AWS rollout (ECS service, Parameter Store switch, Automation document, IAM roles, FIS templates) is built as a console kit and documented; running it on AWS is the next step. See [ARCHITECTURE.md](ARCHITECTURE.md#4-phase-3-application-level-fault-lab).

---

## 11. Safety, security and guardrails

| Guardrail | Implementation |
|---|---|
| Automatic abort | A CloudWatch alarm `fis-ecs-app-down` (healthy hosts < 1 for 3 minutes) is attached to every template as a stop condition |
| Limited blast radius | Tag-based targets, `COUNT(1)` selection, one dependency faulted per experiment, fixed durations |
| Least privilege | 5 separate IAM roles: execution, task, managed-instance, FIS experiment and automation |
| Self-cleaning faults | The IAM deny is always removed by the Automation's final step; FIS network and CPU faults end when their duration ends |
| No exposure | Internal ALB reachable only over VPN; private subnets; Secrets Manager reached through a VPC endpoint; no SSH |
| Audit trail | FIS experiment logs in CloudWatch Logs; every mutating API call recorded in CloudTrail |
| Change discipline | Templates kept as JSON files; no CloudShell file uploads, only visible read-only CLI commands for evidence |

---

## 12. Tooling and automation I built

| Tool | Purpose |
|---|---|
| [`fis-templates/*.json`](../phase-2-ecs-rds-redis/fis-templates/) | 13 experiment templates plus rerun variants |
| `iam/*.json`, `create-roles.sh` | Least-privilege role and policy definitions, plus a provisioning script |
| [`ssm/fis-ecs-deny-secret.yaml`](../phase-2-ecs-rds-redis/ssm/fis-ecs-deny-secret.yaml) | Custom Automation runbook for IAM-deny fault injection |
| `task-definitions/*.json` | Fargate task definitions with FIS fault injection and SSM sidecar enabled |
| `status-loop.sh` / `.ps1` | Cross-platform probe that logs status, latency and the answering task each second |
| `t07-capture.sh` | Evidence capture isolated in its own process group that refuses to overwrite a transcript |
| `create-templates.ps1` | Bulk creation of FIS templates |
| [Terraform modules (Phase 1)](../phase-1-ec2-terraform/) | EC2, IAM, CloudWatch, FIS templates and outputs, provisioned as code |

---

## 13. Recommendations for production use

1. **Start small:** run in staging first, then in production with the smallest scope (`COUNT(1)`), and widen only after the results are understood.
2. **Use stop conditions that reflect user impact,** such as error rate and p99 latency, in addition to host health.
3. **Keep templates as code:** version-controlled, peer-reviewed, and reused as a shared library.
4. **Run experiments during staffed hours** with on-call informed, a runbook, and a named person who can abort.
5. **Run on a schedule and in CI/CD,** re-running experiments after major releases or infrastructure changes.
6. **Add larger scenarios over time,** such as AZ loss and combined faults from the FIS scenario library.
7. **Fix the specific findings:** add DB connection pooling (T03), and rerun T07 with correlated startup timestamps.

---

## 14. Skills demonstrated

- **Site reliability and chaos engineering:** hypothesis-driven experiments, blast-radius control, stop conditions, recovery measurement
- **AWS architecture:** Multi-AZ design across ECS Fargate, RDS, ALB, Cloud Map, VPC endpoints, IAM and Secrets Manager
- **Infrastructure as code:** Terraform, plus declarative FIS, IAM, ECS and SSM definitions
- **Observability:** CloudWatch metrics, alarms and logs, CloudTrail forensics, correlating events to the millisecond
- **Root-cause analysis:** turning a failed expectation (T03) into a concrete architectural recommendation
- **Security:** least privilege, private networking, safe handling of secrets during fault tests
- **Software engineering:** Python/Flask service design for resilience, multi-worker fault control, automated testing
- **Technical communication:** standardized runbooks, per-test evidence reports, an executive summary, and strict verdicts

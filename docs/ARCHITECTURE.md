# Architecture

This document describes the architecture of each phase of the AWS Fault Injection Service (FIS) resilience program: the workload under test, the experiment control plane that injects faults, and the guardrails and evidence paths around them.

All diagrams except the Phase 2 overview are written in Mermaid and render directly on GitHub. Account IDs, hostnames and resource IDs are removed; see [REDACTION.md](REDACTION.md).

## Contents

1. [Program overview](#1-program-overview)
2. [Phase 1: EC2 baseline (Terraform)](#2-phase-1-ec2-baseline-terraform)
3. [Phase 2: ECS, RDS and Redis platform](#3-phase-2-ecs-rds-and-redis-platform)
4. [Phase 3: application-level fault lab](#4-phase-3-application-level-fault-lab)
5. [Cross-cutting design: guardrails, IAM and evidence](#5-cross-cutting-design-guardrails-iam-and-evidence)
6. [Design decisions and trade-offs](#6-design-decisions-and-trade-offs)

---

## 1. Program overview

The program moved from a simple workload to a production-style platform, then into the application code itself. Each phase reused the method of the one before it: a stated hypothesis, a stop condition, continuous probing and evidence from both the client and AWS.

```mermaid
flowchart LR
    P1["Phase 1<br/>EC2 + Docker nginx<br/>Terraform<br/><b>Learn FIS mechanics</b>"]
    P2["Phase 2<br/>ECS Fargate + RDS Multi-AZ<br/>+ Redis + Secrets Manager<br/><b>Infrastructure faults</b>"]
    P3["Phase 3<br/>Fault hooks inside the app<br/>FIS → SSM → Parameter Store<br/><b>Code-level faults</b>"]
    P1 --> P2 --> P3
```

| Phase | Layer faulted | FIS mechanism | Faults |
|---|---|---|---|
| 1 | Host and process | SSM Run Command, EC2 stop/reboot | 4 |
| 2 | Containers, network, database, cache, credentials | Native ECS and RDS actions, plus a custom SSM Automation document | 14 test cases in 13 experiments |
| 3 | Application code paths | FIS starts an SSM Automation that sets a runtime fault switch | 2 fault types, with safety tests |

---

## 2. Phase 1: EC2 baseline (Terraform)

**Purpose:** learn how FIS behaves (actions, stop conditions, experiment states) on a workload that is quick to rebuild.

```mermaid
flowchart TB
    subgraph Operator["Operator (private access)"]
        Probe["curl /healthz"]
        TF["Terraform"]
    end

    subgraph AWS["AWS Region"]
        subgraph VPC["VPC"]
            SG["Security group<br/>inbound HTTPS from private network only"]
            subgraph EC2["EC2 instance · Linux · IMDSv2"]
                Nginx["Docker: nginx<br/>--restart always<br/>self-signed TLS :443"]
                Health["systemd health publisher<br/>publishes health metric"]
                Stress["CPU stress script"]
                Agent["SSM Agent"]
            end
        end
        CW["CloudWatch<br/>health metric<br/>+ health alarm"]
        FIS["AWS FIS<br/>4 experiment templates"]
        SSM["Systems Manager<br/>Run Command / Session Manager"]
        ALB["ALB + Auto Scaling Group<br/>(multi-node tests)"]
    end

    TF -. provisions .-> EC2
    TF -. provisions .-> FIS
    TF -. provisions .-> CW
    Probe --> SG --> Nginx
    Health --> CW
    CW -- stop condition --> FIS
    FIS -- "aws:ssm:send-command<br/>pkill -9 / CPU stress" --> SSM --> Agent
    FIS -- "aws:ec2:reboot / stop-instances" --> EC2
    ALB --> Nginx
```

| Template | FIS action | What it proves |
|---|---|---|
| `kill_nginx` | `aws:ssm:send-command` → `pkill -9 -x nginx` | Docker's restart policy recovers a crashed process. `docker stop` would not work here: Docker treats it as intentional and does not restart the container. |
| `cpu_load` | `aws:ssm:send-command` → CPU stress script | The app stays responsive at about 100% CPU. |
| `reboot_instance` | `aws:ec2:reboot-instances` | Docker and the health publisher come back after a reboot. |
| `stop_instance` | `aws:ec2:stop-instances` | With one node stopped the ALB routes around it; with both stopped the ASG replaces them. |

**Design details**

- No inbound internet access. The public IP is used for outbound traffic only, there is no SSH key pair, and shell access goes through SSM Session Manager.
- The alarm needs **consecutive** unhealthy datapoints before it fires. A fast self-heal therefore lets the experiment *complete*, and a completed run is itself evidence of recovery.
- `treat_missing_data = notBreaching` keeps a deliberate full stop from firing the alarm by mistake.

Source: [`phase-1-ec2-terraform/`](../phase-1-ec2-terraform/)

---

## 3. Phase 2: ECS, RDS and Redis platform

### 3.1 Workload topology

![Phase 2 AWS architecture](assets/fis-ecs-architecture.svg)

*Application infrastructure (left) and experiment infrastructure (right). Also available as a [PNG](assets/fis-ecs-architecture.png); the SVG can be opened and edited in draw.io.*

```mermaid
flowchart TB
    User["Client on private network<br/>probe: GET /status every ~1 s"]

    subgraph VPC["VPC · 2 Availability Zones"]
        ALB["Internal ALB<br/>HTTPS 443<br/>health check /health"]

        subgraph AZA["AZ A · private subnet"]
            AppA["App task<br/>Flask + Gunicorn<br/>+ SSM Agent sidecar"]
            Redis["Redis task<br/>cache container"]
            DBP[("RDS PostgreSQL<br/>primary")]
        end
        subgraph AZB["AZ B · private subnet"]
            AppB["App task<br/>Flask + Gunicorn<br/>+ SSM Agent sidecar"]
            DBS[("RDS PostgreSQL<br/>standby")]
        end

        CM["Cloud Map<br/>private DNS name"]
        VPCE["Secrets Manager<br/>interface endpoint"]
        NAT["NAT gateway"]
    end

    SM["Secrets Manager<br/>DB password"]
    ECR["ECR<br/>app image"]

    User -- 443 --> ALB
    ALB -- 8080 --> AppA & AppB
    AppA & AppB -- "6379 via DNS" --> CM -.-> Redis
    AppA & AppB -- 5432 --> DBP
    DBP -. "Multi-AZ sync" .-> DBS
    AppA & AppB -- 443 --> VPCE --> SM
    AppA & AppB -. image pull .-> NAT -.-> ECR
```

| Component | Configuration | Role in resilience |
|---|---|---|
| Internal ALB | HTTPS 443, reachable only over VPN | Routes only to healthy tasks. `/health` does not touch dependencies, so a DB fault does not drain the whole fleet. |
| ECS app service | 2 Fargate tasks (0.5 vCPU / 1 GB), Gunicorn with 2 workers × 4 threads | Replaces stopped tasks. Both tasks serve traffic. |
| RDS PostgreSQL | Multi-AZ DB instance | Fails over to the standby in the other AZ. |
| Redis service | 1 ECS task, found through Cloud Map | Optional cache. The app reports `degraded` but keeps serving without it. |
| Secrets Manager | Through a VPC interface endpoint | Supplies the DB password at startup, with a background refresh that keeps the last good value. |
| SSM Agent sidecar | `essential: false` | Lets FIS inject CPU and network faults into the task. A sidecar failure cannot stop the app. |

**FIS-specific task settings:** `enableFaultInjection: true` and `pidMode: task` on the app task definition ([`task-definitions/fis-ecs-app.json`](../phase-2-ecs-rds-redis/task-definitions/fis-ecs-app.json)).

### 3.2 Application design for observability

```mermaid
flowchart LR
    Req["GET /status"] --> DB{"New PostgreSQL connection<br/>SELECT 1 · 2 s timeout"}
    Req --> RC{"New Redis client<br/>PING · 2 s timeout"}
    DB -- ok --> S1
    DB -- fail --> S3["HTTP 503<br/>state=unhealthy, db=down"]
    RC -- ok --> S1["HTTP 200<br/>state=healthy"]
    RC -- fail --> S2["HTTP 200<br/>state=degraded"]
    Bg["Background thread<br/>re-read secret every 30 s<br/>keep last good value"] -.-> DB
```

Every response includes `db_ms`, `redis_ms` and the ECS task ARN, so each probe line shows which dependency was affected, by how much, and on which task. A new connection per request means the app needs no restart after a failover or a Redis replacement.

### 3.3 Fault-injection control plane

```mermaid
flowchart LR
    Alarm["CloudWatch alarm<br/>healthy targets below threshold"] -- stop condition --> FIS

    FIS["AWS FIS<br/>experiment templates<br/>dedicated FIS role"]

    FIS -- "aws:ecs:stop-task" --> Tasks["App / Redis tasks"]
    FIS -- "aws:ecs:task-cpu-stress<br/>aws:ecs:task-network-latency<br/>aws:ecs:task-network-blackhole-port" --> Sidecar["SSM Agent sidecar<br/>in each app task"]
    FIS -- "aws:rds:reboot-db-instances<br/>(forceFailover)" --> RDS[("RDS Multi-AZ")]
    FIS -- "aws:ssm:start-automation-execution" --> Auto["SSM Automation<br/>temporary IAM deny"]
    Auto -- "PutRolePolicy / DeleteRolePolicy" --> IAM["IAM role<br/>task role or execution role"]

    FIS -- experiment log --> Logs["CloudWatch Logs<br/>experiment log group"]
```

| Method | FIS action | Tests |
|---|---|---|
| Stop an ECS task | `aws:ecs:stop-task` | T01, T07, T10, T11/T12 |
| CPU stress inside tasks | `aws:ecs:task-cpu-stress` | T02 |
| Latency to one dependency | `aws:ecs:task-network-latency` (scoped with `sources`) | T03 (DB), T13 (Redis) |
| Block one port | `aws:ecs:task-network-blackhole-port` | T04 (5432), T08 (443), T14 (6379) |
| Reboot or fail over RDS | `aws:rds:reboot-db-instances` | T05, T06, T07 |
| Temporary IAM deny | `aws:ssm:start-automation-execution` | T09, T10 |

### 3.4 Credential-loss injection (T09 and T10)

FIS has no native action for removing IAM permissions, so a custom Automation document ([`ssm/fis-ecs-deny-secret.yaml`](../phase-2-ecs-rds-redis/ssm/fis-ecs-deny-secret.yaml)) adds the deny and then removes it.

```mermaid
sequenceDiagram
    autonumber
    participant FIS as AWS FIS
    participant SSM as SSM Automation
    participant IAM as IAM role
    participant App as Running app tasks
    participant ECS as ECS (new task start)

    FIS->>SSM: start-automation-execution (RoleName, HoldDuration)
    SSM->>IAM: PutRolePolicy: Deny secretsmanager:GetSecretValue
    alt T09: task role denied
        App->>App: background refresh → AccessDenied
        App->>App: keep last good password → HTTP 200 continues
    else T10: execution role denied
        FIS->>ECS: stop-task (one app task)
        ECS--xECS: replacement cannot load secret → start fails
        Note over App: surviving task serves all traffic
    end
    SSM->>SSM: aws:sleep HoldDuration
    SSM->>IAM: DeleteRolePolicy (cleanup)
    ECS->>ECS: replacement starts once access returns
```

The task role (T09) and the execution role (T10) are faulted separately, which separates two failure modes: secret access *at runtime* and *at task startup*.

### 3.5 Measurement path

```mermaid
flowchart LR
    Probe["Probe script<br/>1 req/s via ALB"] --> Log["Probe transcript<br/>timestamp · JSON · HTTP code · latency"]
    FISrec["FIS experiment record"] --> Verdict
    ECSev["ECS service events"] --> Verdict
    RDSev["RDS events"] --> Verdict
    CWm["CloudWatch metrics<br/>HealthyHostCount, 5XX, CPU"] --> Verdict
    CT["CloudTrail<br/>StopTask, RebootDBInstance,<br/>GetSecretValue, Put/DeleteRolePolicy"] --> Verdict
    Log --> Verdict["Verdict<br/>PASS · PASS with observations · PARTIAL"]
```

Every verdict needs at least two independent sources: the client-side probe log plus records on the AWS side. An FIS experiment reaching *Completed* is never treated as a pass on its own.

Source: [`phase-2-ecs-rds-redis/`](../phase-2-ecs-rds-redis/) · Build guide: [`RUNBOOK.md`](../phase-2-ecs-rds-redis/RUNBOOK.md)

---

## 4. Phase 3: application-level fault lab

**Purpose:** infrastructure faults cannot test code paths such as exception handling or slow business logic. Phase 3 adds fault hooks **inside the application**, switched on at runtime, which lets FIS trigger code-level faults on one chosen task for a chosen share of requests.

### 4.1 AWS design (minimal POC)

```mermaid
flowchart LR
    FIS["AWS FIS<br/>code-fault template<br/>no resource targets"] -- "aws:ssm:start-automation-execution" --> Auto

    subgraph Auto["SSM Automation · fault control"]
        direction TB
        Pub["1. Publish<br/>pick target task, refuse if a run is active,<br/>write switch with expiry ≤ 120 s"]
        Hold["2. Hold<br/>aws:sleep"]
        Dis["3. Disable<br/>only if this run owns the switch"]
        Pub --> Hold --> Dis
    end

    Auto --> Param["Parameter Store<br/>fault switch parameter"]

    subgraph Cluster["Isolated ECS cluster · 2 Fargate tasks"]
        direction TB
        subgraph T1["Task 1 (target)"]
            W1["Gunicorn workers<br/>poll switch every 2 s"]
            Side1["PostgreSQL + Redis sidecars<br/>probe sidecar"]
        end
        subgraph T2["Task 2 (control)"]
            W2["Gunicorn workers"]
            Side2["PostgreSQL + Redis sidecars<br/>probe sidecar"]
        end
    end

    Param -. polled .-> W1 & W2
    W1 --> CWL["CloudWatch Logs<br/>config_applied / config_disabled<br/>per-request records"]
    W2 --> CWL
```

| Choice | Reason |
|---|---|
| Parameter Store as the fault switch | Free, readable by every worker, and versioned, so the parameter history is evidence in itself. |
| DB and Redis as in-task sidecars | The fault is in code, so a managed RDS would add cost without adding signal. |
| Probe sidecar per task | Each task records its own results with no ALB or VPN. Comparing the target and control tasks shows the blast radius. |
| Task identity from the ECS metadata endpoint (v4) | If the identity is missing, injection stays disabled. Only ARNs in the lab cluster are accepted, so other clusters can never be targeted. |

### 4.2 Fault lifecycle and safety layers

```mermaid
sequenceDiagram
    autonumber
    participant FIS as AWS FIS
    participant Auto as SSM Automation
    participant PS as Parameter Store
    participant W as App worker (target task)
    participant C as App worker (other task)

    FIS->>Auto: start (Fault, Percentage, DurationSeconds)
    Auto->>PS: Publish {target, fault, %, expiresAt, runId}
    loop every 2 s
        W->>PS: GetParameter (1 s timeout, no retries)
        C->>PS: GetParameter
    end
    W->>W: config_applied → inject on N% of /status
    C->>C: not targeted → no injection
    Auto->>Auto: Hold (aws:sleep)
    alt normal end
        Auto->>PS: Disable (owner check)
    else FIS stopped / step failed
        Auto->>PS: onCancel / onFailure → Disable
    end
    W->>W: config_disabled
    Note over W: Fallback: the worker stops injecting at expiresAt (≤ 120 s)<br/>even if Disable never runs. Read errors or config older<br/>than 5 s also disable injection immediately.
```

Supported faults:

| Fault | Effect |
|---|---|
| `db_operation_exception` | Raises a simulated DB error on selected requests, which return HTTP 503. The real DB is not contacted on those requests. |
| `processing_delay` | Adds an interruptible wait, logged separately from DB and Redis timings. |

### 4.3 Local lab (Docker Compose)

```mermaid
flowchart LR
    Op["Operator<br/>control CLI enable / disable"] --> File[("Control volume<br/>file + lock")]
    Cap["Capture tool<br/>finite request capture"] --> A & B
    subgraph Compose["Docker Compose"]
        A["app instance A<br/>2 workers"]
        B["app instance B<br/>2 workers"]
        DB[("PostgreSQL")]
        R[("Redis")]
    end
    File -. polled .-> A & B
    A & B --> DB & R
    Cap --> An["Analyzer<br/>HTTP census per task"]
```

The local lab checks the hooks, the worker propagation and the safety rules before any AWS resources exist. The 27 automated tests cover malformed, expired and future-dated controls; expiry that survives a wall-clock rollback; exact-task isolation; the health endpoint staying separate from faults; propagation across real Gunicorn workers; and disable that respects run ownership.

Source: [`phase-3-application-fault-lab/`](../phase-3-application-fault-lab/) · Status: built and tested; AWS console kit prepared, AWS experiments not yet run.

---

## 5. Cross-cutting design: guardrails, IAM and evidence

### 5.1 Guardrails

| Guardrail | Implementation |
|---|---|
| Automatic abort | A CloudWatch alarm is attached as a stop condition to every template |
| Limited blast radius | Tag-based targets, `COUNT(1)` selection, one dependency per experiment, fixed durations |
| Self-cleaning faults | Network and CPU faults end with their action. IAM deny and code faults are removed by the Automation's final step, with `onFailure` and `onCancel` routed to cleanup. |
| Defense in depth (Phase 3) | Fault expiry ≤ 120 s inside the app, a check on config age, an allow-list of cluster ARNs, and disabled-by-default controls |
| No exposure | Private subnets, internal ALB over VPN only, VPC endpoint for Secrets Manager, no SSH |
| Audit trail | FIS experiment logging to CloudWatch Logs; CloudTrail for every API call that changes state |

### 5.2 IAM roles (Phase 2)

```mermaid
flowchart LR
    FISsvc(["fis.amazonaws.com"]) --> RExp["FIS experiment role<br/>run FIS actions, start Automation,<br/>pass Automation role, write logs"]
    SSMsvc(["ssm.amazonaws.com"]) --> RAuto["Automation role<br/>add/remove inline deny on<br/>the two app roles only"]
    SSMsvc --> RMI["Managed-instance role<br/>SSM sidecar registration"]
    ECSsvc(["ecs-tasks.amazonaws.com"]) --> RExec["Task execution role<br/>pull image, write logs,<br/>read DB secret at startup"]
    ECSsvc --> RTask["Task role<br/>read DB secret at runtime,<br/>register sidecar"]
    RExp -. PassRole .-> RAuto
    RAuto -. temporary deny .-> RTask & RExec
```

Each role is scoped to named lab resources. The Automation role can change only the two app roles, and only by adding or removing an inline policy.

---

## 6. Design decisions and trade-offs

| Decision | Alternative | Why |
|---|---|---|
| Managed RDS Multi-AZ (Phase 2) | PostgreSQL in a container | Reboot and failover tests (T05–T07) need managed RDS. |
| New DB connection per request | Connection pool | Recovery with no restart and direct latency measurement. **Trade-off found in T03:** each round trip in connection setup receives the injected delay, so a pool is the production recommendation. |
| Redis treated as optional | Redis required | Every Redis fault (T11–T14) caused no failed requests. |
| `/health` separate from `/status` | Single endpoint | Dependency faults do not drain the ALB target group. |
| SSM Agent sidecar marked non-essential | Essential sidecar | A failure in the fault tooling cannot take the app down. |
| Custom SSM Automation for IAM and code faults | None available in FIS | Extends FIS to fault classes it does not support natively, with cleanup guaranteed. |
| Strict verdict scale (PASS / PASS with observations / PARTIAL) | Pass or fail on experiment state | T07 is reported as PARTIAL, backed by millisecond timestamps, rather than counted as a pass. |

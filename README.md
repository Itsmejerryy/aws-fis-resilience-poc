# Chaos Engineering on AWS with Fault Injection Service

A proof of concept that tests how a containerized AWS application behaves when its infrastructure fails. It uses **AWS Fault Injection Service (FIS)** to inject controlled, reversible faults, measures the effect on users while each fault is active, and backs every verdict with evidence.

| | |
|---|---|
| **Platform** | Amazon ECS on Fargate · RDS PostgreSQL Multi-AZ · Redis · Secrets Manager · internal ALB · 2 Availability Zones |
| **Scope** | 3 phases · 18 fault scenarios · 13 FIS experiment templates on the main platform |
| **Outcome** | 12 of 13 platform experiments passed; 1 was reported as PARTIAL, with its root cause and timing documented |
| **Built with** | AWS FIS, SSM Automation, Terraform, Python (Flask, Gunicorn), Bash, PowerShell |

> Account IDs, hostnames and client-specific material are redacted. See [docs/REDACTION.md](docs/REDACTION.md).

---

## What this demonstrates

- **Injecting realistic faults safely:** killed tasks, CPU saturation, network latency and blackholes, RDS reboot and Multi-AZ failover, cache loss, and IAM credential denial, each under a CloudWatch stop condition with a limited blast radius.
- **Measured recovery:** the app recovered from an RDS reboot in **under 10 s** and from a forced Multi-AZ failover in **under 14 s**, with no restart. Every Redis fault and every secret-access fault produced **zero failed requests**.
- **Extending FIS beyond its built-in actions:** custom SSM Automation documents inject IAM permission loss and application-code faults, with cleanup guaranteed on failure or cancel.
- **Root-cause analysis:** 200 ms of injected DB latency produced HTTP 503s. The cause was the injected delay compounding on every round trip of connection setup, which leads to a connection-pooling recommendation.
- **Strict verdicts:** T07 is reported as PARTIAL because RDS event timestamps showed that the scenario under test (a task starting *during* a failover) did not occur.

## Architecture

![Phase 2 architecture](docs/assets/fis-ecs-architecture.svg)

```mermaid
flowchart LR
    Alarm["CloudWatch alarm<br/>(stop condition)"] --> FIS["AWS FIS"]
    FIS -- "stop-task · cpu-stress ·<br/>network latency / blackhole" --> ECS["ECS Fargate tasks<br/>+ SSM Agent sidecar"]
    FIS -- "reboot / forceFailover" --> RDS[("RDS Multi-AZ")]
    FIS -- "start-automation-execution" --> SSM["SSM Automation"]
    SSM -- "temporary IAM deny" --> IAM["IAM roles"]
    SSM -- "runtime fault switch" --> PS["Parameter Store"] -.-> ECS
```

Full diagrams for each phase, including topology, control plane, IAM, sequence flows and design trade-offs, are in **[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)**.

## Results at a glance

| # | Fault | FIS action | Result | Verdict |
|---|---|---|---|---|
| T01 | Kill 1 of 2 app tasks | `ecs:stop-task` | Surviving task served all traffic; ECS restored capacity in 1–2 min | PASS |
| T02 | 80% CPU on both tasks, 5 min | `ecs:task-cpu-stress` | 100% HTTP 200; worst latency 1.86 s | PASS |
| T03 | +200 ms DB latency | `ecs:task-network-latency` | 24 of 141 requests returned a fast 503 (no hangs); recovered in 22 s | PASS w/ obs. |
| T04 | Blackhole DB port 5432 | `ecs:task-network-blackhole-port` | Clear 503s, no hangs; recovered 25 s after the block | PASS |
| T05 | RDS reboot | `rds:reboot-db-instances` | 6 of 146 requests returned 503; recovered in < 10 s | PASS w/ obs. |
| T06 | Forced Multi-AZ failover | `rds:reboot-db-instances` | 8 of 148 requests returned 503; recovered in < 14 s | PASS w/ obs. |
| T07 | Failover + new task start | RDS + `ecs:stop-task` | Existing tasks recovered; replacement started after the failover had finished | **PARTIAL** |
| T08 | Secrets Manager unreachable | blackhole 443 | 157 of 157 HTTP 200 | PASS w/ obs. |
| T09 | IAM deny, running tasks | SSM Automation | 297 of 297 HTTP 200 using the cached credential | PASS w/ obs. |
| T10 | IAM deny at task startup | SSM Automation + stop-task | New tasks blocked; survivor served 399 of 399 | PASS w/ obs. |
| T11/12 | Kill the only Redis task | `ecs:stop-task` | 538 of 538 HTTP 200 (degraded); reconnected in 34 s | PASS |
| T13 | +200 ms Redis latency | `ecs:task-network-latency` | 361 of 361 HTTP 200 | PASS |
| T14 | Blackhole Redis port 6379 | `ecs:task-network-blackhole-port` | 204 of 204 HTTP 200 | PASS w/ obs. |

Method, evidence for each test and findings: **[docs/CASE-STUDY.md](docs/CASE-STUDY.md)**.

## Repository layout

```
.
├── docs/
│   ├── ARCHITECTURE.md          Architecture of all three phases (Mermaid + diagram)
│   ├── CASE-STUDY.md            Method, results, evidence and findings
│   ├── REDACTION.md             What was removed and the placeholder conventions
│   └── assets/                  Phase 2 architecture diagram (PNG + editable SVG)
├── phase-1-ec2-terraform/       EC2 + Docker baseline, fully provisioned with Terraform
├── phase-2-ecs-rds-redis/       ECS / RDS / Redis platform kit
│   ├── RUNBOOK.md               Step-by-step build and test procedure
│   ├── app/                     Flask test application + Dockerfile
│   ├── fis-templates/           13 FIS experiment templates (+ rerun variant)
│   ├── iam/                     5 least-privilege roles (trust + inline policies)
│   ├── ssm/                     Custom Automation: temporary IAM deny
│   ├── task-definitions/        Fargate task definitions (FIS-enabled, SSM sidecar)
│   ├── cloudwatch/              Stop-condition alarm
│   └── scripts/                 Probe loops, role/template creation, T07 capture
└── phase-3-application-fault-lab/
    ├── app/                     Flask app with runtime fault hooks
    ├── infrastructure/          SSM Automation source + step logic
    ├── kit/                     Console kit: IAM, FIS template, task definition, SSM doc
    ├── local/                   Docker Compose lab
    ├── scripts/                 Control, capture, analyze, probe, AWS operator scripts
    └── tests/                   Automated test suite
```

## Running it yourself

| Phase | Start here | Notes |
|---|---|---|
| 1 | [phase-1-ec2-terraform/README.md](phase-1-ec2-terraform/README.md) | `terraform apply`; about $1 of FIS usage per full cycle; destroy when finished |
| 2 | [phase-2-ecs-rds-redis/KIT-README.md](phase-2-ecs-rds-redis/KIT-README.md) → [RUNBOOK.md](phase-2-ecs-rds-redis/RUNBOOK.md) | Fill placeholders first; built through the console, with the CLI for templates |
| 3 | [phase-3-application-fault-lab/README.md](phase-3-application-fault-lab/README.md) | Runs locally in Docker Compose with no AWS needed; console kit for AWS |

> These kits create billable AWS resources (NAT gateway, RDS Multi-AZ, Fargate). Run them only in a non-production account you own, and tear everything down afterwards.

## Recommendations for production use of FIS

1. Start in staging, then use the smallest scope in production (`COUNT(1)`), and widen it only after the results are understood.
2. Use stop conditions that track user impact (error rate, p99 latency) as well as host health.
3. Keep experiment templates in version control and review changes like any other code.
4. Run experiments during staffed hours with a named person who can abort, then on a schedule and in CI/CD.
5. Grow from single faults to AZ-loss and combined scenarios.

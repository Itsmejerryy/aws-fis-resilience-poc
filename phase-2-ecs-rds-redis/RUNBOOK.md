# FIS resilience runbook: ECS, RDS and Redis

Manual console build and the 14 FIS tests. Region `ap-southeast-1`, two AZs. Prefix every resource with `fis-ecs-` so cleanup is easy.

---

## Table of Contents

0. [Design decisions](#0-design-decisions)
0.1 [Architecture diagram](#architecture-diagram)
1. [Security groups](#1-security-groups)
2. [Network egress](#2-network-egress)
3. [Database and secret](#3-database-and-secret)
4. [Build and push the image](#4-build-and-push-the-image)
5. [Certificate, target group and ALB](#5-certificate-target-group-and-alb)
6. [IAM roles](#6-iam-roles)
7. [ECS cluster and DNS namespace](#7-ecs-cluster-and-dns-namespace)
8. [Task definitions](#8-task-definitions)
9. [Services](#9-services)
10. [Baseline check (do not skip)](#10-baseline-check-do-not-skip)
11. [Alarm and stop condition](#11-alarm-and-stop-condition)
12. [SSM Automation document (tests 9 and 10)](#12-ssm-automation-document-tests-9-and-10)
13. [Experiment templates](#13-experiment-templates)
14. [Procedure for each test](#14-procedure-for-each-test)
15. [Evidence to keep per test](#15-evidence-to-keep-per-test)
16. [Suggested order and cleanup](#16-suggested-order-and-cleanup)

---

## 0. Design decisions

- **App:** the minimal Flask app (`app.py` plus `Dockerfile`) on Fargate, X86_64 so you avoid ARM image builds.
- **Database:** managed RDS PostgreSQL, Multi-AZ. A database running as a container cannot do tests 5 to 7 (reboot and failover), so those need managed RDS.
- **Redis:** stock `redis:7-alpine` as its own ECS service, found by DNS name `redis.fis.local` (Cloud Map).
- **Fault injection on ECS tasks** uses an SSM Agent sidecar container in the app task, not a FIS-specific agent. Correction: earlier I called it a FIS agent, which was wrong. Only the app task needs the sidecar. stop-task tests and the Redis tasks need nothing extra.
- **Networking:** tasks and RDS sit in private subnets. The ALB is internal and reached over your VPN.

---

## Architecture diagram

Traffic path, fault-injection targets and the components each test touches. Port labels show numbers only.

```mermaid
flowchart LR
    Client["VPN-connected client"]

    subgraph VPC["VPC"]
        subgraph PUB["Public subnet"]
            NAT["NAT gateway"]
        end

        subgraph AZA["AZ a — private subnets"]
            ALB["Internal ALB"]
            TG["App target group"]

            subgraph TASK1["ECS app task 1"]
                APP1["App container"]
                SSM1["SSM Agent sidecar"]
            end

            REDIS["Redis ECS task"]
            RDS1[("RDS PostgreSQL<br/>Primary")]
            EP1["Secrets Manager<br/>Interface endpoint"]
        end

        subgraph AZB["AZ b — private subnets"]
            subgraph TASK2["ECS app task 2"]
                APP2["App container"]
                SSM2["SSM Agent sidecar"]
            end
            RDS2[("RDS PostgreSQL<br/>Standby")]
            EP2["Secrets Manager<br/>Interface endpoint"]
        end

        CM["Cloud Map<br/>Redis service discovery"]
    end

    subgraph CTRL["Control plane"]
        FIS["AWS FIS"]
        SSMAUTO["SSM Automation<br/>Temporary secret-access denial"]
        CW["CloudWatch alarm<br/>FIS stop condition"]
        SM["Secrets Manager<br/>Database credentials"]
        ECR["ECR<br/>Application image"]
    end

    Client -->|443| ALB
    ALB --> TG
    TG -->|8080| APP1
    TG -->|8080| APP2
    APP1 -->|6379| REDIS
    APP2 -->|6379| REDIS
    APP1 -->|5432| RDS1
    APP2 -->|5432| RDS1
    RDS1 -.multi-AZ sync.-> RDS2
    APP1 -->|443| EP1
    APP2 -->|443| EP2
    EP1 -.-> SM
    EP2 -.-> SM
    APP1 & APP2 -.image pull, logs.-> NAT
    SSM1 & SSM2 -.register managed instance.-> NAT
    CM -.DNS discovery.-> REDIS

    FIS ==>|"T01/T07/T10: stop-task<br/>T02: cpu-stress<br/>T03/T04/T08/T13/T14: network latency+blackhole"| TASK1
    FIS ==>|"T11/T12: stop-task"| REDIS
    FIS ==>|"T05: reboot<br/>T06/T07: forceFailover"| RDS1
    FIS ==>|"T09/T10: start-automation"| SSMAUTO
    SSMAUTO -.->|"Deny secret access"| EP1
    CW -.stop condition.-> FIS
    TG -.HealthyHostCount metric.-> CW
```

**How to read it:** solid arrows show request traffic, dashed arrows show supporting flows, and bold arrows show FIS fault injections. Network faults use the SSM Agent sidecars in the app tasks. T03 and T13 target the database and Redis paths, respectively. Port labels are 443, 8080, 5432 and 6379.

---

## 1. Security groups

| Security group      | Inbound | Source                                        |
|---------------------|---------|-----------------------------------------------|
| `fis-ecs-alb`       | 443     | your existing VPN-restricted SG (reuse it on the ALB) |
| `fis-ecs-app`       | 8080    | `fis-ecs-alb`                                 |
| `fis-ecs-redis`     | 6379    | `fis-ecs-app`                                 |
| `fis-ecs-rds`       | 5432    | `fis-ecs-app`                                 |
| `fis-ecs-endpoints` | 443     | `fis-ecs-app`                                 |

Leave outbound as allow-all on the app and Redis groups.

---

## 2. Network egress

1. Create one NAT gateway in a public subnet and point the private route tables to it (`0.0.0.0/0`). This covers image pulls, ECR, logs and SSM with the least setup. Delete it after the POC.
2. VPC > Endpoints > create an interface endpoint for `com.amazonaws.ap-southeast-1.secretsmanager` in both private subnets, private DNS on, SG `fis-ecs-endpoints`. This is the path that tests 8 to 10 interrupt.

---

## 3. Database and secret

1. RDS > Create database > PostgreSQL, Multi-AZ DB instance, `db.t4g.micro`, gp3 20 GB.
2. Master username of your choice, and select **Manage master credentials in AWS Secrets Manager**. Note the secret ARN afterwards.
3. Initial database name: `appdb`. Public access: No. SG: `fis-ecs-rds`. DB subnet group: the two private subnets.
4. Wait for **Available**. Note the endpoint hostname and the primary AZ.

---

## 4. Build and push the image

1. ECR > create private repository `fis-ecs-app`.
2. On a machine with Docker, put `app.py` and the `Dockerfile` in one folder, then run:

```bash
aws ecr get-login-password --region ap-southeast-1 | docker login --username AWS --password-stdin <acct>.dkr.ecr.ap-southeast-1.amazonaws.com
docker build --platform linux/amd64 -t fis-ecs-app .
docker tag fis-ecs-app:latest <acct>.dkr.ecr.ap-southeast-1.amazonaws.com/fis-ecs-app:latest
docker push <acct>.dkr.ecr.ap-southeast-1.amazonaws.com/fis-ecs-app:latest
```

---

## 5. Certificate, target group and ALB

1. Create a self-signed cert and import it into ACM (certificate body and private key):

```bash
openssl req -x509 -newkey rsa:2048 -nodes -keyout key.pem -out cert.pem -days 30 -subj "/CN=fis-ecs.internal"
```

2. EC2 > Target groups > create `fis-ecs-tg`: target type IP, HTTP, port 8080, health check path `/health`, interval 10 s, timeout 5 s, healthy 2, unhealthy 2. **Do not register targets.**
3. Edit the target group attributes: deregistration delay 30 s, load balancing algorithm **Least outstanding requests**, stickiness off.
4. Create an internal Application Load Balancer `fis-ecs-alb` in both private subnets with the `fis-ecs-alb` SG. Listener HTTPS 443 with the ACM cert, forwarding to `fis-ecs-tg`.

---

## 6. IAM roles

| Role                     | Trusted by | Permissions                                                                                                   |
|--------------------------|------------|---------------------------------------------------------------------------------------------------------------|
| `fis-ecs-exec`           | ecs-tasks  | `AmazonECSTaskExecutionRolePolicy` plus inline `secretsmanager:GetSecretValue` on the DB secret ARN            |
| `fis-ecs-task`           | ecs-tasks  | Inline: `ssm:CreateActivation`, `ssm:AddTagsToResource`, `ssm:DeleteActivation`, `ssm:DeregisterManagedInstance`, `iam:PassRole` on `fis-ecs-managed-instance` |
| `fis-ecs-managed-instance` | ssm      | `AmazonSSMManagedInstanceCore`                                                                                |
| `fis-ecs-experiment`     | fis        | `AWSFaultInjectionSimulatorECSAccess`, `AWSFaultInjectionSimulatorRDSAccess`, `AWSFaultInjectionSimulatorSSMAccess`, plus inline `ssm:StartAutomationExecution` and `iam:PassRole` on `fis-ecs-automation` |
| `fis-ecs-automation`     | ssm        | Inline: `iam:PutRolePolicy` and `iam:DeleteRolePolicy` on `fis-ecs-task` and `fis-ecs-exec`                    |

The exact sidecar permissions are listed in the Requirements section of the AWS page *"Use the AWS FIS aws:ecs:task actions"*. Compare your `fis-ecs-task` policy against it before the first experiment.

---

## 7. ECS cluster and DNS namespace

1. Cloud Map > create a private DNS namespace `fis.local` in your VPC.
2. ECS > create cluster `fis-ecs-cluster`, Fargate only, Container Insights on.

---

## 8. Task definitions

**Redis:** family `fis-ecs-redis`, Fargate X86_64, 0.25 vCPU and 0.5 GB, execution role `fis-ecs-exec`, one container `redis` with image `redis:7-alpine`, port 6379, awslogs log group `/fis-ecs/redis`.

**App:** ECS > Task definitions > Create new task definition with JSON.

```json
{
  "family": "fis-ecs-app",
  "requiresCompatibilities": ["FARGATE"],
  "networkMode": "awsvpc",
  "cpu": "512",
  "memory": "1024",
  "pidMode": "task",
  "enableFaultInjection": true,
  "executionRoleArn": "<fis-ecs-exec ARN>",
  "taskRoleArn": "<fis-ecs-task ARN>",
  "containerDefinitions": [
    {
      "name": "app",
      "image": "<acct>.dkr.ecr.ap-southeast-1.amazonaws.com/fis-ecs-app:latest",
      "essential": true,
      "portMappings": [{ "containerPort": 8080 }],
      "environment": [
        { "name": "DB_HOST", "value": "<rds endpoint>" },
        { "name": "DB_NAME", "value": "appdb" },
        { "name": "DB_USER", "value": "<master username>" },
        { "name": "REDIS_HOST", "value": "redis.fis.local" }
      ],
      "secrets": [
        { "name": "DB_PASSWORD", "valueFrom": "<secret ARN>:password::" }
      ],
      "logConfiguration": {
        "logDriver": "awslogs",
        "options": {
          "awslogs-group": "/fis-ecs/app",
          "awslogs-region": "ap-southeast-1",
          "awslogs-stream-prefix": "app",
          "awslogs-create-group": "true"
        }
      }
    }
  ]
}
```

Then add the `ssm-agent` container from the AWS page above (copy its container definition, set `MANAGED_INSTANCE_ROLE_NAME` to `fis-ecs-managed-instance`). Set it to `essential: false` so a sidecar crash does not take the app task down and confuse your results. The `pidMode: task` and `enableFaultInjection: true` lines are what the network fault actions require.

---

## 9. Services

1. **Redis service:** cluster `fis-ecs-cluster`, Fargate, task definition `fis-ecs-redis`, desired 1, private subnets, SG `fis-ecs-redis`. Turn on service discovery: namespace `fis.local`, service name `redis`.
2. **App service:** task definition `fis-ecs-app`, desired 2, both private subnets, SG `fis-ecs-app`. Load balancing: existing ALB, container `app` 8080, target group `fis-ecs-tg`. Health check grace period 60 s. Public IP off.

---

## 10. Baseline check (do not skip)

1. Target group shows 2 healthy targets.
2. From a VPN-connected machine, `curl -sk https://<alb-dns>/status` returns `db: ok` and `redis: ok`, and the `task` field alternates between two values.
3. Systems Manager > Fleet Manager lists 2 managed instances for the app tasks. If not, the sidecar did not register and the CPU and network tests will fail.
4. Logs appear in `/fis-ecs/app` and `/fis-ecs/redis`.

---

## 11. Alarm and stop condition

CloudWatch > Alarms > create `fis-ecs-app-down`: `ApplicationELB` `HealthyHostCount` for `fis-ecs-tg` and the ALB, statistic Minimum, period 1 minute, below 1 for 3 of 3 datapoints. Use it as the stop condition on every template. Also create a log group `/fis-ecs/experiments` for experiment logs.

---

## 12. SSM Automation document (tests 9 and 10)

FIS has no built-in IAM deny action, so this document adds a temporary explicit deny and then removes it. Systems Manager > Documents > Create > Automation, name `fis-ecs-deny-secret`, YAML:

```yaml
schemaVersion: '0.3'
description: Temporarily deny secretsmanager:GetSecretValue on a role
assumeRole: '{{ AutomationAssumeRole }}'
parameters:
  AutomationAssumeRole:
    type: String
  RoleName:
    type: String
  HoldDuration:
    type: String
    default: PT5M
mainSteps:
  - name: attachDeny
    action: aws:executeAwsApi
    inputs:
      Service: iam
      Api: PutRolePolicy
      RoleName: '{{ RoleName }}'
      PolicyName: fis-ecs-deny-secret
      PolicyDocument: '{"Version":"2012-10-17","Statement":[{"Effect":"Deny","Action":"secretsmanager:GetSecretValue","Resource":"*"}]}'
  - name: hold
    action: aws:sleep
    inputs:
      Duration: '{{ HoldDuration }}'
  - name: removeDeny
    action: aws:executeAwsApi
    inputs:
      Service: iam
      Api: DeleteRolePolicy
      RoleName: '{{ RoleName }}'
      PolicyName: fis-ecs-deny-secret
```

If the automation is ever interrupted, the Deny stays. Delete the inline policy `fis-ecs-deny-secret` from the role by hand. IAM changes can take up to a minute to take effect.

---

## 13. Experiment templates

Common settings for every template: role `fis-ecs-experiment`, stop condition `fis-ecs-app-down`, logs to `/fis-ecs/experiments`, name `fis-ecs-tNN-...`.

Targets (create per template as needed):

- `app-tasks`: resource type `aws:ecs:task`, parameters cluster `fis-ecs-cluster` and service `app`, selection ALL (or COUNT 1 where noted).
- `redis-tasks`: same type, service `redis`, COUNT 1.
- `rds`: resource type `aws:rds:db`, select the DB instance.

For every `task-network-*` action on Fargate, set `useEcsFaultInjectionEndpoints` to `true`. Latency and blackhole actions cannot run in parallel on the same task.

| Test  | Template                  | Actions and key parameters                                                                                                                                              | Target                | What to confirm                                                                                                                  |
|-------|---------------------------|-------------------------------------------------------------------------------------------------------------------------------------------------------------------------|-----------------------|----------------------------------------------------------------------------------------------------------------------------------|
| 1     | `t01-kill-app-task`       | `aws:ecs:stop-task`                                                                                                                                                     | app-tasks, COUNT 1    | Other task keeps answering. Replacement turns healthy. Record time to healthy.                                                    |
| 2     | `t02-cpu-stress`          | `aws:ecs:task-cpu-stress`, duration PT5M, percent 80                                                                                                                     | app-tasks, ALL        | `/status` stays 200. Note the highest response time.                                                                              |
| 3     | `t03-db-slow`             | `aws:ecs:task-network-latency`, delay 200 ms, jitter 50 ms, sources = RDS endpoint hostname, PT5M                                                                        | app-tasks, ALL        | `db_ms` rises, status stays 200, no task leaves the target group.                                                                 |
| 4     | `t04-db-unreachable`      | `aws:ecs:task-network-blackhole-port`, port 5432, tcp, egress, PT5M                                                                                                      | app-tasks, ALL        | `/status` returns 503 with `db: down`. `/health` stays 200. Recovers on the next request after the fault ends.                    |
| 5     | `t05-rds-reboot`          | `aws:rds:reboot-db-instances`, forceFailover false                                                                                                                       | rds                   | DB down for a few minutes, then recovers with no app restart.                                                                     |
| 6     | `t06-rds-failover`        | `aws:rds:reboot-db-instances`, forceFailover true                                                                                                                        | rds                   | Same, and RDS events show the AZ changed. Record recovery time.                                                                   |
| 7     | `t07-failover-new-task`   | Rerun configuration (2026-11-23): forced RDS reboot/failover and `aws:ecs:stop-task` both at experiment start; no wait or `startAfter`. Verify actual overlap; concurrent scheduling does not guarantee it. | rds, app-tasks COUNT 1 | Replacement application starts and reaches healthy during the recorded failover interval; record first successful DB access separately. Preserve the literal connects-during-failover criterion when assessing timestamps. |
| 8     | `t08-secrets-unreachable` | `aws:ecs:task-network-blackhole-port`, port 443, tcp, egress, PT5M                                                                                                       | app-tasks, ALL        | Running tasks keep working (see caution below).                                                                                   |
| 9     | `t09-secret-denied`       | `aws:ssm:start-automation-execution`, document `fis-ecs-deny-secret`, parameters RoleName=`fis-ecs-task`, AutomationAssumeRole=`<fis-ecs-automation ARN>`                 | none                  | Running tasks unaffected.                                                                                                         |
| 10    | `t10-new-task-no-secret`  | Action A: automation with RoleName=`fis-ecs-exec`. Action B: `aws:fis:wait` PT60S. Action C: `aws:ecs:stop-task`, start after B                                          | app-tasks, COUNT 1    | Replacement fails with a clear secrets error in the ECS stopped-task reason. After the Deny is removed, the service starts a replacement. |
| 11, 12 | `t11-kill-redis`         | `aws:ecs:stop-task`                                                                                                                                                     | redis-tasks           | `/status` shows `redis: down`, `state: degraded`, HTTP 200. Redis returns to `ok` on its own with no app restart. Record time to `ok`. |
| 13    | `t13-redis-slow`          | `aws:ecs:task-network-latency`, delay 200 ms, jitter 50 ms, sources `redis.fis.local`, PT5M                                                                              | app-tasks, ALL        | `redis_ms` rises, status stays 200.                                                                                               |
| 14    | `t14-redis-unreachable`   | `aws:ecs:task-network-blackhole-port`, port 6379, tcp, egress, PT5M                                                                                                      | app-tasks, ALL        | `redis: down`, `state: degraded`, HTTP 200. Recovers after the fault ends.                                                        |

### Notes that change results

- Tests 11 and 12 share one template. Run it once and record both the degraded behavior and the reconnect time.
- Test 3: the app uses a 2 s connect timeout and a TLS handshake takes several round trips, so 200 ms is a safe start. Repeat at 500 ms to find where the app flips to `db: down`.
- Test 3 and 13: if the console rejects a hostname in `sources`, use the IP address instead. Keep the delay well below the ALB health check timeout (5 s), and never apply latency with no source filter, or the ALB health checks slow down too.
- Test 8: the SSM Agent sidecar also uses port 443 from the same task, so this is the test most likely to behave oddly. Run it with a short duration first (PT2M). The fault ends at its duration either way.
- Tests 8 and 9 are weak with the minimal app: it reads the secret only at task launch, so a running task never calls Secrets Manager. The expected result is simply no change. To make them meaningful, add a periodic runtime fetch to the app that keeps the last good value.
- Test 10: after the Deny is removed, ECS retries failed task launches with backoff. If no replacement starts within about 10 minutes, force a new deployment on the service.

---

## 14. Procedure for each test

1. On a VPN-connected machine, start the request loop and leave it running:

```bash
while true; do printf '%s ' "$(date -u +%FT%TZ)"; curl -sk -m 5 -w ' http=%{http_code} t=%{time_total}\n' https://<alb-dns>/status; sleep 1; done | tee tNN.log
```

2. Wait 60 seconds for a clean baseline.
3. Start the experiment and note the experiment ID and start time.
4. Watch: the loop output, target group healthy count, ECS service events, and `/fis-ecs/app` logs.
5. After the experiment ends, keep the loop running for 2 more minutes to capture recovery, then stop it.
6. Confirm the system is back to baseline (section 10) before the next test.

---

## 15. Evidence to keep per test

- The experiment ID, template JSON, and final state with each action's status.
- The loop log `tNN.log`, with the fault start and end times marked.
- Screenshots: target group healthy hosts, ECS service events, the CloudWatch graph for the stop-condition alarm.
- Relevant CloudTrail events: `StopTask`, `RebootDBInstance`, `PutRolePolicy` and `DeleteRolePolicy`.
- Application log excerpts from `/fis-ecs/app` covering the fault window.
- One result line: what failed, what recovered, and how long recovery took.

---

## 16. Suggested order and cleanup

**Order:** 1, 11, 2, 3, 13, 4, 14, 8, 9, 5, 6, 7, 10. This runs the lowest-impact tests first and leaves the IAM and RDS tests for last.

**Cleanup, in this order:** ECS services (desired 0, then delete), cluster, ALB and target group, disable deletion protection on `fis-ecs-db` then delete RDS (skip the final snapshot), NAT gateway and its elastic IP, Secrets Manager endpoint, ECR repository, Cloud Map namespace, CloudWatch log groups and alarm, FIS templates, then the IAM roles and the SSM document. The RDS Multi-AZ instance, NAT gateway, ALB and the endpoint are the main cost drivers while it is running.

---

*Converted from `FIS resilience runbook ECS, RDS and Redis.pdf` (11 pages) in this folder. Placeholder values like `<acct>`, `<rds endpoint>` and `<alb-dns>` are intentional — fill them in from your environment as you build.*

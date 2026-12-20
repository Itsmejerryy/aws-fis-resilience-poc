# AWS FIS Resilience POC

A proof-of-concept that uses **AWS Fault Injection Service (FIS)** to test the resilience of a simple
**docker-nginx "hello world"** app served over a **self-signed TLS** certificate on port **443**.
Everything is provisioned by **Terraform** as a throwaway test instance.

- **Region:** `ap-southeast-1` (Singapore)
- **Compute:** new `t3.medium` EC2 (Amazon Linux 2023, x86_64)
- **Network:** **no inbound internet exposure** — security group allows HTTPS **only** from your VPN/operator CIDRs; the auto-assigned public IP is **outbound-only** (docker pull, CloudWatch)
- **Shell access:** SSM Session Manager (no SSH port, no key pair)
- **Guardrail:** a CloudWatch alarm on app health acts as the FIS **stop condition**

---

## Testing goals → experiments

| # | Goal | FIS experiment template | Fault action |
|---|------|--------------------------|--------------|
| A | App recovers if nginx dies | `kill_nginx` | `aws:ssm:send-command` → `pkill -9 -x nginx` |
| B | App stays responsive under CPU load | `cpu_load` | `aws:ssm:send-command` → `/usr/local/bin/fis-cpu-stress.sh` |
| C1 | Service survives instance reboot | `reboot_instance` | `aws:ec2:reboot-instances` |
| C2 | Service survives instance stop | `stop_instance` | `aws:ec2:stop-instances` (auto-restart after 5 min) |

### Why each experiment works

- **A — nginx dies & recovers.** The container runs with `--restart always`. FIS signals PID 1 *inside*
  the container (not `docker stop`), so Docker relaunches nginx within seconds. The health alarm requires
  **2 consecutive** unhealthy minutes to trip, so a fast auto-recovery **completes** the experiment instead
  of aborting it — a completed run *is* the proof of recovery.
- **B — CPU load.** `fis-cpu-stress.sh` burns all vCPUs for `cpu_stress_seconds` (default 120s). nginx keeps
  answering `/healthz`, so `AppHealth` stays `1` and the alarm never trips → the app stayed responsive.
- **C1/C2 — reboot & stop/start.** Docker and the health-publisher systemd unit are enabled at boot, so both
  come back automatically. The **private IP is retained** across stop/start, so VPN access and health checks
  keep working. `treat_missing_data = "notBreaching"` ensures an intentional full stop does not false-trip.

---

## Repository layout

```
.
├── versions.tf               # Terraform + provider versions
├── main.tf                   # AWS provider, default tags, data sources
├── variables.tf              # All inputs (instance type, inbound CIDRs, FIS durations)
├── network.tf                # Default VPC lookup + SG (HTTPS inbound from VPN CIDRs only)
├── iam.tf                    # Instance profile (SSM + PutMetricData) and FIS role
├── ec2.tf                    # AL2023 instance (outbound-only public IP), user_data bootstrap
├── user_data.sh.tpl          # Bootstrap: docker nginx, cert, /healthz, health publisher, cpu-stress
├── cloudwatch.tf             # AppHealth alarm (FIS stop condition)
├── fis.tf                    # 4 FIS experiment templates (target instance by ARN)
├── outputs.tf                # Private IP, SSM command, template IDs, run commands
├── terraform.tfvars.example  # Copy to terraform.tfvars
├── .gitignore
└── docs/COSTING.md           # Cost breakdown (FIS + infrastructure)
```

---

## Prerequisites

- **Terraform** ≥ 1.5 and **AWS CLI** configured for the target account
- **VPN access** to the VPC private range (to reach the app's private IP)
- Permissions to create: EC2, IAM, CloudWatch, FIS, SSM (the security group is **reused**, not created)

---

## Deploy

```bash
# 1. Point at the existing security group to reuse (its rules govern inbound/outbound).
cp terraform.tfvars.example terraform.tfvars
#    edit terraform.tfvars -> security_group_id = "sg-0123456789abcdef0"
#    The SG must allow inbound 443 from your VPN range + outbound HTTPS.

# 2. Provision (instance + FIS + alarm). Bootstrap runs via user_data (~2-3 min).
terraform init
terraform plan
terraform apply
```

### Verify the app (over VPN)

```bash
PRIVATE_IP=$(terraform output -raw private_ip)

curl -sk https://$PRIVATE_IP/healthz     # expect: ok
curl -sk https://$PRIVATE_IP/            # hello world page

# Shell in (no SSH key / inbound rule needed)
terraform output -raw ssm_session_command

# Watch health live during experiments
terraform output -raw health_check_command
```

> If your VPN client IP isn't allowed by the reused security group's inbound 443 rule, the `curl` from your laptop will time out.
> Either add your VPN CIDR to that SG (outside Terraform), or use SSM port-forwarding (no inbound rule needed):
> `aws ssm start-session --target <id> --document-name AWS-StartPortForwardingSession --parameters '{"portNumber":["443"],"localPortNumber":["8443"]}'`

---

## Run the experiments

```bash
terraform output -raw run_experiments
```

Or individually:
```bash
IDS=$(terraform output -json fis_experiment_template_ids)
REGION=ap-southeast-1

aws fis start-experiment --region $REGION --experiment-template-id $(echo "$IDS" | jq -r .kill_nginx)      # A
aws fis start-experiment --region $REGION --experiment-template-id $(echo "$IDS" | jq -r .cpu_load)        # B
aws fis start-experiment --region $REGION --experiment-template-id $(echo "$IDS" | jq -r .reboot_instance) # C1
aws fis start-experiment --region $REGION --experiment-template-id $(echo "$IDS" | jq -r .stop_instance)   # C2
```

### Watch experiment status

```bash
aws fis get-experiment --region $REGION --experiment-id <experiment-id> --query 'experiment.state'
```

| Final state | Meaning |
|-------------|---------|
| `completed` | Fault injected, app stayed healthy / auto-recovered → **PASS** |
| `stopped` | Health alarm tripped (sustained failure) → stop condition worked; investigate recovery |
| `failed` | Action could not run (permissions/targeting/SSM) → see Troubleshooting |

---

## Collecting evidence (before destroy)

Capture artifacts **before `terraform destroy`** — FIS history, CloudWatch
metrics, and the dashboard disappear with the resources. Full runbook:
[`docs/EVIDENCE.md`](docs/EVIDENCE.md).

- **Screenshots:** a CloudWatch dashboard (`terraform output -raw dashboard_url`)
  shows **AppHealth + CPUUtilization + the stop-condition alarm** on one screen —
  set the time range to each experiment window and screenshot. Also screenshot
  each FIS experiment detail page (final `state`, action timeline).
- **CLI artifacts:** `bash scripts/collect-evidence.sh` (run in AWS CloudShell)
  dumps FIS experiment JSON, AppHealth/CPU metric data, and alarm history into
  `evidence/<timestamp>/`.
- **On-instance:** open an SSM session and screenshot `docker ps`,
  `docker inspect ... RestartCount`, `curl /healthz`, and `uptime`.

---

## Key configuration knobs

| Variable | Default | Purpose |
|----------|---------|---------|
| `instance_type` | `t3.medium` | x86_64 test host (intentionally not the sandbox's t4g type) |
| `security_group_id` | `sg-0123456789abcdef0` | Existing SG to reuse (not created/destroyed by Terraform) |
| `container_name` | `fis-nginx` | Docker container name |
| `https_port` / `http_port` | `443` / `80` | App ports |
| `kill_nginx_duration` | `PT2M` | FIS action duration for A |
| `cpu_credits` | `unlimited` | No throttling; surplus billed only during burns. `standard` = $0 surplus but throttles |
| `cpu_stress_seconds` | `120` | CPU burn window for B |
| `cpu_stress_workers` | `0` | All vCPUs (safe under `unlimited`); set ≥1 under `standard` |
| `cpu_stress_duration` | `PT3M` | FIS action duration for B |
| `stop_restart_after` | `PT5M` | Downtime before FIS restarts (C2) |
| `health_evaluation_periods` | `2` | Unhealthy minutes before alarm trips |

> Durations match the cost estimates in [`docs/COSTING.md`](docs/COSTING.md).

---

## Cost

FIS bills **$0.10 per action-minute**; one full cycle (A + B + C2) ≈ **$1.10**.
The instance is throwaway — **tear it down when finished** to stop hourly accrual:

```bash
terraform destroy
```

Full breakdown: [`docs/COSTING.md`](docs/COSTING.md).

---

## Troubleshooting

- **`/healthz` unreachable from your laptop** — the reused security group likely doesn't allow inbound 443 from your VPN IP.
  Add that rule to the SG (outside Terraform), or use SSM port-forwarding (see Verify section).
- **App not up right after apply** — bootstrap still running. Check via SSM:
  `sudo tail -f /var/log/user-data.log`, then `sudo docker ps`.
- **FIS experiment `failed` (SSM)** — instance may not be SSM-managed yet; wait a couple of minutes after
  first boot and confirm `sudo systemctl status amazon-ssm-agent`.
- **No metric in CloudWatch** — confirm the instance profile includes namespace-scoped `cloudwatch:PutMetricData`.

---

## Security notes

- **Reused security group:** the instance attaches to your existing `security_group_id`; Terraform does not create,
  modify, or destroy it. Keep its inbound restricted to your VPN range (no `0.0.0.0/0`) and outbound HTTPS open.
- The auto-assigned public IP is **outbound-only** (docker pull, CloudWatch); inbound to it is blocked.
- Shell access is via **SSM Session Manager** (no SSH key pair stored or distributed).
- The certificate is **self-signed** and generated on the instance; no key material lives in this repo.
- The instance uses **IMDSv2** (`http_tokens = required`).

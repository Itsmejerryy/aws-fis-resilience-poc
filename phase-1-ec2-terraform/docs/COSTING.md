# AWS FIS POC — Costing Documentation

**Project:** Chaos/Resilience POC on AWS Fault Injection Service (FIS)
**Region:** `ap-southeast-1` (Singapore)
**Architecture:** Single EC2 (t3.medium, x86_64) + Docker nginx, self-signed TLS, outbound-only public IPv4 (VPN-only inbound), CloudWatch health alarm as FIS stop condition.
**Experiments:** (1) Kill nginx, (2) CPU stress, (3) Instance stop/reboot.

> All figures are **estimates in USD** and reflect published on-demand list prices. Actual charges vary with usage, account type, and price changes. Always confirm with the [AWS Pricing Calculator](https://calculator.aws/#/addService) before committing.

---

## 1. How AWS FIS is billed

FIS has **no upfront cost and no minimum fee**. You pay only for what you run:

| Item | Price (Singapore / all commercial regions) | Notes |
|------|--------------------------------------------|-------|
| Experiment actions | **$0.10 per action-minute** | Charged per active action, rounded **up** to the nearest minute. |
| Additional target accounts | +$0.10 per action-minute each | N/A — this is a single-account POC. |
| Experiment **report** (optional) | **$5 per report** | N/A — we use a CloudWatch stop condition, not FIS reports. |

Key rules:
- **Cost is the same regardless of action type or number of resources affected.** Only *duration × number of actions* matters.
- An **action-minute** = the wall-clock time an action is *active* (from start until it completes or is stopped, incl. by a stop condition).
- GovCloud regions cost $0.12/action-minute — **not applicable** here.

---

## 2. FIS cost per experiment run

Durations below match the values we plan to configure in the Terraform experiment templates. An action is billed for its **configured duration** (rounded up to whole minutes), so shorter durations cost less.

| Experiment | Actions | Active duration per action | Action-minutes / run | **Cost / run** |
|------------|---------|----------------------------|----------------------|----------------|
| **A. Kill nginx** (SSM run-command) | 1 | ~2 min | 2 | **$0.20** |
| **B. CPU stress** (SSM run-command) | 1 | ~3 min | 3 | **$0.30** |
| **C1. Reboot instance** (`aws:ec2:reboot-instances`) | 1 | ~2 min | 2 | **$0.20** |
| **C2. Stop + auto-restart** (`aws:ec2:stop-instances`, restart after 5 min) | 1 | ~6 min | 6 | **$0.60** |

**One full POC cycle** (A + B + C2) ≈ **11 action-minutes ≈ $1.10**.

### Realistic POC budget
Assuming iterative testing (tuning, re-runs, demos):

| Scenario | Cycles | FIS cost |
|----------|--------|----------|
| Light validation | 5 cycles | ~$5.50 |
| Normal POC | 15 cycles | ~$16.50 |
| Heavy / repeated demos | 30 cycles | ~$33.00 |

> **Takeaway:** FIS itself is cheap — even heavy use stays under ~$35. The dominant cost is the *always-on infrastructure* (Section 3).

---

## 3. Supporting infrastructure cost (the real driver)

These resources run continuously while the POC exists, so they accrue 24/7 until `terraform destroy`.

| Resource | Spec | Est. price (Singapore) | **Monthly (730 hrs)** |
|----------|------|------------------------|-----------------------|
| EC2 instance | `t3.medium`, Linux, on-demand | ~$0.0334 / hr | **~$24.42** |
| Public IPv4 (auto-assigned, outbound-only) | 1 public IPv4 | ~$0.005 / hr | **~$3.65** |
| EBS root volume | 8 GB gp3 | ~$0.096 / GB-mo | **~$0.77** |
| Data transfer out | < 100 GB/mo | Free tier covers it | **~$0.00** |
| SSM (Run Command / Session Manager) | Standard tier | Free | **~$0.00** |
| CloudWatch custom metric | 1 metric (`AppHealth`) | Within free tier | **~$0.00** |
| CloudWatch alarm | 1 alarm | Within free tier (10 alarms) | **~$0.00** |
| CloudWatch API (PutMetricData) | ~1 call/min | Within free tier (1M reqs) | **~$0.00** |
| **Infrastructure subtotal** | | | **~$28.84 / month** |

### Public IPv4 charging note
Since **Feb 1, 2024**, AWS charges **$0.005/hr for every public IPv4 address**, including auto-assigned ones. The instance's outbound-only public IP therefore costs ~$3.65/month. It exists solely for outbound traffic (docker pull, CloudWatch); inbound is blocked by the security group. Health checks and VPN access use the **private IP**, which is retained across stop/start.

---

## 4. Total estimated POC cost

| Component | Light (5 cycles, ~2 weeks up) | Normal (15 cycles, ~1 month up) |
|-----------|-------------------------------|----------------------------------|
| Infrastructure (pro-rated) | ~$14.42 (half month) | ~$28.84 (full month) |
| FIS actions | ~$5.50 | ~$16.50 |
| **Total** | **~$19.92** | **~$45.34** |

---

## 5. Free Tier considerations

- **EC2:** Accounts created **before July 15, 2025** may get 750 hrs/month of `t2/t3.micro` free for 12 months. Note the default `t3.medium` is **not** free-tier eligible (only `.micro` sizes are); set `instance_type` to a free-tier-eligible micro type for $0 compute (less CPU headroom). Accounts created **on/after** that date use the newer **credit-based AWS Free Plan** instead. Check your account's free-tier status in the Billing Console.
- **CloudWatch & SSM:** Comfortably within always-free limits for this workload.
- **FIS:** No permanent free tier, but per-run cost is cents (see Section 2).
- If the EC2 instance is free-tier eligible, total POC cost drops to roughly **FIS actions + public IPv4 + EBS ≈ $5–$20**.

---

## 6. Cost-control recommendations

1. **Tear down after each session.** The infrastructure, not FIS, drives cost.
   ```bash
   terraform destroy
   ```
   This stops EC2, releases the public IPv4, and deletes the EBS volume — halting ~$29/month of accrual.
2. **Keep experiment durations short.** FIS bills by active action-minute; trim `duration` / `startInstancesAfterDuration` to the minimum that still demonstrates recovery.
3. **Use reboot (C1, ~$0.20) over stop/start (C2, ~$0.60)** where the test goal allows.
4. **Skip FIS reports** ($5 each) — the CloudWatch stop condition already proves pass/fail.
5. **Prefer `aws:ec2:stop-instances` with auto-restart** rather than leaving an instance stopped-but-running-billing edge cases; note a *stopped* EC2 still bills for EBS and the public IPv4.
6. **Right-size:** `t3.medium` (2 vCPU / 3.2 GiB) gives CPU headroom for the stress test; drop to `t3.micro`/`t3.small` if you want the cheapest run.
7. **Burstable credits default to `unlimited`** for an honest, unthrottled CPU test. There is **no standing charge** — surplus credits are billed only during the brief above-baseline burns (a few cents per 120s all-core run), and idle time costs $0 extra. Keep the test window short and `terraform destroy` when done; set `cpu_credits = "standard"` if you want $0 surplus and can tolerate throttling.

---

## 7. Quick reference

| Question | Answer |
|----------|--------|
| What does FIS cost per action-minute? | $0.10 (Singapore) |
| Cost of one full 3-experiment cycle? | ~$1.10 |
| Biggest cost in this POC? | Always-on EC2 + public IPv4 (~$28.20/mo) |
| Cheapest way to run the POC? | `terraform apply` → run experiments → `terraform destroy` same day |
| Estimated "one-day POC" total? | **~$3–$5** (infra pro-rated to hours + a few experiment cycles) |

---

*Sources: [AWS FIS Pricing](https://aws.amazon.com/fis/pricing/) · [AWS Pricing Calculator](https://calculator.aws/) · EC2/EBS/EIP on-demand list prices for ap-southeast-1. Verify current pricing before provisioning.*

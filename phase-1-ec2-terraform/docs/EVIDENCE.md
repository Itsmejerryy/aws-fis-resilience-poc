# Evidence & Artifacts Checklist

Capture everything **before `terraform destroy`** — the FIS experiment history,
CloudWatch metrics, and dashboard for these resources disappear with them.

Two kinds of evidence:
1. **Screenshots** (console) — most persuasive for a POC write-up.
2. **CLI artifacts** (JSON/CSV) — collected automatically by
   `scripts/collect-evidence.sh`.

---

## 0. One-time (after `terraform apply`)

```bash
terraform output -raw dashboard_url     # CloudWatch evidence dashboard
terraform output -raw collect_evidence  # how to run the collector
```

Record the **UTC start time** of each experiment when you run it — you'll use it
to set the dashboard time range and to find the right FIS experiment.

---

## 1. Per-experiment evidence (A, B, C1, C2)

For **each** experiment, capture these three things:

| # | Screen | What it proves | How |
|---|---|---|---|
| 1 | **FIS console → Experiment detail** | Final `state` = `completed` (pass) vs `stopped` (alarm tripped); action timeline; start/stop times | FIS → Experiments → click the run |
| 2 | **CloudWatch dashboard** (`dashboard_url`) | AppHealth stayed `1` (or dipped then recovered); CPU spike during B; alarm stayed `OK` | Set time range to the experiment window, screenshot |
| 3 | **SSM terminal** (on-instance) | Container restarted / health endpoint 200 / uptime reset | See §3 commands, screenshot the terminal |

### Expected result per goal (what "pass" looks like)

- **A — kill nginx:** AppHealth may drop to `0` for ~1 min, then back to `1`;
  experiment `completed`; container `RestartCount` increments.
- **B — CPU load:** CPUUtilization spikes toward 100%; **AppHealth stays `1`**;
  experiment `completed` (proves "responsive under load").
- **C1 — reboot:** AppHealth goes missing/dips during reboot, returns to `1`;
  `uptime` shows a fresh boot; experiment `completed`.
- **C2 — stop/restart:** AppHealth missing while stopped (alarm `notBreaching`,
  does not trip); instance stops then auto-starts; experiment `completed`.

---

## 2. Automated CLI artifacts

Run in **AWS CloudShell** (authenticated, has the AWS CLI) or any shell with the
CLI configured, from the project root:

```bash
bash scripts/collect-evidence.sh          # last 6h
HOURS=12 bash scripts/collect-evidence.sh # wider window
```

Writes `evidence/<timestamp>/`:
- `manifest.txt`, `terraform-outputs.json`
- `fis-list-experiments.json`, `fis-experiment-<id>.json`, `fis-targets-<id>.json`
- `apphealth-metric.json`, `cpu-metric.json`
- `alarm-state.json`, `alarm-history.json`

---

## 3. On-instance evidence (SSM session → screenshot the terminal)

Open a shell (no SSH/inbound needed):

```bash
aws ssm start-session --target $(terraform output -raw instance_id) --region $(terraform output -raw region)
```

Run and screenshot:

```bash
docker ps -a                                                   # container Up
docker inspect -f '{{.State.Status}} restarts={{.RestartCount}}' fis-nginx
docker logs --tail 50 fis-nginx                                # nginx start/restart lines
curl -sk -o /dev/null -w 'healthz=%{http_code}\n' https://localhost/healthz
systemctl status health-publisher --no-pager                   # publisher active
uptime                                                         # resets after reboot (C1)
```

> Replace `fis-nginx` with your `container_name` if changed.

---

## 4. Suggested folder layout

```
evidence/
  2026-10-10-1430/            # collector output (JSON/CSV)
  screenshots/
    A-kill-nginx_fis.png
    A-kill-nginx_dashboard.png
    A-kill-nginx_ssm.png
    B-cpu-load_fis.png
    B-cpu-load_dashboard.png   # shows CPU spike + AppHealth=1
    ...
```

Name screenshots `<goal>-<experiment>_<source>.png` so they map cleanly to the
three test goals in your write-up.

---

## 5. Only after evidence is safely stored

```bash
terraform destroy
```

This removes the instance, dashboard, alarms, IAM, and FIS templates — and stops
all recurring charges. Your `evidence/` folder is local and unaffected.

# Console-only build and run: code-level fault injection with AWS FIS

This guide builds the code-level fault lab **by hand in the AWS console**; there is no CloudFormation. You create each resource yourself in the AWS console, in dependency order, then run the experiments from the console. Only the image push (Part B, step 7) runs in local PowerShell, because the console cannot build images.

Everything here is named and tagged `fis-app-lab` and is in **ap-southeast-1**. It runs in the first POC's VPC (Step 4) and uses its NAT gateway. The only change to a first-POC resource is one inbound rule on `fis-ecs-endpoints`, which you add only if that endpoint still exists (Step 5) and remove at teardown.

## How it fits together

```text
 Layer 1  FIS experiment template fis-app-lab-A01 ── action aws:ssm:start-automation-execution
 Layer 2  SSM Automation fis-app-lab-control       ── Publish → Hold → Disable  (stop/failure → Disable)
 Layer 3  Parameter Store /fis-app-lab/control/active-fault  ("the fault switch", JSON)
 Layer 4  Hook in app.py, in each of 2 ECS tasks  ── fails/delays X% of /status on the target task only
```

You build from Layer 4's foundations upward (logs, secret, switch, network, roles, image, ECS), then Layer 2 and Layer 1.

## Paste-ready files

All are in [kit/](kit/), laid out like the first POC's kit (see [kit/README.md](kit/README.md)). `tests\test_console_files.py` checks that the names and ARNs in them agree with each other.

| File | Used in |
|---|---|
| `kit\iam\<role>\*.json` (4 role folders) | Step 6. Each file is a complete policy, ready to paste. |
| `kit\task-definitions\fis-app-lab.json` | Step 9 |
| `kit\ssm\fis-app-lab-control.yaml` | Step 12, the Automation document; paste it as-is |
| `kit\fis-templates\a01-status-endpoint.json` | Step 14, by CloudShell/CLI or by entering the same values in the console |
| `kit\scripts\status-loop.ps1` | Part D, the request loop (follows the probe logs) |

The files contain placeholders: `<ACCOUNT_ID>`, `<DB_SECRET_ARN>` and `<IMAGE_URI>`. Open each file in VS Code, replace the placeholders with **Ctrl+H**, then copy the result. For the CLI script, the files themselves must hold the real account ID; see Step 0 in [kit/README.md](kit/README.md).

## Your values sheet

Fill this in as you go; later steps use it.

| Value | Where it comes from | Your value |
|---|---|---|
| `<ACCOUNT_ID>` | Console top right > account menu, 12 digits without dashes | |
| `<DB_SECRET_ARN>` | Step 3 | |
| `<IMAGE_URI>` | Step 7 (the `@sha256:` form) | |
| First POC VPC ID | Step 4 | |
| Private subnet IDs (2) | Step 4 | |

Before starting, set the console Region (top right) to **Asia Pacific (Singapore) ap-southeast-1**, and check the account ID is the one you intend.

---

# Part A. Foundations

## Step 1. Log groups: nothing to create

**Container logs:** `/fis-app-lab` is created by ECS when the first task starts, as in your last POC. Two settings make that happen: every container in `kit\task-definitions\fis-app-lab.json` has `"awslogs-create-group": "true"`, and the exec role's inline policy `fis-app-lab-exec-secret-and-logs` (Step 6) allows `logs:CreateLogGroup` on `/fis-app-lab`. An auto-created group keeps logs forever and has no tags, so Step 10 has you set its retention and tag afterwards.

**FIS logs:** turned off in this build. FIS can't create a log group, so sending FIS logs would need one made by hand first. The experiment timeline is still available without it: see the experiment's **Timeline** and **Actions** tabs in the FIS console, or run `aws fis get-experiment`. The probe and app logs in `/fis-app-lab` are the main evidence anyway. To turn FIS logs on later, create a log group and choose it under **Logs** when you edit the template.

## Step 2. The fault switch (Layer 3)

Go to **Systems Manager > Parameter Store > Create parameter**:
- Name: `/fis-app-lab/control/active-fault`
- Tier: **Standard**
- Type: **String**
- Data type: `text`
- Value, on one line:
  ```json
  {"schema_version":1,"environment":"fis-app-lab-aws","version":"initial","run_id":"initial","enabled":false}
  ```
- Tag: `Project` = `fis-app-lab`

**Why:** This JSON is the whole interface between FIS and the code. The app checks it every 2 s. It injects only when `enabled` is `true`, the target is this task, and `expires_at` is still in the future. An invalid value or a read failure means no injection.

## Step 3. Database password secret

1. In local PowerShell, run `[guid]::NewGuid().ToString('N')` to get a random 32-character password. This is for the lab only; don't reuse it elsewhere.
2. Go to **Secrets Manager > Store a new secret > Other type of secret**.
3. Open the **Plaintext** tab, delete everything in the box, and paste only the password, with no quotes or braces.
4. Encryption key: `aws/secretsmanager`.
5. Secret name: `fis-app-lab/db-password`. Tag: `Project` = `fis-app-lab`. Leave rotation off and click **Store**.
6. Open the secret and copy its **Secret ARN** (it ends in a random suffix such as `-AbCdEf`) into the values sheet as `<DB_SECRET_ARN>`.

**Why:** Postgres and the app read the same password at task start through ECS, so it never appears in the task definition.

## Step 4. Network: reuse the first POC's VPC

The lab runs in the same VPC as the first POC (the `fis-ecs` VPC), in its **private subnets**. It reuses that VPC's NAT gateway for outbound traffic and doesn't change the VPC, subnets, route tables or NAT.

1. Go to **VPC > Your VPCs** and note the first POC's VPC ID.
2. Go to **Subnets**, filter by that VPC, and note the 2 **private** subnets the `fis-ecs-app` service uses. Their route table sends `0.0.0.0/0` to a NAT gateway (`nat-...`), not to an internet gateway (`igw-...`). You can also find them under **ECS > fis-ecs-cluster > the app service > Networking**.
3. **Check the NAT gateway still exists.** Go to **VPC > NAT gateways**: it must be **Available**. The first runbook says to delete it after the POC. Without it, the tasks can't pull images, write logs or read Parameter Store. If it's gone, recreate it (runbook section 2), or point the private route tables to a new one.
4. **Check for the Secrets Manager endpoint.** Go to **VPC > Endpoints** and look for `com.amazonaws.ap-southeast-1.secretsmanager` with private DNS on. If it exists, every Secrets Manager call from this VPC goes through it, including ECS reading the DB password at task start. Its security group, `fis-ecs-endpoints`, only allows 443 from `fis-ecs-app`, so Step 5 adds one rule for the lab. If the endpoint was deleted, skip that part of Step 5; the NAT gateway carries the traffic instead.

**Why private subnets:** the first POC's tasks ran there with public IP off and reached AWS through the NAT gateway. The lab tasks do the same, so they get no public IP.

## Step 5. Security group

Go to **VPC > Security groups > Create security group**:
- Name: `fis-app-lab-tasks`
- Description: `fis-app-lab tasks - no inbound; outbound HTTPS only`
- VPC: the **first POC's VPC** (Step 4)
- Inbound rules: **none**
- Outbound rules: remove the default *All traffic* rule, then add **HTTPS, TCP 443, destination 0.0.0.0/0**
- Tag: `Project` = `fis-app-lab`

**Why:** Nothing can connect to the tasks. Outbound HTTPS through the NAT gateway is enough for image pulls, CloudWatch Logs, Parameter Store and Secrets Manager. Postgres and Redis are reached over `127.0.0.1` inside the task, which security groups don't filter.

**Only if the Secrets Manager endpoint exists (Step 4.4): allow the lab through it.** Open security group `fis-ecs-endpoints` and choose **Edit inbound rules > Add rule**:
- Type **HTTPS**, port 443, source: the security group `fis-app-lab-tasks`
- Description: `fis-app-lab - remove at teardown`

This is the lab's only change to a first-POC resource. It adds access; it doesn't change the existing rules. Part E removes it.

**Don't run first-POC tests T08–T10 while the lab is running.** They cut off the Secrets Manager endpoint, and a lab task that starts during one of them would fail to read its password.

## Step 6. IAM roles (four)

Create them in this order: `fis-app-lab-automation` first (the FIS role references it by ARN), then `fis-app-lab-exec`, `fis-app-lab-task` and `fis-app-lab-fis`. Each role has a folder in `kit\iam\` with the same name, and every file in it is a whole policy: paste the entire file (see [kit/iam/README.md](kit/iam/README.md)).
1. Go to **IAM > Roles > Create role**. For **Trusted entity type**, choose **Custom trust policy** and paste `1-trust-policy.json` with `<ACCOUNT_ID>` replaced. Click **Next**.
2. **Add permissions:** tick the managed policy if the table lists one; otherwise attach nothing. Click **Next**.
3. Enter the folder name as the role name, add the tag `Project` = `fis-app-lab`, and click **Create role**.
4. For each `N-inline-<name>.json` file, open the role and choose **Add permissions > Create inline policy > JSON**. Paste the file with its placeholders replaced, click **Next**, enter `<name>` as the policy name, and click **Create policy**.

| Role (folder) | Managed policy | Inline policies (from the `N-inline-<name>.json` files) | Who uses it |
|---|---|---|---|
| `fis-app-lab-automation` | none | `fis-app-lab-automation-operate-switch` | The Automation: read and write the switch, list lab tasks |
| `fis-app-lab-exec` | none (the inline policy includes ECR login and pull) | `fis-app-lab-exec-secret-and-logs` | ECS, to log in to ECR and pull the image, read the secret, and create the `/fis-app-lab` log group and write to it |
| `fis-app-lab-task` | none | `fis-app-lab-task-switch-and-exec` | The app: read the switch (never change it); also lets you open a shell in the container with ECS Exec |
| `fis-app-lab-fis` | none | `fis-app-lab-fis-automation-and-logs` | FIS: start and stop the lab Automation, pass the Automation role, deliver logs |

**Why:** Each layer gets only what it needs. The app can read the switch but never change it. The Automation can change the switch but can't touch anything else. FIS can only start this one document.

**If not:** A *MalformedPolicyDocument* error usually means a placeholder was left in or the account ID has dashes.

---

# Part B. Application

## Step 7. ECR repository and image (local PowerShell)

1. Go to **ECR > Private registry > Repositories > Create repository**. Name it `fis-app-lab`, turn on **Scan on push**, create it, then add the tag `Project` = `fis-app-lab`.
2. Open the repository and choose **View push commands**. That page shows the login command for your account. Then run these in local PowerShell with Docker Desktop running:

```powershell
Set-Location '<repo-root>\phase-3-application-fault-lab'
$Account = '<ACCOUNT_ID>'
$Registry = "$Account.dkr.ecr.ap-southeast-1.amazonaws.com"
aws ecr get-login-password --region ap-southeast-1 | docker login --username AWS --password-stdin $Registry
docker build --platform linux/amd64 -f app\Dockerfile -t "$Registry/fis-app-lab:v1" .
docker push "$Registry/fis-app-lab:v1"
```

3. Back in the console, open repository `fis-app-lab`, then image `v1`, and copy the **Image digest** (`sha256:...`). Your `<IMAGE_URI>` is:
   `<ACCOUNT_ID>.dkr.ecr.ap-southeast-1.amazonaws.com/fis-app-lab@sha256:<digest>`

   **Three entries for one push is normal.** Recent Docker versions push `v1` as an **Image Index** that points to 2 untagged entries: the `linux/amd64` app image and a 0 MB build-provenance record. Use the digest of the tagged `v1` **Image Index**; Fargate picks the amd64 image from it. Don't delete the untagged entries, or `v1` stops working. To push a single plain image instead, add `--provenance=false` to `docker build`.

**Why:** The app and the probe both run from this one image. Using the digest means the tasks run exactly this build.
**If not:** If `docker push` fails with `no basic auth credentials`, the login step failed; rerun it. For a rebuild, use tag `v2`, then create a new task-definition revision with the new digest.

## Step 8. ECS cluster

Go to **ECS > Clusters > Create cluster**:
- Name: `fis-app-lab-cluster`
- Infrastructure: **AWS Fargate (serverless)** only
- Tag: `Project` = `fis-app-lab`

The name must be exactly this. The app only accepts targets in a cluster with this name, and the Automation role may only list tasks in it.

## Step 9. Task definition

Go to **ECS > Task definitions > Create new task definition > Create new task definition with JSON**. Replace the editor's content with `kit\task-definitions\fis-app-lab.json`, with `<ACCOUNT_ID>`, `<DB_SECRET_ARN>` (it appears twice) and `<IMAGE_URI>` (also twice) replaced. Click **Create**.

**What's in it:** one Fargate task (0.5 vCPU, 1 GB) with 4 containers that share `127.0.0.1`:

| Container | Role |
|---|---|
| `db` | Postgres 16; the app's real database |
| `redis` | Redis 7, bound to localhost |
| `app` | The Flask app with the fault hook. It starts only after `db` and `redis` are healthy. |
| `probe` | Calls the app's `/status` every second and logs the result; starts after `app` is healthy |

## Step 10. Service

Go to **ECS > Clusters > fis-app-lab-cluster > Services > Create**:
- **Compute configuration:** Launch type **FARGATE**, platform version **LATEST**.
- **Deployment configuration:**
  - Application type: Service
  - Family: `fis-app-lab`, revision: latest
  - Service name: `fis-app-lab-service`
  - Desired tasks: **2**
- **Networking:**
  - VPC: the first POC's VPC
  - Subnets: the 2 private subnets from Step 4
  - Security group: **Use an existing security group**. Choose `fis-app-lab-tasks` and remove `default`.
  - Public IP: **Turned off**. Outbound traffic goes through the NAT gateway, as in the first POC.
- **Load balancing:** None. Leave Service Connect and service discovery off.
- **Tags:** `Project` = `fis-app-lab`; turn on tag propagation from the service.
- **Troubleshooting configuration (optional):** tick **Turn on ECS Exec** if you want to open a shell inside the containers (Step 18). If your console doesn't show this option, Step 18 turns it on from the CLI instead.

Click **Create**.

**Expected:** Within 2–3 minutes, 2 tasks show **Running**. Open a task and check **Containers**: `db`, `redis` and `app` are **Healthy**; `probe` is **Running** with health **Unknown**, which is normal because it has no health check.
**If not:** Open the stopped task and read **Stopped reason**.
- `CannotPullContainerError` or a timeout: `<IMAGE_URI>` is wrong, or there's no outbound access. Check that the subnets are the private ones, the NAT gateway is **Available**, and the security group's outbound rule allows 443.
- `ResourceInitializationError ... secrets`: `<DB_SECRET_ARN>` or the `fis-app-lab-exec-secret-and-logs` policy is wrong. A *timeout* instead means the Secrets Manager endpoint is blocking the lab: check the `fis-ecs-endpoints` rule from Step 5.
- `ResourceInitializationError ... ecr registry auth ... AccessDeniedException ... ecr:GetAuthorizationToken`: the exec role's inline policy is an older version without the ECR statements. Re-paste `2-inline-fis-app-lab-exec-secret-and-logs` (it has `EcrLogin` and `PullLabImage`), then force a new deployment.
- The full stopped reason is cut off in the list. Open the task (Tasks tab, filter desired status **Stopped**) to read the end of it; the real cause comes after `retried N time(s):`.
- `app` unhealthy: read the `app/app/...` log stream.
- `ResourceInitializationError ... failed to create log group` (or *log group does not exist*): the exec role is missing the `logs:CreateLogGroup` statement in `fis-app-lab-exec-secret-and-logs`, or `<ACCOUNT_ID>` in it is wrong.

**Then fix the auto-created log group.** Once a task is running, go to **CloudWatch > Log groups > /fis-app-lab**:
- **Actions > Edit retention setting** > 1 week
- **Tags > Manage tags** > `Project` = `fis-app-lab`

Container log streams appear as `probe/probe/<task id>`, `app/app/<task id>` and so on, for all 4 containers of both tasks.

## Step 11. Check Layers 3 and 4 before adding automation

- **Probe:** Go to **CloudWatch > Log groups > /fis-app-lab** and choose **Start tailing**, filtered to log stream prefix `probe`. You should see one line per second per task with `"http_status":200`, `"db_origin":"real"` and `"injected":false`. Keep this tab open for the rest of the guide.
- **App startup:** Each `app/app/<task id>` stream should show 2 `worker_ready` lines and `config_disabled` with `run_id` `initial`. A `task_identity_error` would mean injection can never fire.
- **Write down both task IDs:** from **ECS > fis-app-lab-cluster > Tasks**, note the last 6 characters of each. The task whose full ID sorts first alphabetically is the one `auto` will target.

---

# Part C. Orchestration

## Step 12. Automation document (Layer 2)

Go to **Systems Manager > Documents > Create document > Automation**.
1. In the builder, switch to the **Code** view and choose YAML.
2. Delete the sample content and paste the whole of `kit\ssm\fis-app-lab-control.yaml`. Paste it unchanged: it has no placeholders, and its Python must keep its indentation.
3. Set the document name to exactly `fis-app-lab-control`. The FIS role is only allowed to start a document with this name.
4. Click **Create automation**.

**Check:** Go to **Documents > Owned by me > fis-app-lab-control > Content**. You should see three steps: `Publish` and `Disable` (both `aws:executeScript`), and `Hold` (`aws:sleep`). Publish and Hold both send `onCancel` and `onFailure` to `step:Disable`.

## Step 13. Test Layer 2 alone (no FIS yet)

Go to **Systems Manager > Automation > Execute automation**. Choose **Owned by me > fis-app-lab-control > Next**, then **Simple execution**:

| Parameter | Value |
|---|---|
| AutomationAssumeRole | `arn:aws:iam::<ACCOUNT_ID>:role/fis-app-lab-automation` |
| Fault | `db_operation_exception` |
| Percentage | `100` |
| DelayMs | `0` |
| DurationSeconds | `30` |
| TargetTaskArn | `auto` |

Click **Execute** and watch the Live Tail tab.

**Expected:**
1. **Publish** succeeds. Its **Outputs** show `TargetTaskArn`.
2. In **Parameter Store**, the switch's **History** tab has a new version with `"enabled":true` and `expires_at` 45 s later.
3. Within about 2 s, both tasks' app logs show `config_applied`. Only the target shows `"targeted":true`.
4. Every probe line from the target shows `"http_status":503,"db_origin":"simulated"`. The other task stays at `200`.
5. After 30 s, **Disable** succeeds, the switch shows `"enabled":false`, `config_disabled` is logged, and both tasks are back at `200`.

**If not:** Open the failed step's output.
- `AccessDenied`: check the role ARN, or the Automation role's inline policy.
- `need 2 running lab tasks`: check the service is running 2 tasks.
- `refused: run ... still owns the fault switch`: an earlier run is still active. Wait for it to end, or use the kill switch in the quick reference.

## Step 14. Experiment template (Layer 1)

One experiment, one template. Settings, as in the first POC: role `fis-app-lab-fis`, name `fis-app-lab-A01` (the `Name` tag), tag `Project` = `fis-app-lab`. Two differences from the first POC:
- **Stop condition: none.** The lab has no ALB, so there is no `HealthyHostCount` alarm. The Automation's Disable step and the switch's `expires_at` bound the fault instead.
- **Logs: off.** FIS can't create its own log group (see Step 1).

| Test | Template | Action and key parameters | Target | What to confirm |
|---|---|---|---|---|
| A00 | none (baseline) | none | both tasks | Both tasks: `/status` 200, `db_origin` `real`, `injected` false. Switch `"enabled":false`. |
| A01 | `a01-status-endpoint` | `aws:ssm:start-automation-execution`, document `fis-app-lab-control`: Fault `db_operation_exception`, Percentage 100, DelayMs 0, DurationSeconds 30, TargetTaskArn `auto`. maxDuration PT2M | none in FIS; the Automation picks one task, and the hook acts on its `/status` endpoint only | Target `/status`: every call 503, `db_origin` `simulated`. Target `/health`: 200 throughout, task stays **Healthy**. Other task: 200. Both back to 200 within about 2 s after the switch turns off. |

**Create it in CloudShell:** write `kit\fis-templates\a01-status-endpoint.filled.json` to a file and create the template:

```bash
cat > a01.json <<'EOF'
<paste the contents of a01-status-endpoint.filled.json>
EOF
aws fis create-experiment-template --region ap-southeast-1 --cli-input-json file://a01.json --query 'experimentTemplate.id' --output text
```

**Or in the console:** go to **AWS FIS > Experiment templates > Create experiment template**:
1. **Template details:** Description from the template file, Name `fis-app-lab-A01`, Account targeting **This AWS account**.
2. **Actions and targets > Add action:** Name `inject-status-endpoint`, Action type **SSM > aws:ssm:start-automation-execution**, `documentArn` `arn:aws:ssm:ap-southeast-1:<ACCOUNT_ID>:document/fis-app-lab-control`, `documentParameters` the one-line JSON from the template file, `maxDuration` **2 minutes**. Save. Add **no targets**.
3. **Service access:** existing role `fis-app-lab-fis`.
4. **Optional settings:** Stop conditions none, Logs off, tag `Project` = `fis-app-lab`.
5. **Create experiment template**, and type `create` to confirm.

### Notes that change results

- **Why 100%:** every `/status` call on the target fails, so the result is a clear yes/no with no 50/50 mix to explain.
- **Why `/health` matters:** it has no hook, so ECS keeps the target task Healthy while `/status` fails. That shows the fault is in one code path, not in the task, the network or the database.
- **The DB is never contacted** on injected requests. That is what makes this a code-level test, unlike the first POC's T04.
- **`maxDuration` PT2M:** the Automation takes about 35 s (Publish, a 30 s Hold, Disable). If it is ever reached, FIS cancels the Automation, and the cancel path turns the switch off.
- **One run at a time.** A second run while the switch is still on fails with `refused: run ... still owns the fault switch`. Wait about 45 s.

---

# Part D. Run the experiment

Keep the **Live Tail** tab from step 11 open throughout. Use the same procedure as the first POC: wait 60 s for a baseline, start the experiment, keep watching 2 more minutes after it ends.

## Step 15. A00 baseline

Watch Live Tail for at least 60 s. Both tasks should show only `200` with `"db_origin":"real"`, and the switch should show `"enabled":false`. The service must have **2 running tasks**.

## Step 16. A01: FIS fails the /status endpoint inside the app

Go to **AWS FIS > Experiment templates > fis-app-lab-A01 > Start experiment**. Add the tag `Name` = `fis-app-lab-A01-run`, then start and confirm. Or in CloudShell:

```bash
aws fis start-experiment --region ap-southeast-1 --experiment-template-id <template id> --tags Name=fis-app-lab-A01-run --query 'experiment.id' --output text
```

**Expected:**
- The experiment goes `Initiating`, then `Running`, then `Completed` after about 35 s.
- In **Systems Manager > Automation**, a new `fis-app-lab-control` execution appears, started by FIS. All three steps are `Success`.
- In Live Tail, every probe line from the target task shows `503` with `"db_origin":"simulated"` for about 30 s; the other task shows only `200`. Both return to `200` after Disable.
- In **ECS > Tasks**, the target task stays **Running** and **Healthy** the whole time.

About a minute after it completes, run this in **CloudWatch > Logs Insights** on `/fis-app-lab`, to compare the two endpoints:

```
fields @timestamp, @logStream, path, http_status, db_origin, injected
| filter event = "request"
| stats count(*) as requests by @logStream, path, http_status, db_origin
```

**Expected:** on the target task's `app` stream, `/status` has about 30 rows of `503` / `simulated` as well as the `200` / `real` rows before and after, and `/health` has only `200`. The other task has only `200` on both paths.

**If not:** If the experiment is `Failed` and the action error mentions `ssm:StartAutomationExecution` or `iam:PassRole`, check the FIS role's inline policy and the document name. `need 2 running lab tasks`: scale the service back to 2. Any other error: open the Automation execution as in step 13.

## Step 17. Evidence

Capture these screenshots or exports:
- The FIS experiment: **Details**, **Actions** and **Timeline** tabs
- The Automation execution: the step list, and the Publish step's **Outputs**
- The Parameter Store **History** tab

Then go to **CloudWatch > Logs Insights**, select log group `/fis-app-lab`, set the time range to cover the experiment plus 2 minutes either side, and run:

```text
fields @timestamp, @logStream, http_status, db_origin, injected, elapsed_ms
| filter event = "probe"
| stats count() by @logStream, http_status, db_origin
| sort @logStream
```

**Expected for A01:** while the fault is on, the target's probe stream has only `503`/`simulated`, with `200`/`real` before and after; the other stream has only `200`/`real`. Any `503` with `db_origin` `real` is a genuine failure. Investigate it; don't report it as a fault result.

To see what each worker decided, run:

```text
fields @timestamp, @logStream, event, run_id, targeted, selected, injected
| filter event in ["config_applied", "config_disabled", "config_read_error"] or (event = "request" and ispresent(run_id))
| sort @timestamp
```

## Step 18. Optional: prove it from inside the container (ECS Exec)

ECS Exec opens a shell inside a running `app` container, much like SSH. It lets you show, live, that the hook is in the deployed code and that only the target task's own calls fail. The logs in Step 17 remain the main evidence; this is for showing people.

**Requirements (once):**
1. **Task role:** `fis-app-lab-task`'s inline policy `fis-app-lab-task-switch-and-exec` already includes the `ssmmessages` permissions that exec needs (Step 6).
2. **ECS Exec on the service:** if you didn't tick **Turn on ECS Exec** in Step 10, run this in local PowerShell. Only tasks started afterwards get exec, so it also replaces both tasks:
   ```powershell
   aws ecs update-service --region ap-southeast-1 --cluster fis-app-lab-cluster `
     --service fis-app-lab-service --enable-execute-command --force-new-deployment
   ```
   Wait until 2 new tasks are **Running** and healthy. The cluster itself needs no exec setting.
3. **Session Manager plugin on your PC:** install it from https://s3.amazonaws.com/session-manager-downloads/plugin/latest/windows/SessionManagerPluginSetup.exe, then open a **new** PowerShell window (paste your SSO credentials again if you use `$env:` variables). Check it's installed by running `session-manager-plugin`.

**Check exec is ready on a task:**
```powershell
aws ecs list-tasks --region ap-southeast-1 --cluster fis-app-lab-cluster --query "taskArns" --output text
aws ecs describe-tasks --region ap-southeast-1 --cluster fis-app-lab-cluster --tasks <task-id> `
  --query "tasks[0].containers[?name=='app'].managedAgents[0].lastStatus" --output text
```
**Expected:** `RUNNING`.

**Open a shell:**
```powershell
aws ecs execute-command --region ap-southeast-1 --cluster fis-app-lab-cluster `
  --task <task-id> --container app --interactive --command "sh"
```
**Expected:** `Starting session with SessionId: ...`, then a `#` prompt.

**Inside the container, 4 checks:**

a) The hook is in the deployed code:
```sh
grep -n "SimulatedDatabaseError\|inject" /lab/app/app.py
```

b) Which task this is (compare with the Publish step's `TargetTaskArn`):
```sh
python -c "import json,os,urllib.request; print(json.load(urllib.request.urlopen(os.environ['ECS_CONTAINER_METADATA_URI_V4']+'/task'))['TaskARN'])"
```

c) What the switch says now, read with the app's own role:
```sh
python -c "import boto3; print(boto3.client('ssm').get_parameter(Name='/fis-app-lab/control/active-fault')['Parameter']['Value'])"
```

d) Call the app 10 times (the image has no `curl`):
```sh
python - <<'EOF'
import json, time, urllib.request, urllib.error
for _ in range(10):
    try:
        r = urllib.request.urlopen("http://127.0.0.1:8080/status", timeout=5); code, body = r.status, r.read()
    except urllib.error.HTTPError as e:
        code, body = e.code, e.read()
    d = json.loads(body)
    print(code, "db_origin=" + d["db_origin"], "injected=" + str(d["injected"]), "task=..." + d["task"][-6:])
    time.sleep(1)
EOF
```

| When | Target task | Other task |
|---|---|---|
| Before A01 | `200 db_origin=real injected=False` | same |
| During A01 | a mix of `503 db_origin=simulated injected=True` and `200 ... real` | only `200 db_origin=real` |
| After it ends | `200 db_origin=real injected=False` | same |

Type `exit` to leave the shell.

**Demo flow:**
1. Open a shell on each task, in two windows side by side.
2. Run **a** and **c**: the hook is in the code, and the switch is off.
3. Start A01 (Step 16), then run **c** again: the switch is on and names one task.
4. Run **d** in both windows: only the named task returns `simulated` failures.
5. After about 95 s, run **d** again: both tasks are back to normal.

**If not:**
- `SessionManagerPlugin is not found`: install the plugin and open a new window.
- `execute command was not enabled when the task was run`: that task started before exec was turned on. Use a newer task ID.
- `TargetNotConnectedException`: the task role is missing the `ssmmessages` statement, or the task can't reach AWS on 443 (check the NAT gateway). Fix it, then run the `update-service` command again to start new tasks.

**After the demo, turn exec off** (same command with `--disable-execute-command` instead of `--enable-execute-command`). A shell inside the containers shouldn't stay available.

---

# Part E. Tear down (same day)

Delete in this order; later items are in use until earlier ones are gone.

| # | Console path | Action |
|---|---|---|
| 1 | FIS > Experiment templates | Delete `fis-app-lab-A01` |
| 2 | Systems Manager > Documents > Owned by me | Delete `fis-app-lab-control` |
| 3 | ECS > fis-app-lab-cluster > Services | Delete `fis-app-lab-service` (tick **Force delete**); wait until no tasks remain |
| 4 | ECS > Clusters | Delete `fis-app-lab-cluster` |
| 5 | ECS > Task definitions > fis-app-lab | Deregister all revisions, then delete them |
| 6 | ECR > Repositories | Delete `fis-app-lab` (this also deletes its images) |
| 7 | IAM > Roles | Delete `fis-app-lab-exec`, `fis-app-lab-task`, `fis-app-lab-automation` and `fis-app-lab-fis` |
| 8 | VPC > Security groups | First remove the `fis-app-lab - remove at teardown` inbound rule from `fis-ecs-endpoints`, if you added it. Then delete `fis-app-lab-tasks`. If it is still in use, wait a few minutes for the task network interfaces to be released. Leave the first POC's VPC, subnets and NAT gateway alone. |
| 9 | Systems Manager > Parameter Store | Delete `/fis-app-lab/control/active-fault` |
| 10 | Secrets Manager | Delete `fis-app-lab/db-password`; the shortest waiting period is 7 days |
| 11 | CloudWatch > Log groups | Delete `/fis-app-lab` after saving your evidence |

Past FIS experiment and Automation execution records remain in their consoles' history; they cost nothing.

## Quick reference

| Need | Console action |
|---|---|
| Turn the fault off now | Parameter Store > the switch > **Edit**. Set the value to `{"schema_version":1,"environment":"fis-app-lab-aws","version":"manual:off","run_id":"manual","enabled":false}` and save. Workers apply it within about 2 s. |
| Stop an experiment | FIS > Experiments > the experiment > **Stop experiment** |
| Why a run failed | Systems Manager > Automation > the execution > the failed step's output |
| Is the target really one task? | Publish step **Outputs** > `TargetTaskArn`; app logs `config_applied` with `"targeted":true` on that task only |
| Look inside a container | Step 18 (ECS Exec) |

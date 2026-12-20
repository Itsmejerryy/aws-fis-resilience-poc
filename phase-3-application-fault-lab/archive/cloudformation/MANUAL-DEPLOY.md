# Manual deployment guide: code-level fault injection with AWS FIS

This guide deploys the minimal AWS lab one step at a time, mostly in the AWS console, so you can see what each piece is and how they connect. It does the same as `scripts\Deploy-Lab.ps1`. Use [DEMO.md](../../DEMO.md) for the demo itself. To build every resource by hand without CloudFormation, use [CONSOLE-DEPLOY.md](../../CONSOLE-DEPLOY.md) instead.

Every resource is named and tagged `fis-app-lab`. Nothing here touches the T-series `fis-ecs` resources.

## How it fits together

```text
 Layer 1: FIS experiment template  fis-app-lab-A01
            │  action aws:ssm:start-automation-execution (no resource targets)
            ▼
 Layer 2: SSM Automation document  fis-app-lab-control
            Publish ─► Hold (90 s) ─► Disable        (stop or failure ─► Disable)
            │  writes JSON
            ▼
 Layer 3: Parameter Store          /fis-app-lab/control/active-fault   ("the fault switch")
            │  every app worker reads it every 2 s
            ▼
 Layer 4: Code hook in app.py      raises a simulated DB error / adds a delay
            on X% of /status requests, only in the task named in the switch

 ECS service fis-app-lab-service: 2 Fargate tasks, each with 4 containers
   db (Postgres)  redis  app (Flask, the hook)  probe (calls its own /status every second)
```

FIS has no built-in action that breaks a line of application code. Layer 1 only starts Layer 2; the code hook in Layer 4 does the actual breaking. You will build the lab from the bottom up, then test each layer on its own.

| Resource (CloudFormation name) | What it is for |
|---|---|
| `LogGroup` `/fis-app-lab` | Logs of all 4 containers in both tasks |
| `FisLogGroup` `/fis-app-lab/fis-experiments` | FIS experiment logs |
| `DbSecret` | Generated password for the in-task Postgres |
| `ControlParameter` | The fault switch; starts as `enabled:false` |
| `TaskSecurityGroup` | No inbound rules; outbound HTTPS only |
| `ExecutionRole` `fis-app-lab-exec` | ECS pulls the image, writes logs and reads the secret |
| `TaskRole` `fis-app-lab-task` | The app may read the fault switch only |
| `AutomationRole` `fis-app-lab-automation` | The Automation may read and write the switch and list lab tasks |
| `FisRole` `fis-app-lab-fis` | FIS may start and stop the lab Automation and write its logs |
| `Cluster`, `TaskDefinition`, `Service` | 2 tasks in `fis-app-lab-cluster` |
| `ControlDocument` | The Automation in Layer 2 |
| `A01Template`, `A02Template` | The FIS experiment templates in Layer 1 |

## Before you start

| Check | How | Expected |
|---|---|---|
| Fresh AWS credentials for the intended account | `aws sts get-caller-identity --region ap-southeast-1` | Your account ID and caller ARN |
| Docker Desktop running (Linux containers) | `docker info --format '{{.ServerVersion}}'` | A version number |
| Console signed in to the same account | Account ID at the top right of the console | Same ID as above |
| Console Region | Region selector at the top right | `Asia Pacific (Singapore) ap-southeast-1` |

Use one PowerShell window for steps 1 to 4 and keep it open; the variables carry over between steps.

Cost: about $0.06 per hour for the two tasks plus about $0.20–0.50 per FIS run. Tear down the same day (step 12).

---

## Step 1. Set your variables

```powershell
Set-Location '<repo-root>\phase-3-application-fault-lab'
$Region  = 'ap-southeast-1'
$Account = aws sts get-caller-identity --query Account --output text
$Registry = "$Account.dkr.ecr.$Region.amazonaws.com"
$Repo    = "$Registry/fis-app-lab"
$Account; $Repo
```

**Why:** Later commands reuse these values.
**Expected:** Your 12-digit account ID and `<account>.dkr.ecr.ap-southeast-1.amazonaws.com/fis-app-lab`.
**If not:** `ExpiredToken` or `InvalidClientTokenId` means you need to refresh your credentials. Stop here until this works.

## Step 2. Find the default VPC and its subnets

Console: **VPC > Your VPCs**. The default VPC shows `Default VPC: Yes`. Then go to **Subnets**, filter by that VPC ID, and note the subnets with `Default subnet: Yes`.

Or with the CLI:

```powershell
aws ec2 describe-vpcs --filters 'Name=is-default,Values=true' --query 'Vpcs[0].VpcId' --output text --region $Region
aws ec2 describe-subnets --filters 'Name=default-for-az,Values=true' --query 'Subnets[].[SubnetId,AvailabilityZone,VpcId]' --output table --region $Region
```

**Why:** The lab uses the default VPC so it needs no NAT gateway, load balancer or VPN. Tasks get a public IP for outbound traffic only (image pulls, logs, Parameter Store). The security group has no inbound rules, so nothing on the internet can reach them.
**Expected:** One `vpc-...` ID and 2–3 `subnet-...` IDs. Write them down for step 6.
**If not:** `None` means the Region has no default VPC. Create one with **VPC > Your VPCs > Actions > Create default VPC**.

## Step 3. Create the ECR repository

Console: **Elastic Container Registry > Private registry > Repositories > Create repository**.
- Repository name: `fis-app-lab`
- Image scan settings: **Scan on push** on
- Leave the rest at defaults, then click **Create**.
- Open the new repository's **Tags** and add `Project` = `fis-app-lab`.

**Why:** The lab gets its own repository so the T-series `fis-ecs-app` images are never overwritten.
**Expected:** The repository URI matches `$Repo` from step 1.

## Step 4. Build and push the image

```powershell
docker build --platform linux/amd64 -f app\Dockerfile -t "${Repo}:v1" .
aws ecr get-login-password --region $Region | docker login --username AWS --password-stdin $Registry
docker push "${Repo}:v1"
$Digest = aws ecr describe-images --repository-name fis-app-lab --image-ids imageTag=v1 --query 'imageDetails[0].imageDigest' --output text --region $Region
$ImageUri = "$Repo@$Digest"
$ImageUri
```

**Why:** The app and the probe both run from this one image. The stack refers to it by **digest** (`@sha256:...`), not by tag, so the tasks run exactly the image you pushed even if the tag is reused later.
**Expected:** `Login Succeeded`, the push finishing, then something like `…/fis-app-lab@sha256:<64 hex characters>`. Copy that value for step 6.
**If not:**
- A build that fails at `pip install` usually means no internet access from Docker.
- `no basic auth credentials` on push means the login step failed; rerun it.
- For a second build, use a new tag (`v2`) and get its digest again.

Optional check before pushing: `docker run --rm --entrypoint python "${Repo}:v1" -m unittest discover -s tests` runs the lab tests inside the image.

## Step 5. Prepare the CloudFormation template

The Automation's Python steps are kept in `infrastructure\control_steps.py` so they can be unit-tested. The template has two `#__CONTROL_STEPS__` placeholders where that script has to be pasted in. This snippet does the paste and writes a ready-to-upload file:

```powershell
$steps = Get-Content -LiteralPath .\infrastructure\control_steps.py
$template = [IO.File]::ReadAllText("$PWD\infrastructure\fis-app-lab.yaml")
$embed = { param($m) ($steps | ForEach-Object { if ($_.Trim()) { $m.Groups[1].Value + $_ } else { '' } }) -join "`n" }
$rendered = [regex]::Replace($template, '(?m)^( *)#__CONTROL_STEPS__\r?$', $embed)
New-Item -ItemType Directory -Force .\infrastructure\.build | Out-Null
[IO.File]::WriteAllText("$PWD\infrastructure\.build\fis-app-lab.rendered.yaml", $rendered)
Select-String -Path .\infrastructure\.build\fis-app-lab.rendered.yaml -Pattern 'def publish', 'def disable', '__CONTROL_STEPS__'
```

**Why:** The pasted script must keep the YAML indentation exactly; the snippet adds it for you.
**Expected:** `def publish` and `def disable` each found **twice** (once per step), and no `__CONTROL_STEPS__` line.
**If not:** Do not upload the file. Rerun from the `application-fault-lab` folder.

Before uploading, open `infrastructure\.build\fis-app-lab.rendered.yaml` and read the `ControlDocument` and `A01Template` resources. That is Layer 2 and Layer 1.

## Step 6. Create the stack

Console: **CloudFormation > Stacks > Create stack > With new resources (standard)**.

1. **Specify template:** Upload a template file, then choose `infrastructure\.build\fis-app-lab.rendered.yaml`. CloudFormation stores it in an S3 bucket named `cf-templates-...`; that is normal.
2. **Stack name:** `fis-app-lab`
3. **Parameters:**
   - `ImageUri`: the `$ImageUri` value from step 4
   - `VpcId`: the default VPC from step 2
   - `SubnetIds`: select all the default subnets from step 2
4. **Configure stack options:** add tags `Project` = `fis-app-lab` and `Campaign` = `application-code`. Leave the rest at defaults.
5. **Review:** tick **I acknowledge that AWS CloudFormation might create IAM resources with custom names**, then click **Submit**.

**Why:** One stack holds all 15 resources, so step 12 can delete them together.
**Expected:** After about 5 minutes the stack shows `CREATE_COMPLETE`. Watch the **Events** tab: the `Service` resource is the slowest, because it waits for both tasks to be stable.
**If not:** The stack rolls back. In **Events**, the first `CREATE_FAILED` row (sorted oldest first) is the real cause; later failures are only `Resource creation cancelled`. Common causes:
- An `ImageUri` that doesn't match the pattern (it must be the digest form)
- IAM role names that already exist
- A service that never stabilises; look at the stopped tasks' **Stopped reason** in ECS

Delete the failed stack before trying again.

## Step 7. Check every layer before using FIS

Work from Layer 4 up.

**7a. ECS tasks.** Go to **ECS > Clusters > fis-app-lab-cluster > Tasks**. You should see 2 tasks `Running`. Open one task and look at **Containers**:
- `db`, `redis` and `app` are `Healthy`.
- `probe` is `Running` with health `Unknown`. It has no health check, so `Unknown` is normal.

Note the last 6 characters of each task ID.

**7b. Probe logs.** Go to **CloudWatch > Log groups > /fis-app-lab > Log streams**. There are streams `probe/probe/<task id>`, `app/app/<task id>`, `db/db/...` and `redis/redis/...`. Open a probe stream. You should see one JSON line per second with `"http_status":200`, `"db":"ok"`, `"db_origin":"real"` and `"injected":false`.

For a live view, open the log group and choose **Start tailing**. You can also run `.\scripts\Watch-Lab.ps1` in a second window; it is read-only and gives a coloured per-task view.

**7c. App startup.** Open an `app/app/...` stream. You should find 2 `worker_ready` lines (one per Gunicorn worker) and `config_disabled` with `run_id: initial`. There should be no `task_identity_error`, which would mean the task couldn't learn its own ARN, so injection stays off.

**7d. The fault switch (Layer 3).** Go to **Systems Manager > Parameter Store > /fis-app-lab/control/active-fault**. The value is `{"schema_version":1,...,"enabled":false}`. The **History** tab will show every change from now on.

**7e. The Automation (Layer 2).** Go to **Systems Manager > Documents > Owned by me > fis-app-lab-control > Content**. You should see the three steps: Publish, Hold and Disable. Both Publish and Hold have `onCancel` and `onFailure` set to `step:Disable`.

**7f. FIS templates (Layer 1).** Go to **AWS FIS > Experiment templates**. There are two templates, tagged `Name` = `fis-app-lab-A01` and `fis-app-lab-A02`. Open A01:
- One action, `aws:ssm:start-automation-execution`
- No targets
- Stop condition: none
- Logs are delivered to `/fis-app-lab/fis-experiments`

## Step 8. Test Layer 2 alone: run the Automation without FIS

Go to **Systems Manager > Automation > Execute automation > Owned by me > fis-app-lab-control > Next**. Choose **Simple execution** and fill in:

| Parameter | Value |
|---|---|
| AutomationAssumeRole | `arn:aws:iam::<your account>:role/fis-app-lab-automation` |
| Fault | `db_operation_exception` |
| Percentage | `50` |
| DelayMs | `0` |
| DurationSeconds | `60` |
| TargetTaskArn | `auto` |

Click **Execute** and keep the probe view from step 7b open.

**Why:** This proves Layers 2–4 work before FIS is involved. If FIS fails later, you will know the problem is in Layer 1 (FIS role or parameters).

**Expected:**
- **Publish** succeeds. Its **Outputs** show `TargetTaskArn`, the task that sorts first.
- **Parameter Store History** now has a new version with `"enabled":true`.
- Within about 2 s, `config_applied` appears in both tasks' app logs. Only the target logs it with `targeted:true`.
- The target's probe shows a mix of `503` with `"db_origin":"simulated"` and `200`. The other task stays at `200`.
- After 60 s, **Disable** succeeds, the switch goes back to `enabled:false`, `config_disabled` is logged, and both tasks return to `200`.

**If not:** Open the failed step and read its output.
- `need 2 running lab tasks` means a task isn't running.
- `refused: run ... still owns the fault switch` means a previous run is still active. Wait for it to end, or run `.\scripts\Disable-Fault.ps1`.
- `AccessDenied` means the role ARN is wrong.

## Step 9. Test the whole chain: FIS experiment A01

Go to **AWS FIS > Experiment templates > fis-app-lab-A01 > Start experiment**. Add the tag `Name` = `fis-app-lab-A01-run`, type `start`, and confirm.

**Expected:** The experiment goes `Initiating` then `Running`. The **Actions** tab shows one action, `Running`. In the probe view you will see the same pattern as step 8, but for 90 s. The experiment ends `Completed` and the switch is `enabled:false` again.

You can follow how FIS drove the Automation in two places: the experiment's **Logs** tab, and **Systems Manager > Automation**, where a new `fis-app-lab-control` execution shows FIS as the caller.

**If not:** If the experiment is `Failed` and the action error mentions `ssm:StartAutomationExecution` or `iam:PassRole`, the problem is the FIS role (Layer 1). Any other error is in the Automation execution, so open it as in step 8.

## Step 10. Safety check A03: stop FIS mid-run

1. Start A01 again.
2. About 30 s in, open the experiment and choose **Stop experiment**.
3. Then try a second run to see the overlap refusal:
   - Start the Automation from step 8 with `DurationSeconds` `90`.
   - While it is in **Hold**, start another Automation execution.

**Expected:**
- The experiment ends `Stopped`.
- Its Automation execution ends `Cancelled`, and its **Disable** step ran.
- The switch is `enabled:false` within seconds, and the target's probe returns to `200`.
- The second Automation execution fails at Publish with `refused: run ... still owns the fault switch`. Its Disable step reports `skipped`, so the first run is not disturbed.

The app's own expiry is the last fallback if Disable never runs. Every switch carries an `expires_at` 15 s after the planned end (105 s for A01), and workers ignore it after that time.

## Step 11. Collect evidence

```powershell
.\scripts\Collect-Evidence.ps1 -ExperimentId <EXP id from the FIS console>
```

This saves the FIS record, Automation history, switch history, app and probe logs, and `summary.txt` to `evidence\a01\<id>\`.

To do it in the console instead, use **CloudWatch > Logs Insights** on `/fis-app-lab`:

```text
fields @timestamp, @logStream, http_status, db_origin, injected, elapsed_ms
| filter event = "probe"
| stats count() by @logStream, http_status, db_origin
```

**Expected for A01:** while the fault is on, the target has both `503`/`simulated` and `200`/`real`, and the other task has only `200`. Any `503` with `db_origin` `real` is a genuine failure to investigate, not part of the experiment.

## Step 12. Tear down

1. Go to **CloudFormation > fis-app-lab > Delete**. Wait for `DELETE_COMPLETE`, about 5 minutes.
2. Go to **ECR > fis-app-lab > Delete**. Type `delete`; the repository and its images are removed.
3. Optionally, delete the `cf-templates-...` S3 object that holds the uploaded template.

**Why:** The stack deletes all 15 resources together. The ECR repository is not part of the stack because the image had to exist before the stack was created.
**Expected:** The **ECS > Clusters** list no longer has `fis-app-lab-cluster`.
**If not:** If the delete is stuck on the Service, check that no tasks are still stopping; then retry the delete. The DB secret is kept by Secrets Manager for its 30-day recovery window, and it has no name conflict with a redeploy.

---

## Quick reference

| Need | Where |
|---|---|
| Turn the fault off now | `.\scripts\Disable-Fault.ps1`, or Parameter Store: edit the value to `{"schema_version":1,"environment":"fis-app-lab-aws","version":"manual:off","run_id":"manual","enabled":false}` |
| Stop an experiment | FIS > Experiments > the experiment > Stop experiment |
| Why a run failed | Systems Manager > Automation > the execution > the failed step's output |
| What the app decided | `/fis-app-lab` log group, `app/` streams: `config_applied`, `config_disabled`, `config_read_error`, and `request` lines with `selected`/`injected` |
| Script version of steps 1–6 | `.\scripts\Deploy-Lab.ps1` |

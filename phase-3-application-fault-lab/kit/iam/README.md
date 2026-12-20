# IAM roles: paste-ready files

Each folder is one role, and the folder name is the role name. Every file in a folder is a complete policy: paste the whole file, with `<ACCOUNT_ID>` (and, for `fis-app-lab-exec`, `<DB_SECRET_ARN>`) replaced.

Create the roles in this order. `fis-app-lab-automation` comes first because the FIS role refers to it by ARN.

| # | Role (folder) | Managed policy to tick | Inline policies (file → policy name) | Used by |
|---|---|---|---|---|
| 1 | `fis-app-lab-automation` | none | `2-inline-fis-app-lab-automation-operate-switch.json` → `fis-app-lab-automation-operate-switch` | The SSM Automation: reads and writes the fault switch, lists tasks in `fis-app-lab-cluster` |
| 2 | `fis-app-lab-exec` | none (the inline file already has the ECR pull and log permissions) | `2-inline-fis-app-lab-exec-secret-and-logs.json` → `fis-app-lab-exec-secret-and-logs` | ECS, at task start: logs in to ECR and pulls the `fis-app-lab` image, reads the DB password, creates `/fis-app-lab` and writes logs |
| 3 | `fis-app-lab-task` | none | `2-inline-fis-app-lab-task-switch-and-exec.json` → `fis-app-lab-task-switch-and-exec` | The app: reads the fault switch (never changes it). The `ssmmessages` statement allows ECS Exec, a shell inside the container; it does nothing until exec is turned on for the service. |
| 4 | `fis-app-lab-fis` | none | `2-inline-fis-app-lab-fis-automation-and-logs.json` → `fis-app-lab-fis-automation-and-logs` | FIS: starts and stops the lab Automation and passes the Automation role |

For each role:

1. **IAM > Roles > Create role > Custom trust policy.** Paste `1-trust-policy.json`, then click **Next**.
2. **Add permissions:** tick the managed policy from the table, if the role has one. Click **Next**.
3. **Role name:** the folder name. Add the tag `Project` = `fis-app-lab`, then click **Create role**.
4. For each `N-inline-<name>.json` file: open the role and choose **Add permissions > Create inline policy > JSON**. Paste the file, click **Next**, enter `<name>` as the policy name, then click **Create policy**.

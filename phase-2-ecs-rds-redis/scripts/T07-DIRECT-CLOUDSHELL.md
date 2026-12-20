# T07 — direct CloudShell evidence commands

This replaces every T07 instruction to upload or execute `t07-evidence.sh`. Paste the visible commands into default AWS CloudShell. AWS calls below are read-only; local JSON files preserve evidence. Keep the local status probe in WSL. The existing eight-phase run sheet still applies: these commands replace Phase 1 baseline collection and Phase 5 server evidence export. Phase 0 deployed configuration, local capture, console Start, screenshots, recovery margin and acceptance criteria are unchanged.

## Baseline — before Start

```bash
export AWS_PAGER=""
export AWS_DEFAULT_REGION=ap-southeast-1
T07_RUN_DIR="$HOME/t07-rerun-$(date -u +%Y%m%dT%H%M%SZ)"

(
  set -euo pipefail
  mkdir "$T07_RUN_DIR"
  date -u '+%Y-%m-%dT%H:%M:%SZ' > "$T07_RUN_DIR/window-start.txt"

  aws sts get-caller-identity --output json > "$T07_RUN_DIR/identity.json"
  jq -e '.Account == "<ACCOUNT_ID>"' "$T07_RUN_DIR/identity.json" >/dev/null

  aws resourcegroupstaggingapi get-resources \
    --resource-type-filters rds:db \
    --tag-filters Key=Name,Values=fis-ecs-db \
    --query 'ResourceTagMappingList[].ResourceARN' \
    --output json > "$T07_RUN_DIR/rds-targets.json"
  cat "$T07_RUN_DIR/rds-targets.json"
  jq -e 'length == 1 and .[0] == "arn:aws:rds:ap-southeast-1:<ACCOUNT_ID>:db:fis-ecs-db"' \
    "$T07_RUN_DIR/rds-targets.json" >/dev/null

  aws rds describe-db-instances \
    --db-instance-identifier fis-ecs-db \
    --query 'DBInstances[0].{id:DBInstanceIdentifier,status:DBInstanceStatus,multiAZ:MultiAZ,primaryAZ:AvailabilityZone,secondaryAZ:SecondaryAvailabilityZone,endpoint:Endpoint.Address}' \
    --output json > "$T07_RUN_DIR/rds-before.json"
  cat "$T07_RUN_DIR/rds-before.json"
  jq -e '.status == "available" and .multiAZ == true' "$T07_RUN_DIR/rds-before.json" >/dev/null

  aws ecs describe-services --cluster fis-ecs-cluster --services app redis \
    --output json > "$T07_RUN_DIR/services-before.json"
  jq '.services[] | {service:serviceName,desired:desiredCount,running:runningCount,pending:pendingCount,deployments:deployments}' \
    "$T07_RUN_DIR/services-before.json"
  jq -e '(.failures | length) == 0 and (.services | length) == 2 and
    all(.services[]; .pendingCount == 0 and (.deployments | length) == 1 and
      .deployments[0].rolloutState == "COMPLETED" and
      (if .serviceName == "app" then .desiredCount == 2 and .runningCount == 2
       elif .serviceName == "redis" then .desiredCount == 1 and .runningCount == 1
       else false end))' "$T07_RUN_DIR/services-before.json" >/dev/null

  aws ecs list-tasks --cluster fis-ecs-cluster --service-name app \
    --desired-status RUNNING --output json > "$T07_RUN_DIR/task-arns-before.json"
  jq -e '.taskArns | length == 2' "$T07_RUN_DIR/task-arns-before.json" >/dev/null
  mapfile -t T07_TASK_ARNS < <(jq -r '.taskArns[]' "$T07_RUN_DIR/task-arns-before.json")
  aws ecs describe-tasks --cluster fis-ecs-cluster --tasks "${T07_TASK_ARNS[@]}" \
    --output json > "$T07_RUN_DIR/tasks-before.json"
  jq '.tasks[] | {taskArn,lastStatus,createdAt,startedAt}' "$T07_RUN_DIR/tasks-before.json"
  jq -e '(.failures | length) == 0 and (.tasks | length) == 2 and all(.tasks[]; .lastStatus == "RUNNING")' \
    "$T07_RUN_DIR/tasks-before.json" >/dev/null

  aws cloudwatch describe-alarms --alarm-names fis-ecs-app-down \
    --output json > "$T07_RUN_DIR/alarm-before.json"
  jq '.MetricAlarms[] | {alarm:AlarmName,state:StateValue}' "$T07_RUN_DIR/alarm-before.json"
  jq -e '.MetricAlarms | length == 1 and .[0].StateValue == "OK"' "$T07_RUN_DIR/alarm-before.json" >/dev/null

  printf 'BASELINE_SAVED\n' > "$T07_RUN_DIR/BASELINE-READY.txt"
  printf 'BASELINE SAVED: %s\n' "$T07_RUN_DIR"
)
```

**Where** — `CLOUDSHELL`, default authenticated tab in `ap-southeast-1`.
**Why** — saves original task identities, RDS placement and timing; checks the account, single tagged DB, stable service counts and alarm without uploading a script.
**Use case** — Phase 1, once immediately before this attempt. `T07_RUN_DIR` remains in the parent shell for the after block.
**Expected output** — one intended DB target; available Multi-AZ DB; stable app 2/2 and Redis 1/1; two original running task ARNs; alarm OK; final `BASELINE SAVED: ...`. Still verify two healthy ALB targets and 60 seconds of healthy local capture before Start.
**If not** — do not start FIS. The group stops at the first failed command/check and does not write the readiness marker. Preserve output and partial files; investigate the gate. A missing shell variable after tab restart must be restored to the printed directory path.

**Feeds →** `T07_RUN_DIR`, `window-start.txt`, original ARNs and RDS placement to the after block and report.

## After recovery — preserve server evidence promptly

```bash
read -r -p 'Paste the NEW T07 experiment ID: ' T07_EXP_ID

(
  set -euo pipefail
  : "${T07_RUN_DIR:?Restore T07_RUN_DIR to the baseline directory first}"
  test -f "$T07_RUN_DIR/BASELINE-READY.txt"
  [[ "$T07_EXP_ID" =~ ^EXP[A-Za-z0-9]+$ ]]
  T07_OUT="$T07_RUN_DIR/after-$(date -u +%Y%m%dT%H%M%SZ)"
  mkdir "$T07_OUT"
  T07_START="$(cat "$T07_RUN_DIR/window-start.txt")"
  T07_END="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  T07_START_MS="$(date -u -d "$T07_START" '+%s000')"
  T07_END_MS="$(date -u -d "$T07_END" '+%s000')"
  printf '%s\n' "$T07_END" > "$T07_OUT/observed-at.txt"

  aws fis get-experiment --id "$T07_EXP_ID" --output json > "$T07_OUT/fis-experiment.json"
  jq -e '.experiment.actions | to_entries | length == 2 and
    all(.[]; ((.value.startAfter // []) | length) == 0) and
    any(.[]; .value.actionId == "aws:rds:reboot-db-instances" and .value.parameters.forceFailover == "true") and
    any(.[]; .value.actionId == "aws:ecs:stop-task")' "$T07_OUT/fis-experiment.json" >/dev/null
  T07_EXP_START="$(jq -r '.experiment.startTime // .experiment.creationTime' "$T07_OUT/fis-experiment.json")"
  (( $(date -u -d "$T07_EXP_START" '+%s') >= T07_START_MS / 1000 ))
  jq '.experiment | {id,experimentTemplateId,state,startTime,endTime}' "$T07_OUT/fis-experiment.json"

  aws rds describe-events --source-type db-instance --source-identifier fis-ecs-db \
    --start-time "$T07_START" --end-time "$T07_END" --output json > "$T07_OUT/rds-events.json"
  aws rds describe-db-instances --db-instance-identifier fis-ecs-db \
    --query 'DBInstances[0].{id:DBInstanceIdentifier,status:DBInstanceStatus,multiAZ:MultiAZ,primaryAZ:AvailabilityZone,secondaryAZ:SecondaryAvailabilityZone,endpoint:Endpoint.Address}' \
    --output json > "$T07_OUT/rds-after.json"
  jq -r '.Events | sort_by(.Date)[] | [.Date,.Message] | @tsv' "$T07_OUT/rds-events.json"
  cat "$T07_RUN_DIR/rds-before.json" "$T07_OUT/rds-after.json"

  aws ecs describe-services --cluster fis-ecs-cluster --services app redis \
    --output json > "$T07_OUT/services-after.json"
  aws ecs list-tasks --cluster fis-ecs-cluster --service-name app --desired-status RUNNING \
    --output json > "$T07_OUT/task-arns-running.json"
  aws ecs list-tasks --cluster fis-ecs-cluster --service-name app --desired-status STOPPED \
    --output json > "$T07_OUT/task-arns-stopped.json"
  mapfile -t T07_ALL_ARNS < <(jq -rs '[.[].taskArns[]] | unique[]' \
    "$T07_RUN_DIR/task-arns-before.json" "$T07_OUT/task-arns-running.json" "$T07_OUT/task-arns-stopped.json")
  ((${#T07_ALL_ARNS[@]} > 0))
  for ((T07_OFFSET=0; T07_OFFSET<${#T07_ALL_ARNS[@]}; T07_OFFSET+=100)); do
    aws ecs describe-tasks --cluster fis-ecs-cluster --tasks "${T07_ALL_ARNS[@]:T07_OFFSET:100}" \
      --output json > "$T07_OUT/tasks-$T07_OFFSET.json"
  done
  jq -s '{tasks:[.[].tasks[]],failures:[.[].failures[]]}' "$T07_OUT"/tasks-[0-9]*.json \
    > "$T07_OUT/tasks-combined.json"
  jq '.tasks[] | {taskArn,lastStatus,createdAt,startedAt,stoppedAt,stoppedReason}' "$T07_OUT/tasks-combined.json"

  aws logs filter-log-events --log-group-name /fis-ecs/experiments \
    --log-stream-names "/aws/fis/$T07_EXP_ID" --start-time "$T07_START_MS" --end-time "$T07_END_MS" \
    --output json > "$T07_OUT/fis-log.json"
  aws logs filter-log-events --log-group-name /fis-ecs/app \
    --start-time "$T07_START_MS" --end-time "$T07_END_MS" --output json > "$T07_OUT/app-log.json"
  jq '.events | length' "$T07_OUT/fis-log.json" "$T07_OUT/app-log.json"
  printf 'SERVER EVIDENCE SAVED: %s\n' "$T07_OUT"
)
```

**Where** — `CLOUDSHELL`, same tab retaining `T07_RUN_DIR` and region from the baseline block.
**Why** — preserves the new experiment, failover events, before/after placement, task lifecycle and complete bounded app/FIS logs. No script file is uploaded or executed.
**Use case** — Phase 5, promptly after functional recovery; repeat into a new snapshot if ingestion is delayed. Do not wait days to collect stopped-task details.
**Expected output** — matching new experiment, failover events, task timestamps and nonempty FIS/app event counts, ending `SERVER EVIDENCE SAVED: ...`. Old stopped tasks can also appear; identify replacements using baseline identities and creation times.
**If not** — retain partial files and the error. A failed check may mean the wrong experiment, stale baseline, dependencies still present or denied read access. Zero/delayed log records need a later export and source checks; they do not prove no fault occurred. No success verdict is inferred automatically.

**Feeds →** server evidence plus local `t07.log`, boot screenshots and target-health screenshots to the original overlap assessment. Keep local capture through terminal FIS state, RDS recovery, replacement DB success, two healthy targets and 120 seconds of healthy recovery. Download the JSON files through CloudShell Actions > Download file and place them in the fresh local attempt folder. Phase 7 remains optional additional corroboration; these Phase 5 core records are required.

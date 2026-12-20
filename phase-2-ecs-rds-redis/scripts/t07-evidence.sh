#!/usr/bin/env bash
# Legacy helper, superseded by T07-DIRECT-CLOUDSHELL.md at the user's request.
# Current workflow: paste inspected commands; no CloudShell file uploads.
# Usage: bash t07-evidence.sh before <new-directory>
#        bash t07-evidence.sh after <same-directory> <EXP-id>
set -euo pipefail
export AWS_PAGER=""
export AWS_DEFAULT_REGION=ap-southeast-1

fail() { printf 'STOP: %s\n' "$*" >&2; exit 1; }
trap 'printf "Evidence command failed at line %s; preserve saved files and inspect the error.\n" "$LINENO" >&2' ERR
for tool in aws jq date; do command -v "$tool" >/dev/null || fail "Missing tool: $tool"; done
mode="${1:-}"
run_dir="${2:-}"
[[ "$mode" == before || "$mode" == after ]] || fail 'Mode must be before or after.'
[[ -n "$run_dir" ]] || fail 'Supply the evidence directory.'
cluster=fis-ecs-cluster
db=fis-ecs-db

describe_tasks() {
  local arns_file="$1" output_prefix="$2" offset
  local -a task_arns
  mapfile -t task_arns < <(jq -r '.[]' "$arns_file")
  ((${#task_arns[@]} > 0)) || fail 'No task ARNs to describe.'
  for ((offset=0; offset<${#task_arns[@]}; offset+=100)); do
    aws ecs describe-tasks --cluster "$cluster" \
      --tasks "${task_arns[@]:offset:100}" --output json \
      > "${output_prefix}-${offset}.json"
  done
}

if [[ "$mode" == before ]]; then
  [[ ! -e "$run_dir" ]] || fail "Directory already exists: $run_dir. Choose a new attempt directory."
  mkdir -p "$run_dir"
  run_dir="$(cd "$run_dir" && pwd)"
  date -u '+%Y-%m-%dT%H:%M:%SZ' > "$run_dir/window-start.txt"
  date -u '+%s000' > "$run_dir/window-start-ms.txt"
  aws sts get-caller-identity --output json > "$run_dir/identity.json"
  jq -e '.Account == "<ACCOUNT_ID>"' "$run_dir/identity.json" >/dev/null \
    || fail 'Wrong AWS account for this kit.'
  aws resourcegroupstaggingapi get-resources --resource-type-filters rds:db \
    --tag-filters Key=Name,Values=fis-ecs-db \
    --query 'ResourceTagMappingList[].ResourceARN' --output json > "$run_dir/rds-targets.json"
  jq -e 'length == 1 and .[0] == "arn:aws:rds:ap-southeast-1:<ACCOUNT_ID>:db:fis-ecs-db"' \
    "$run_dir/rds-targets.json" >/dev/null || fail 'RDS tag must resolve to exactly the intended DB.'
  aws rds describe-db-instances --db-instance-identifier "$db" --output json \
    > "$run_dir/rds-before.json"
  jq -e '.DBInstances | length == 1 and .[0].DBInstanceStatus == "available" and .[0].MultiAZ == true' \
    "$run_dir/rds-before.json" >/dev/null || fail 'RDS must be available and Multi-AZ.'
  aws ecs describe-services --cluster "$cluster" --services app redis --output json \
    > "$run_dir/services-before.json"
  jq -e '(.failures | length) == 0 and (.services | length) == 2 and
    all(.services[]; .pendingCount == 0 and (.deployments | length) == 1 and
      .deployments[0].rolloutState == "COMPLETED" and
      (if .serviceName == "app" then .desiredCount == 2 and .runningCount == 2
       elif .serviceName == "redis" then .desiredCount == 1 and .runningCount == 1
       else false end))' "$run_dir/services-before.json" >/dev/null \
    || fail 'Services must be stable: app 2/2, redis 1/1, no pending deployment.'
  aws cloudwatch describe-alarms --alarm-names fis-ecs-app-down --output json \
    > "$run_dir/alarm-before.json"
  jq -e '.MetricAlarms | length == 1 and .[0].StateValue == "OK"' \
    "$run_dir/alarm-before.json" >/dev/null || fail 'Stop-condition alarm must be OK.'
  aws ecs list-tasks --cluster "$cluster" --service-name app --desired-status RUNNING \
    --output json > "$run_dir/task-arns-before.json"
  jq -e '.taskArns | length == 2' "$run_dir/task-arns-before.json" >/dev/null \
    || fail 'Expected exactly two original app tasks.'
  jq '.taskArns' "$run_dir/task-arns-before.json" > "$run_dir/original-task-arns.json"
  describe_tasks "$run_dir/original-task-arns.json" "$run_dir/tasks-before"
  jq -e '(.failures | length) == 0 and all(.tasks[]; .lastStatus == "RUNNING")' \
    "$run_dir/tasks-before-0.json" >/dev/null || fail 'Original tasks must be RUNNING.'
  printf 'PRECHECKS_SAVED\n' > "$run_dir/BASELINE-READY.txt"
  jq '.DBInstances[] | {id:.DBInstanceIdentifier,status:.DBInstanceStatus,multiAZ:.MultiAZ,
    primaryAZ:.AvailabilityZone,secondaryAZ:.SecondaryAvailabilityZone,endpoint:.Endpoint.Address}' \
    "$run_dir/rds-before.json"
  jq '.tasks[] | {taskArn,createdAt,startedAt,lastStatus}' "$run_dir/tasks-before-0.json"
  printf 'Baseline saved: %s\nStill verify two healthy ALB targets and 60s of healthy local HTTP capture before Start.\n' "$run_dir"
  exit 0
fi

[[ -f "$run_dir/BASELINE-READY.txt" ]] || fail 'Missing completed baseline in this directory.'
run_dir="$(cd "$run_dir" && pwd)"
exp_id="${3:-}"
[[ "$exp_id" =~ ^EXP[A-Za-z0-9]+$ ]] || fail 'Supply the new experiment ID, starting EXP.'
out="$run_dir/after-$(date -u '+%Y%m%dT%H%M%SZ')"
[[ ! -e "$out" ]] || fail 'A snapshot already exists for this second; retry later.'
mkdir "$out"
date -u '+%Y-%m-%dT%H:%M:%SZ' > "$out/observed-at.txt"
date -u '+%s000' > "$out/window-end-ms.txt"
start_time="$(cat "$run_dir/window-start.txt")"
start_ms="$(cat "$run_dir/window-start-ms.txt")"
end_time="$(cat "$out/observed-at.txt")"
end_ms="$(cat "$out/window-end-ms.txt")"
aws fis get-experiment --id "$exp_id" --output json > "$out/fis-experiment.json"
jq -e '.experiment.actions | to_entries | length == 2 and
  all(.[]; ((.value.startAfter // []) | length) == 0) and
  any(.[]; .value.actionId == "aws:rds:reboot-db-instances" and .value.parameters.forceFailover == "true") and
  any(.[]; .value.actionId == "aws:ecs:stop-task")' "$out/fis-experiment.json" >/dev/null \
  || fail 'Experiment is not the intended two-action T07 rerun. Check the supplied ID.'
exp_start="$(jq -r '.experiment.startTime // .experiment.creationTime' "$out/fis-experiment.json")"
(( $(date -u -d "$exp_start" '+%s') >= start_ms / 1000 )) \
  || fail 'Experiment predates this baseline; check the ID.'
aws rds describe-events --source-type db-instance --source-identifier "$db" \
  --start-time "$start_time" --end-time "$end_time" --output json > "$out/rds-events.json"
aws rds describe-db-instances --db-instance-identifier "$db" --output json > "$out/rds-after.json"
aws ecs describe-services --cluster "$cluster" --services app redis --output json > "$out/services-after.json"
aws ecs list-tasks --cluster "$cluster" --service-name app --desired-status RUNNING \
  --output json > "$out/task-arns-running.json"
aws ecs list-tasks --cluster "$cluster" --service-name app --desired-status STOPPED \
  --output json > "$out/task-arns-stopped.json"
jq -s '[.[].taskArns[]] | unique' "$run_dir/task-arns-before.json" \
  "$out/task-arns-running.json" "$out/task-arns-stopped.json" > "$out/all-task-arns.json"
describe_tasks "$out/all-task-arns.json" "$out/tasks"
jq -s '{tasks:[.[].tasks[]],failures:[.[].failures[]]}' "$out"/tasks-*.json > "$out/tasks-combined.json"
jq --slurpfile old "$run_dir/original-task-arns.json" \
  '[.tasks[] | select(.taskArn as $arn | ($old[0] | index($arn)) == null) |
    {taskArn,createdAt,startedAt,lastStatus,stoppedAt,stoppedReason}]' \
  "$out/tasks-combined.json" > "$out/non-baseline-tasks.json"

# Export entire bounded streams/groups, not a filtered handful of matching events.
log_errors=0
aws logs filter-log-events --log-group-name /fis-ecs/experiments \
  --log-stream-names "/aws/fis/$exp_id" --start-time "$start_ms" --end-time "$end_ms" \
  --output json > "$out/fis-log.json" || log_errors=$((log_errors+1))
aws logs filter-log-events --log-group-name /fis-ecs/app \
  --start-time "$start_ms" --end-time "$end_ms" --output json \
  > "$out/app-log.json" || log_errors=$((log_errors+1))
jq -r '.Events | sort_by(.Date)[] | [.Date,.Message] | @tsv' "$out/rds-events.json"
jq '.DBInstances[] | {id:.DBInstanceIdentifier,status:.DBInstanceStatus,
  primaryAZ:.AvailabilityZone,secondaryAZ:.SecondaryAvailabilityZone,endpoint:.Endpoint.Address}' "$out/rds-after.json"
cat "$out/non-baseline-tasks.json"
printf 'Snapshot saved: %s\n' "$out"
if command -v zip >/dev/null; then
  zip_path="${run_dir}-$(basename "$out").zip"
  (cd "$(dirname "$run_dir")" && zip -qr "$zip_path" "$(basename "$run_dir")")
  printf 'Download this file using CloudShell Actions > Download file:\n%s\n' "$zip_path"
fi
((log_errors == 0)) || fail 'One or more log exports failed; inspect AWS errors and retry after fixing access/log availability.'
printf 'Check FIS/app event counts and failover start/completion. Empty or delayed records are not proof of no fault; repeat after ingestion settles. No PASS is inferred by this exporter.\n'

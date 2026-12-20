#!/usr/bin/env bash
#
# Collect AWS FIS POC evidence (CLI artifacts) into evidence/<timestamp>/.
# Run this BEFORE `terraform destroy`, while the resources still exist.
#
# Best run from AWS CloudShell (already authenticated, has aws cli + jq) or any
# shell where the AWS CLI is configured. Terraform outputs are used when the
# `terraform` binary is available; otherwise set the env vars below.
#
# Env overrides: REGION, INSTANCE_ID, NAMESPACE, CONTAINER, ALARM, HOURS
#   HOURS = how far back to pull metrics (default 6)
#
# Usage:
#   bash scripts/collect-evidence.sh
#   HOURS=12 bash scripts/collect-evidence.sh
set -uo pipefail

HOURS="${HOURS:-6}"
STAMP="$(date -u +%Y%m%d-%H%M%S)"
OUT="evidence/$STAMP"
mkdir -p "$OUT"

tf_out() { command -v terraform >/dev/null 2>&1 && terraform output -raw "$1" 2>/dev/null; }

if command -v terraform >/dev/null 2>&1; then
  terraform output -json > "$OUT/terraform-outputs.json" 2>/dev/null || true
fi

REGION="${REGION:-$(tf_out region || echo ap-southeast-1)}"
INSTANCE_ID="${INSTANCE_ID:-$(tf_out instance_id || echo)}"
NAMESPACE="${NAMESPACE:-$(tf_out health_metric_namespace || echo FISPOC)}"
CONTAINER="${CONTAINER:-$(tf_out container_name || echo fis-nginx)}"
ALARM="${ALARM:-$(tf_out health_alarm_name || echo)}"

START="$(date -u -d "$HOURS hours ago" +%Y-%m-%dT%H:%M:%SZ)"
END="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

{
  echo "FIS POC evidence collection"
  echo "Collected (UTC): $STAMP"
  echo "Region:          $REGION"
  echo "Instance:        $INSTANCE_ID"
  echo "Namespace:       $NAMESPACE"
  echo "Container:       $CONTAINER"
  echo "Alarm:           $ALARM"
  echo "Metric window:   $START .. $END"
} | tee "$OUT/manifest.txt"

echo "==> FIS experiments"
aws fis list-experiments --region "$REGION" > "$OUT/fis-list-experiments.json" 2>/dev/null || true
IDS="$(aws fis list-experiments --region "$REGION" --query 'experiments[].id' --output text 2>/dev/null || true)"
for id in $IDS; do
  echo "    experiment $id"
  aws fis get-experiment --experiment-id "$id" --region "$REGION" \
    > "$OUT/fis-experiment-$id.json" 2>/dev/null || true
  aws fis list-experiment-resolved-targets --experiment-id "$id" --region "$REGION" \
    > "$OUT/fis-targets-$id.json" 2>/dev/null || true
done

echo "==> CloudWatch metrics"
aws cloudwatch get-metric-statistics --region "$REGION" \
  --namespace "$NAMESPACE" --metric-name AppHealth \
  --dimensions Name=InstanceId,Value="$INSTANCE_ID" \
  --start-time "$START" --end-time "$END" --period 60 --statistics Minimum \
  > "$OUT/apphealth-metric.json" 2>/dev/null || true

aws cloudwatch get-metric-statistics --region "$REGION" \
  --namespace AWS/EC2 --metric-name CPUUtilization \
  --dimensions Name=InstanceId,Value="$INSTANCE_ID" \
  --start-time "$START" --end-time "$END" --period 60 --statistics Maximum \
  > "$OUT/cpu-metric.json" 2>/dev/null || true

echo "==> Alarm state + history"
if [ -n "$ALARM" ]; then
  aws cloudwatch describe-alarms --region "$REGION" --alarm-names "$ALARM" \
    > "$OUT/alarm-state.json" 2>/dev/null || true
  aws cloudwatch describe-alarm-history --region "$REGION" --alarm-name "$ALARM" \
    --start-time "$START" --end-time "$END" \
    > "$OUT/alarm-history.json" 2>/dev/null || true
fi

echo "" | tee -a "$OUT/manifest.txt"
echo "CLI artifacts written to $OUT" | tee -a "$OUT/manifest.txt"
echo "Next: capture the SCREENSHOTS listed in docs/EVIDENCE.md (dashboard, FIS console, SSM session)." | tee -a "$OUT/manifest.txt"

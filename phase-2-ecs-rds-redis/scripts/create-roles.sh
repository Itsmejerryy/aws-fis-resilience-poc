#!/usr/bin/env bash
# Provision the five FIS kit IAM roles in dependency order from kit/iam/*.json.
# Usage: bash create-roles.sh [path-to-iam-dir]   (default: ../iam relative to this script)
# Idempotent: existing roles are skipped at create time, inline policies are overwritten,
# already-attached managed policies are tolerated. Run from any shell with AWS credentials
# (CloudShell's default tab is fine - IAM is a global API).
set -euo pipefail

IAM_DIR="${1:-$(cd "$(dirname "$0")/../iam" && pwd)}"
ROLES="fis-ecs-managed-instance fis-ecs-automation fis-ecs-exec fis-ecs-task fis-ecs-experiment"

for role in $ROLES; do
  f="$IAM_DIR/$role.json"
  if [ ! -f "$f" ]; then echo "ERROR: $f not found" >&2; exit 1; fi

  python3 - "$f" "/tmp/$role.trust.json" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1]))
json.dump(doc["trustPolicy"], open(sys.argv[2], "w"))
PY

  if aws iam get-role --role-name "$role" >/dev/null 2>&1; then
    echo "== $role: exists, refreshing policies"
  else
    aws iam create-role --role-name "$role" \
      --description "FIS kit role (runbook section 6)" \
      --assume-role-policy-document "file:///tmp/$role.trust.json" >/dev/null
    echo "== $role: created"
  fi

  for arn in $(python3 -c 'import json,sys; print(" ".join(json.load(open(sys.argv[1])).get("managedPolicies", [])))' "$f"); do
    if aws iam attach-role-policy --role-name "$role" --policy-arn "$arn" 2>/tmp/attach.err; then
      echo "   attached $arn"
    elif grep -q EntityAlreadyExists /tmp/attach.err; then
      echo "   already attached $arn"
    else
      cat /tmp/attach.err >&2; exit 1
    fi
  done

  for pname in $(python3 -c 'import json,sys; print(" ".join(json.load(open(sys.argv[1])).get("inlinePolicies", {})))' "$f"); do
    python3 - "$f" "/tmp/$role.inline.json" "$pname" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1]))
json.dump(doc["inlinePolicies"][sys.argv[3]], open(sys.argv[2], "w"))
PY
    aws iam put-role-policy --role-name "$role" --policy-name "$pname" \
      --policy-document "file:///tmp/$role.inline.json" >/dev/null
    echo "   inline policy $pname set"
  done
done

echo
echo "All five roles provisioned:"
for role in $ROLES; do
  echo "  $role -> $(aws iam get-role --role-name "$role" --query 'Role.Arn' --output text)"
done

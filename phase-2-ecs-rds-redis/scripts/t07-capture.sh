#!/usr/bin/env bash
# Run in LOCAL bash (WSL); no AWS operations.
set -euo pipefail
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
run_dir="$script_dir/../evidence/t07-failover-new-task/rerun-01"
mkdir -p "$run_dir"
run_dir="$(cd "$run_dir" && pwd)"
alb="${ALB_DNS:?set ALB_DNS to the internal ALB DNS name}"
fail() { printf 'STOP: %s\n' "$*" >&2; exit 1; }
case "${1:-}" in
  start)
    for tool in setsid nohup ps pgrep curl; do command -v "$tool" >/dev/null || fail "Missing $tool; use WSL."; done
    [[ ! -e "$run_dir/t07.log" && ! -e "$run_dir/t07-writer.pid" ]] \
      || fail 'This attempt already has a transcript or PID file. Do not overwrite it.'
    if pgrep -af '[s]tatus-loop\.sh.*t07\.log'; then
      fail 'An existing T07 writer is present. Identify and stop that capture before starting another.'
    fi
    nohup setsid bash "$script_dir/status-loop.sh" "$alb" "$run_dir/t07.log" \
      > "$run_dir/t07-capture.out" 2>&1 < /dev/null &
    writer_pid=$!
    printf '%s\n' "$writer_pid" > "$run_dir/t07-writer.pid"
    sleep 3
    kill -0 "$writer_pid" 2>/dev/null || fail "Writer exited; inspect $run_dir/t07-capture.out"
    pgid="$(ps -p "$writer_pid" -o pgid= | tr -d '[:space:]')"
    [[ "$pgid" == "$writer_pid" ]] || fail 'Writer did not obtain its own process group; inspect before stopping.'
    [[ -s "$run_dir/t07.log" ]] || fail 'Transcript is empty; inspect capture output.'
    ps -p "$writer_pid" -o pid=,pgid=,args=
    wc -l "$run_dir/t07.log"
    printf 'Capture started: %s\n' "$run_dir/t07.log"
    ;;
  stop)
    [[ -f "$run_dir/t07-writer.pid" ]] || fail 'Missing PID file; identify the actual writer before stopping.'
    writer_pid="$(cat "$run_dir/t07-writer.pid")"
    [[ "$writer_pid" =~ ^[0-9]+$ && "$writer_pid" -gt 1 ]] || fail 'Invalid PID file.'
    command_line="$(ps -p "$writer_pid" -o args=)" || fail 'Saved PID is no longer running; do not kill a different process.'
    pgid="$(ps -p "$writer_pid" -o pgid= | tr -d '[:space:]')"
    [[ "$pgid" == "$writer_pid" && "$command_line" == *"$script_dir/status-loop.sh"* &&
       "$command_line" == *"$run_dir/t07.log"* ]] || fail 'PID, process group or command does not match this capture.'
    kill -TERM -- "-$writer_pid"
    sleep 2
    if ps -eo pgid=,args= | awk -v id="$writer_pid" '$1 == id {print; found=1} END {exit !found}'; then
      fail 'Process group still exists; inspect the listed processes before another attempt.'
    fi
    printf 'Stopped only this attempt process group. Transcript retained: %s\n' "$run_dir/t07.log"
    ;;
  status)
    if [[ -f "$run_dir/t07-writer.pid" ]]; then
      ps -p "$(cat "$run_dir/t07-writer.pid")" -o pid=,pgid=,args= || true
    fi
    [[ ! -f "$run_dir/t07.log" ]] || wc -l "$run_dir/t07.log"
    ;;
  *) fail 'Usage: bash t07-capture.sh start|status|stop' ;;
esac

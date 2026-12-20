#!/usr/bin/env bash
# Section 14 request loop. Usage: ./status-loop.sh <alb-dns> [tNN.log]
ALB_DNS="${1:?usage: status-loop.sh <alb-dns> [logfile]}"
LOG="${2:-status.log}"
while true; do
  printf '%s ' "$(TZ=Asia/Manila date +'%FT%T%z')"
  curl -sk -m 5 -w ' http=%{http_code} t=%{time_total}\n' "https://$ALB_DNS/status"
  sleep 1
done | tee "$LOG"

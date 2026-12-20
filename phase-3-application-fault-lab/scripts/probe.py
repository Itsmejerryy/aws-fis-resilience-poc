"""Probe sidecar for the AWS lab: calls this task's own /status about once a second
and writes one JSON line per request to stdout (CloudWatch Logs, stream prefix probe/).

Each task's probe only reaches its own app over localhost, so the records show
which task was faulted. This is not ALB traffic distribution.
"""
import json
import os
import time
import urllib.error
import urllib.request
from datetime import datetime, timezone

URL = os.environ.get("PROBE_URL", "http://127.0.0.1:8080/status")
INTERVAL = float(os.environ.get("PROBE_INTERVAL_SECONDS", "1"))


def probe_once(url=URL, opener=urllib.request.urlopen):
    record = dict(event="probe", timestamp=datetime.now(timezone.utc).isoformat(),
                  http_status=0, transport_error=None)
    started = time.perf_counter()
    try:
        try:
            response = opener(url, timeout=5)
        except urllib.error.HTTPError as error:
            response = error
        with response:
            record["http_status"] = response.code
            record["request_id"] = response.headers.get("X-Request-ID")
            body = json.loads(response.read().decode("utf-8", errors="replace"))
            for key in ("task", "state", "db", "db_origin", "redis",
                        "injected", "injected_delay_ms"):
                record[key] = body.get(key)
    except Exception as error:
        record["transport_error"] = type(error).__name__
    record["elapsed_ms"] = round((time.perf_counter() - started) * 1000, 3)
    return record


def main():
    while True:
        started = time.monotonic()
        print(json.dumps(probe_once(), separators=(",", ":")), flush=True)
        time.sleep(max(0.0, INTERVAL - (time.monotonic() - started)))


if __name__ == "__main__":
    main()

"""Finite foreground capture. Run detached via Docker Compose -d if desired."""
import argparse
import json
import os
import time
import urllib.error
import urllib.request
from datetime import datetime, timezone
from pathlib import Path


def utc():
    return datetime.now(timezone.utc).isoformat()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--seconds", type=int, default=360)
    parser.add_argument("--interval", type=float, default=0.25)
    args = parser.parse_args()
    if args.seconds <= 0 or args.interval < 0:
        parser.error("duration must be positive and interval nonnegative")
    args.out.mkdir(parents=True, exist_ok=False)
    (args.out / "writer.json").write_text(json.dumps(dict(pid=os.getpid(), started_at=utc())))
    endpoints = ["http://app-a:8080/status", "http://app-b:8080/status"]
    deadline = time.monotonic() + args.seconds
    with (args.out / "requests.jsonl").open("x", encoding="utf-8", buffering=1) as stream:
        index = 0
        while time.monotonic() < deadline:
            url = endpoints[index % len(endpoints)]
            index += 1
            record = dict(started_at=utc(), url=url, transport_error=None)
            started = time.perf_counter()
            try:
                try:
                    response = urllib.request.urlopen(url, timeout=5)
                except urllib.error.HTTPError as error:
                    response = error
                with response:
                    body = response.read().decode("utf-8", errors="replace")
                    record.update(http_status=response.code,
                                  request_id=response.headers.get("X-Request-ID"),
                                  body=json.loads(body))
            except Exception as error:
                record.update(http_status=0, transport_error=type(error).__name__)
            record.update(completed_at=utc(), elapsed_ms=round(
                (time.perf_counter() - started) * 1000, 3))
            stream.write(json.dumps(record) + "\n")
            time.sleep(args.interval)
    (args.out / "finished.json").write_text(json.dumps(dict(completed_at=utc(), requests=index)))
    print(json.dumps(dict(out=str(args.out), requests=index, complete=True)))


if __name__ == "__main__":
    main()

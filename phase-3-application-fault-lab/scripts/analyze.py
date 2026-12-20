"""Descriptive counts only. This tool does not automatically award a PASS."""
import argparse
import collections
import json
from pathlib import Path


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("capture", type=Path)
    args = parser.parse_args()
    rows = [json.loads(line) for line in args.capture.read_text().splitlines() if line.strip()]
    result = dict(requests=len(rows), http=dict(collections.Counter(
        str(row["http_status"]) for row in rows)),
        tasks=dict(collections.Counter(row.get("body", {}).get("task", "unknown") for row in rows)),
        first=rows[0]["started_at"] if rows else None,
        last=rows[-1]["completed_at"] if rows else None,
        peak_ms=max((row["elapsed_ms"] for row in rows), default=None),
        verdict="NOT ASSESSED: correlate requests with worker logs and control timestamps")
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()

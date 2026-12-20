"""Explicit local operator tool, serialized with a Linux file lock.

This is a local adapter, not the future DynamoDB/SSM Automation controller.
"""
import argparse
import fcntl
import json
import os
import sys
import tempfile
import time
import uuid
from datetime import datetime, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "app"))
from fault_config import ENVIRONMENT, validate


def timestamp(value):
    return datetime.fromtimestamp(value, timezone.utc).isoformat()


def write_atomic(path, data):
    descriptor, filename = tempfile.mkstemp(dir=path.parent, prefix=".control-")
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as stream:
            json.dump(data, stream)
            stream.flush()
            os.fsync(stream.fileno())
        os.chmod(filename, 0o644)
        os.replace(filename, path)
    finally:
        if os.path.exists(filename):
            os.unlink(filename)


def change(path, args):
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.with_suffix(".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        current = json.loads(path.read_text()) if path.exists() else None
        if args.operation == "show":
            if current is None:
                raise ValueError("control is not initialized")
            return current
        if args.operation == "init" and current is not None:
            return current  # Never reset an existing run during setup.
        if args.operation == "enable":
            if current and current.get("enabled"):
                # An expired, well-formed control can be superseded. An invalid
                # enabled document requires an explicit operator disable first.
                expiry = datetime.fromisoformat(current["expires_at"]).timestamp()
                if expiry > time.time():
                    raise ValueError("another local run is active; disable it first")
            now = time.time()
            raw = dict(schema_version=1, environment=ENVIRONMENT,
                       version=str(uuid.uuid4()), run_id=args.run_id or str(uuid.uuid4()),
                       enabled=True, fault=args.fault, target_task_arn=args.target,
                       request_percentage=args.percentage, delay_ms=args.delay_ms,
                       issued_at=timestamp(now), expires_at=timestamp(now + args.seconds))
        else:
            if args.run_id and current and current.get("run_id") != args.run_id:
                raise ValueError("run ownership mismatch; no change made")
            raw = dict(schema_version=1, environment=ENVIRONMENT,
                       version=str(uuid.uuid4()),
                       run_id=(current or {}).get("run_id", "local-baseline"), enabled=False)
        validate(raw)
        write_atomic(path, raw)
        return raw


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("operation", choices=["init", "enable", "disable", "show"])
    parser.add_argument("--path", type=Path, default=Path("/control/active.json"))
    parser.add_argument("--fault", choices=["db_operation_exception", "processing_delay"],
                        default="db_operation_exception")
    parser.add_argument("--target", choices=["local:app-a", "local:app-b"], default="local:app-a")
    parser.add_argument("--percentage", type=int, default=20)
    parser.add_argument("--delay-ms", type=int, default=0)
    parser.add_argument("--seconds", type=int, choices=range(1, 121), default=120)
    parser.add_argument("--run-id")
    args = parser.parse_args()
    try:
        print(json.dumps(change(args.path, args), indent=2))
    except (ValueError, KeyError, OSError) as error:
        parser.exit(1, f"Control unchanged: {error}\n")


if __name__ == "__main__":
    main()

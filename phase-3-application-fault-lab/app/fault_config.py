"""Fault control: validation, deterministic selection and the per-worker reader.

Two control sources share the same validation and expiry rules:
  * local  - a JSON file written by scripts/control.py (Docker Compose lab)
  * aws    - an SSM Parameter Store String parameter written by the
             FIS-started SSM Automation document (ECS Fargate lab)
"""
import hashlib
import json
import math
import os
import re
import threading
import time
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path

from telemetry import emit

LOCAL_ENVIRONMENT = "fis-app-lab-local"
AWS_ENVIRONMENT = "fis-app-lab-aws"
ENVIRONMENT = (AWS_ENVIRONMENT if os.environ.get("LAB_ENVIRONMENT") == AWS_ENVIRONMENT
               else LOCAL_ENVIRONMENT)
TASKS = {"local:app-a", "local:app-b"}
# Only tasks of the dedicated lab cluster can ever be targeted in AWS mode.
AWS_TASK = re.compile(r"^arn:aws:ecs:[a-z0-9-]+:\d{12}:task/fis-app-lab-cluster/[0-9a-f]{32}$")
MAX_DURATION = 120
MAX_AGE = 5


def valid_task(task):
    if ENVIRONMENT == AWS_ENVIRONMENT:
        return isinstance(task, str) and bool(AWS_TASK.match(task))
    return task in TASKS


class ParameterSource:
    """Reads the control parameter. The boto3 client is created lazily inside the
    worker's polling thread, i.e. after Gunicorn forks, never in the master."""

    def __init__(self, name):
        self.name = name
        self.client = None

    def __call__(self):
        if self.client is None:
            import boto3
            from botocore.config import Config
            self.client = boto3.client("ssm", config=Config(
                connect_timeout=1, read_timeout=1, retries={"total_max_attempts": 1}))
        return self.client.get_parameter(Name=self.name)["Parameter"]["Value"]


def parse_time(value):
    if not isinstance(value, str):
        raise ValueError("timestamp must be a string")
    result = datetime.fromisoformat(value.replace("Z", "+00:00"))
    if result.tzinfo is None:
        raise ValueError("timezone is required")
    return result.timestamp()


@dataclass(frozen=True)
class Control:
    version: str
    run_id: str
    enabled: bool
    fault: str = ""
    target_task_arn: str = ""
    percentage: int = 0
    delay_ms: int = 0
    expires_at: float = 0


def validate(raw, now=None):
    now = time.time() if now is None else now
    if not isinstance(raw, dict):
        raise ValueError("control must be an object")
    if type(raw.get("schema_version")) is not int or raw["schema_version"] != 1:
        raise ValueError("unsupported schema")
    if raw.get("environment") != ENVIRONMENT:
        raise ValueError("wrong environment")
    if type(raw.get("enabled")) is not bool:
        raise ValueError("enabled must be a boolean")
    for key in ("run_id", "version"):
        if not isinstance(raw.get(key), str) or not 1 <= len(raw[key]) <= 100:
            raise ValueError("missing or invalid " + key)
    if not raw["enabled"]:
        return Control(raw["version"], raw["run_id"], False)
    if raw.get("fault") not in {"db_operation_exception", "processing_delay"}:
        raise ValueError("unsupported fault")
    if not valid_task(raw.get("target_task_arn")):
        raise ValueError("target is not a lab task")
    percentage = raw.get("request_percentage")
    delay = raw.get("delay_ms")
    if type(percentage) is not int or not 1 <= percentage <= 100:
        raise ValueError("percentage must be an integer from 1 to 100")
    if type(delay) is not int or not 0 <= delay <= 2000:
        raise ValueError("delay must be an integer from 0 to 2000 ms")
    if raw["fault"] == "db_operation_exception" and delay != 0:
        raise ValueError("DB exception cannot include a delay")
    if raw["fault"] == "processing_delay" and delay == 0:
        raise ValueError("processing delay must be positive")
    issued, expiry = parse_time(raw.get("issued_at")), parse_time(raw.get("expires_at"))
    if not all(math.isfinite(x) for x in (issued, expiry)):
        raise ValueError("invalid time")
    if issued > now + 1 or not 0 < expiry - issued <= MAX_DURATION:
        raise ValueError("future control or duration outside limit")
    if expiry <= now:
        raise ValueError("expired control")
    return Control(raw["version"], raw["run_id"], True, raw["fault"],
                   raw["target_task_arn"], percentage, delay, expiry)


def selected(control, request_id):
    seed = f"{control.run_id}|{request_id}|{control.fault}".encode()
    bucket = int.from_bytes(hashlib.sha256(seed).digest()[:8], "big") % 10000
    return bucket < control.percentage * 100


@dataclass(frozen=True)
class Snapshot:
    control: Control
    read_at: float
    deadline: float


class Reader:
    def __init__(self, source, task, enabled, wall=time.time, mono=time.monotonic):
        # source: a file path (local lab) or a callable returning the JSON text.
        self.source = source if callable(source) else None
        self.path = None if callable(source) else Path(source)
        self.task, self.enabled = task, enabled
        self.wall, self.mono = wall, mono
        self.lock = threading.Lock()
        self.snapshot = None
        self.last_event = None
        self.started = False
        self.stop_event = threading.Event()

    def poll(self):
        try:
            text = self.source() if self.source else self.path.read_text(encoding="utf-8")
            raw = json.loads(text)
            control = validate(raw, self.wall())
            now = self.mono()
            with self.lock:
                previous = self.snapshot
                deadline = now + max(0, control.expires_at - self.wall())
                if previous and previous.control == control:
                    deadline = min(deadline, previous.deadline)
                self.snapshot = Snapshot(control, now, deadline)
            event = "config_applied" if control.enabled else "config_disabled"
            key = (event, control.version)
            if key != self.last_event:
                emit(event, task=self.task, run_id=control.run_id,
                     config_version=control.version, fault=control.fault,
                     target_task_arn=control.target_task_arn,
                     targeted=bool(control.enabled and control.target_task_arn == self.task))
                self.last_event = key
        except Exception as error:
            # An invalid control is immediately disabled. Read failures also
            # disable immediately, stricter than the five-second age limit.
            with self.lock:
                self.snapshot = None
            key = ("config_read_error", type(error).__name__)
            if key != self.last_event:
                emit("config_read_error", task=self.task, error_type=key[1])
                self.last_event = key

    def active(self):
        if not self.enabled or not valid_task(self.task):
            return None
        with self.lock:
            snap = self.snapshot
        if not snap or not snap.control.enabled:
            return None
        now = self.mono()
        if now - snap.read_at > MAX_AGE or now >= snap.deadline:
            return None
        if self.wall() >= snap.control.expires_at:
            return None
        return snap.control

    def same_active(self, control):
        return self.active() == control

    def start(self):
        if self.started:
            return
        self.started = True
        self.poll()
        emit("worker_ready", task=self.task, lab_enabled=self.enabled)

        def loop():
            while not self.stop_event.wait(2):
                self.poll()

        threading.Thread(target=loop, daemon=True, name="lab-control").start()

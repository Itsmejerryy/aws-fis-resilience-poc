"""Isolated derivative of kit/app/app.py; provenance is in baseline/SOURCE.json.

Two modes, chosen by LAB_ENVIRONMENT:
  * fis-app-lab-local - Docker Compose lab; control file; dependencies `db`/`redis`
  * fis-app-lab-aws   - ECS Fargate lab; Parameter Store control; dependencies are
                        the in-task sidecars on 127.0.0.1; task identity comes only
                        from the ECS task metadata endpoint
Neither mode can reach the T-series fis-ecs database, Redis or tasks.
"""
import json
import os
import time
import urllib.request
import uuid
from contextlib import closing

import psycopg2
import redis
from flask import Flask, g, jsonify, request

from fault_config import AWS_ENVIRONMENT, ENVIRONMENT, ParameterSource, Reader, selected
from faults import SimulatedDatabaseError, processing_delay
from telemetry import emit, utc_now

app = Flask(__name__)
ENV = os.environ.get("LAB_ENVIRONMENT", "")
AWS = ENV == AWS_ENVIRONMENT
ENABLED = os.environ.get("FAULT_LAB_ENABLED", "false").lower() == "true"
# Required dependency hosts per mode: (database, redis).
DEPENDENCY_HOSTS = ("127.0.0.1", "127.0.0.1") if AWS else ("db", "redis")
CONTROL_SOURCE = (
    ParameterSource(os.environ.get("FAULT_CONTROL_PARAMETER", "/fis-app-lab/control/active-fault"))
    if AWS else os.environ.get("FAULT_CONTROL_FILE", "/control/active.json"))
# In AWS mode the identity is resolved per worker in start_control(); never from env.
reader = Reader(CONTROL_SOURCE, "" if AWS else os.environ.get("LAB_TASK_ID", ""),
                ENABLED and ENV == ENVIRONMENT)


def validate_dependencies():
    # Refuses any configuration that could point at the T-series/AWS DB or Redis.
    if ENV != ENVIRONMENT:
        raise RuntimeError("LAB_ENVIRONMENT must be fis-app-lab-local or fis-app-lab-aws")
    if (os.environ.get("DB_HOST"), os.environ.get("REDIS_HOST")) != DEPENDENCY_HOSTS:
        raise RuntimeError("lab dependencies must be %s and %s" % DEPENDENCY_HOSTS)


def resolve_aws_task():
    """This task's ARN from ECS task metadata v4, or "" (injection then stays off)."""
    uri = os.environ.get("ECS_CONTAINER_METADATA_URI_V4")
    if not uri:
        return ""
    try:
        with urllib.request.urlopen(uri + "/task", timeout=2) as response:
            return str(json.loads(response.read()).get("TaskARN", ""))
    except Exception:
        return ""


def start_control():
    validate_dependencies()
    if AWS:
        reader.task = resolve_aws_task()
        if not reader.task:
            emit("task_identity_error", detail="no ECS task metadata; injection disabled")
    reader.start()


@app.before_request
def request_begin():
    g.request_id = str(uuid.uuid4())
    g.started_at, g.started = utc_now(), time.perf_counter()
    g.details = dict(selected=False, injected=False, injected_delay_ms=0)


@app.after_request
def request_end(response):
    response.headers["X-Request-ID"] = g.request_id
    emit("request", task=reader.task, request_id=g.request_id, path=request.path,
         started_at=g.started_at, completed_at=utc_now(),
         http_status=response.status_code,
         elapsed_ms=round((time.perf_counter() - g.started) * 1000, 3),
         **g.details)
    return response


def check_db(inject):
    started = time.perf_counter()
    try:
        if inject:
            raise SimulatedDatabaseError("lab operation failure")
        with closing(psycopg2.connect(host=DEPENDENCY_HOSTS[0], dbname="labdb", user="lab",
                              password=os.environ["DB_PASSWORD"],
                              connect_timeout=2)) as conn:
            with conn.cursor() as cursor:
                cursor.execute("SELECT 1")
                cursor.fetchone()
        result, origin, error = "ok", "real", None
    except Exception as exc:
        result, origin, error = "down", ("simulated" if isinstance(
            exc, SimulatedDatabaseError) else "real"), type(exc).__name__
    return result, round((time.perf_counter() - started) * 1000, 3), origin, error


def check_redis():
    started = time.perf_counter()
    client = redis.Redis(host=DEPENDENCY_HOSTS[1], socket_connect_timeout=2, socket_timeout=2)
    try:
        client.ping()
        state = "ok"
    except Exception:
        state = "down"
    finally:
        client.close()
    return state, round((time.perf_counter() - started) * 1000, 3)


@app.get("/health")
def health():
    return "ok", 200


@app.get("/status")
def status():
    control = reader.active()
    choose = bool(control and control.target_task_arn == reader.task and
                  selected(control, g.request_id))
    if control:
        g.details.update(run_id=control.run_id, config_version=control.version,
                         fault=control.fault, selected=choose)
    inject_db = False
    if choose and control.fault == "processing_delay":
        waiting, interrupted = processing_delay(reader, control)
        g.details.update(injected=True, injected_delay_ms=waiting,
                         delay_interrupted=interrupted)
    elif choose and control.fault == "db_operation_exception":
        # Recheck immediately before the hook; disable can happen mid-request.
        inject_db = reader.same_active(control)
        g.details["injected"] = inject_db
    db, db_ms, origin, error = check_db(inject_db)
    cache, cache_ms = check_redis()
    g.details.update(db=db, redis=cache, db_ms=db_ms, redis_ms=cache_ms,
                     db_origin=origin, error_type=error)
    state = "unhealthy" if db == "down" else "degraded" if cache == "down" else "healthy"
    return jsonify(db=db, db_ms=db_ms, db_origin=origin, redis=cache, redis_ms=cache_ms,
                   state=state, task=reader.task, injected=g.details["injected"],
                   injected_delay_ms=g.details["injected_delay_ms"]), 503 if db == "down" else 200

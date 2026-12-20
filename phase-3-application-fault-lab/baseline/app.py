"""Minimal Flask app for the FIS ECS resilience POC.

Endpoints:
  /health  -> always HTTP 200. Used by the ALB target group; intentionally never
              touches DB or Redis so targets stay healthy during DB/Redis faults
              (runbook tests 3, 4, 13, 14).
  /status  -> dependency report consumed by the request loop and every test's
              "what to confirm" column.

Environment variables (set in the fis-ecs-app task definition):
  DB_HOST, DB_NAME, DB_USER, DB_PASSWORD  RDS PostgreSQL connection
  REDIS_HOST                              Redis DNS name (Cloud Map)
  SECRET_ARN                              optional. When set, a background thread
                                          refreshes the DB password from Secrets
                                          Manager every SECRET_REFRESH_SECONDS and
                                          keeps the last good value if the fetch
                                          fails. This is what makes FIS tests
                                          8, 9 and 10 meaningful for running tasks.
"""

import json
import os
import socket
import threading
import time
import urllib.request
from datetime import datetime, timezone

import boto3
from botocore.config import Config
import psycopg2
import redis
from flask import Flask, jsonify

DB_HOST = os.environ.get("DB_HOST", "localhost")
DB_NAME = os.environ.get("DB_NAME", "appdb")
DB_USER = os.environ.get("DB_USER", "app")
REDIS_HOST = os.environ.get("REDIS_HOST", "redis.fis.local")
REDIS_PORT = int(os.environ.get("REDIS_PORT", "6379"))
SECRET_ARN = os.environ.get("SECRET_ARN", "")
SECRET_REFRESH_SECONDS = int(os.environ.get("SECRET_REFRESH_SECONDS", "30"))
AWS_REGION = os.environ.get("AWS_REGION", os.environ.get("AWS_DEFAULT_REGION", "ap-southeast-1"))
CONNECT_TIMEOUT_S = 2  # the runbook's 2 s connect timeout

# Mutable holder so the secret refresher thread can swap the password in place.
db_password = [os.environ.get("DB_PASSWORD", "")]

app = Flask(__name__)

_TASK_ID_CACHE = None


def task_id():
    """Return this task's ARN (hostname as fallback) so /status shows which task answered."""
    global _TASK_ID_CACHE
    if _TASK_ID_CACHE is None:
        metadata_uri = os.environ.get("ECS_CONTAINER_METADATA_URI_V4")
        try:
            with urllib.request.urlopen(metadata_uri + "/task", timeout=2) as response:
                _TASK_ID_CACHE = json.loads(response.read()).get("TaskARN", socket.gethostname())
        except Exception:
            _TASK_ID_CACHE = socket.gethostname()
    return _TASK_ID_CACHE


def refresh_secret_forever():
    """Keep the DB password fresh from Secrets Manager; keep the last good value on failure."""
    if not SECRET_ARN:
        return
    client = boto3.client("secretsmanager", region_name=AWS_REGION)
    while True:
        try:
            secret = json.loads(client.get_secret_value(SecretId=SECRET_ARN)["SecretString"])
            if secret.get("password"):
                db_password[0] = secret["password"]
        except Exception as exc:
            print(f"secret refresh failed, keeping last good value: {exc}", flush=True)
        time.sleep(SECRET_REFRESH_SECONDS)


def probe_secret_forever():
    """Optional read-only network diagnostic; never changes cached credentials."""
    if os.environ.get("SECRET_PROBE_ENABLED", "false").lower() != "true" or not SECRET_ARN:
        return
    client = boto3.client(
        "secretsmanager", region_name=AWS_REGION,
        config=Config(connect_timeout=2, read_timeout=2,
                      retries={"total_max_attempts": 1}),
    )
    while True:
        started = time.perf_counter()
        record = {"event": "secret_probe", "task": task_id(), "pid": os.getpid(),
                  "started_at": datetime.now(timezone.utc).isoformat()}
        try:
            # Retrieve but never print or apply the returned secret.
            client.get_secret_value(SecretId=SECRET_ARN)
            record["result"] = "success"
        except Exception as exc:
            record.update(result="failed", error_type=type(exc).__name__)
            # Service errors are distinct from client-side network exceptions.
            response = getattr(exc, "response", {})
            error = response.get("Error") if isinstance(response, dict) else None
            record["error_code"] = error.get("Code") if isinstance(error, dict) else None
        record["completed_at"] = datetime.now(timezone.utc).isoformat()
        record["elapsed_ms"] = round((time.perf_counter() - started) * 1000)
        print(json.dumps(record), flush=True)
        time.sleep(5)


threading.Thread(target=refresh_secret_forever, daemon=True).start()
threading.Thread(target=probe_secret_forever, daemon=True).start()


def check_db():
    """Fresh connection per request: recovery after RDS reboot/failover needs no app restart."""
    started = time.perf_counter()
    try:
        conn = psycopg2.connect(
            host=DB_HOST,
            dbname=DB_NAME,
            user=DB_USER,
            password=db_password[0],
            connect_timeout=CONNECT_TIMEOUT_S,
        )
        try:
            with conn.cursor() as cursor:
                cursor.execute("SELECT 1")
                cursor.fetchone()
        finally:
            conn.close()
        state = "ok"
    except Exception:
        state = "down"
    return state, round((time.perf_counter() - started) * 1000)


def check_redis():
    """Fresh client per request resolves redis.fis.local every time, so a replacement
    Redis task is picked up as soon as Cloud Map re-registers its DNS record."""
    started = time.perf_counter()
    client = redis.Redis(
        host=REDIS_HOST,
        port=REDIS_PORT,
        socket_connect_timeout=CONNECT_TIMEOUT_S,
        socket_timeout=CONNECT_TIMEOUT_S,
    )
    try:
        client.ping()
        state = "ok"
    except Exception:
        state = "down"
    finally:
        client.close()
    return state, round((time.perf_counter() - started) * 1000)


@app.get("/health")
def health():
    return "ok", 200


@app.get("/status")
def status():
    db_state, db_ms = check_db()
    redis_state, redis_ms = check_redis()

    if db_state == "down":
        state, status_code = "unhealthy", 503
    elif redis_state == "down":
        state, status_code = "degraded", 200
    else:
        state, status_code = "healthy", 200

    return jsonify(
        {
            "db": db_state,
            "redis": redis_state,
            "db_ms": db_ms,
            "redis_ms": redis_ms,
            "state": state,
            "task": task_id(),
        }
    ), status_code

import importlib.util
import json
import os
import signal
import socket
import subprocess
import sys
import tempfile
import time
import unittest
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "app"))
sys.path.insert(0, str(ROOT / "scripts"))
from control import change
from test_local_control import options


def events(path):
    output = []
    for line in path.read_text(errors="replace").splitlines():
        try:
            output.append(json.loads(line))
        except ValueError:
            pass
    return output


def wait_until(predicate, description):
    deadline = time.monotonic() + 20
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(0.1)
    raise AssertionError("Timed out: " + description)


def status(port, path="/status"):
    try:
        response = urllib.request.urlopen(f"http://127.0.0.1:{port}{path}", timeout=3)
    except urllib.error.HTTPError as error:
        response = error
    with response:
        return response.code, response.read()


@unittest.skipUnless(os.name == "posix" and importlib.util.find_spec("gunicorn"),
                     "requires Linux Gunicorn (provided by lab image)")
class WorkerTests(unittest.TestCase):
    def test_both_workers_apply_disable_and_exact_task_isolation(self):
        servers = []
        streams = []
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            control = folder / "active.json"
            change(control, options("init"))
            try:
                for task in ("local:app-a", "local:app-b"):
                    with socket.socket() as listener:
                        listener.bind(("127.0.0.1", 0))
                        port = listener.getsockname()[1]
                    logfile = folder / (task.replace(":", "-") + ".log")
                    stream = logfile.open("w")
                    streams.append(stream)
                    env = dict(os.environ, PYTHONPATH=str(ROOT / "tests"),
                               LAB_ENVIRONMENT="fis-app-lab-local", LAB_TASK_ID=task,
                               FAULT_LAB_ENABLED="true", FAULT_CONTROL_FILE=str(control),
                               DB_HOST="db", REDIS_HOST="redis", DB_PASSWORD="test-only")
                    process = subprocess.Popen(
                        [sys.executable, "-m", "gunicorn", "--config", "gunicorn.conf.py",
                         "--bind", f"127.0.0.1:{port}", "worker_harness:app"],
                        cwd=ROOT / "app", env=env, stdout=stream, stderr=stream,
                        start_new_session=True)
                    servers.append((process, port, logfile))
                for process, port, logfile in servers:
                    wait_until(lambda: len({e["pid"] for e in events(logfile)
                                            if e.get("event") == "worker_ready"}) == 2,
                               "two ready workers: " + logfile.name)
                    self.assertEqual(status(port)[0], 200)
                active = change(control, options("enable", percentage=100))
                for _, _, logfile in servers:
                    wait_until(lambda: len({e["pid"] for e in events(logfile)
                                            if e.get("event") == "config_applied"
                                            and e.get("config_version") == active["version"]}) == 2,
                               "two applied acknowledgements: " + logfile.name)
                self.assertEqual(status(servers[0][1])[0], 503)
                self.assertEqual(status(servers[1][1])[0], 200)
                for _, port, _ in servers:
                    self.assertEqual(status(port, "/health")[0], 200)
                disabled = change(control, options("disable", run_id=active["run_id"]))
                for _, port, logfile in servers:
                    wait_until(lambda: len({e["pid"] for e in events(logfile)
                                            if e.get("event") == "config_disabled"
                                            and e.get("config_version") == disabled["version"]}) == 2,
                               "two disable acknowledgements: " + logfile.name)
                    self.assertEqual(status(port)[0], 200)
            finally:
                for process, _, _ in servers:
                    if process.poll() is None:
                        process.terminate()
                for process, _, _ in servers:
                    try:
                        process.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        os.killpg(process.pid, signal.SIGKILL)
                        process.wait(timeout=5)
                for stream in streams:
                    stream.close()


if __name__ == "__main__":
    unittest.main()

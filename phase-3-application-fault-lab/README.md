# Application code fault lab

This is a separate local implementation for the application-code campaign. It does not change T01-T14. Start with this local setup before creating AWS resources. The AWS Parameter Store adapter, DynamoDB lease, custom Automation document, FIS templates and isolated AWS infrastructure remain unimplemented.

## What is included

- Two app containers, each with two Gunicorn workers and four threads.
- Separate PostgreSQL and Redis containers. Database and Redis ports are not published to Windows.
- Application ports `127.0.0.1:18081` and `127.0.0.1:18082`; no VPN or AWS credentials needed.
- Simulated DB-operation exceptions and interruptible application processing delay.
- Disabled initial controls, exact local task selection, per-worker polling, a 120-second expiry limit, five-second maximum config age, immediate disable on read/validation errors, and explicit operator disable.
- Structured worker/request logs and request-ID response headers; finite request capture and a descriptive analyzer.
- Local file-lock serialization prevents overlapping operator enables. This is not the planned AWS DynamoDB lease.

This local build deliberately rejects nonlocal dependency settings. It cannot be deployed unchanged as the AWS lab application. Local plaintext passwords are disposable development credentials; do not reuse them in AWS.

## 1. Start Docker Desktop

Use Docker Desktop with Linux containers and wait for **Engine running**. Docker Compose is required; no host Python installation is required. Keep your AWS console and T-series probe terminals out of these steps.

## 2. Build, test and start the lab

```powershell
Set-Location '<repo-root>\phase-3-application-fault-lab'
& .\scripts\Setup-Local.ps1
```

**Where** - `LOCAL PowerShell`, repository root or any directory; the first line enters `application-fault-lab`.
**Why** - Checks Docker, validates Compose, builds the local image, runs unit tests, initializes disabled controls, starts dependencies and apps, then checks real DB/Redis responses. This establishes the baseline before any fault.
**Use case** - Initial local setup; repeat after source changes, with controls disabled.
**Expected output** - Passing tests, two healthy JSON responses with `task` values `local:app-a` and `local:app-b`, and `LOCAL LAB READY`. Both app instances stay running. No experiment starts.
**If not** - A Docker pipe/daemon error means start Docker Desktop. A port conflict means release ports 18081/18082 or deliberately update the Compose mappings and baseline checks together. A script-policy error means use your organization's approved PowerShell execution method; do not change machine-wide policy. Any failed test/build/baseline stops setup; inspect the actual error before continuing.

## 3. Inspect the running setup

```powershell
docker compose -f .\local\compose.yaml ps
docker compose -f .\local\compose.yaml logs --tail 40 app-a app-b
```

**Where** - `LOCAL PowerShell`, `application-fault-lab`.
**Why** - Confirms container health and worker readiness before targeting a task.
**Use case** - After setup and before every local fault check.
**Expected output** - `db`, `redis`, `app-a`, `app-b` healthy; `worker_ready` and disabled-control events from two distinct PIDs per app instance. Task names distinguish PIDs reused in different containers.
**If not** - Missing worker/log records are a setup gap. Do not infer readiness from a healthy container alone; inspect startup errors and all four worker identities.

## 4. Validate the hook locally

This is an A00 setup check, not an AWS FIS execution or a completed A01 experiment. Start a finite capture first in a second local PowerShell window:

```powershell
Set-Location '<repo-root>\phase-3-application-fault-lab'
$captureId = 'a00-' + [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfffZ')
docker compose -f .\local\compose.yaml run --rm --no-deps tools scripts/capture.py --out "/evidence/$captureId" --seconds 360
```

**Where** - `LOCAL PowerShell`, second window, `application-fault-lab`.
**Why** - Records both apps before, during and after the check. The finite foreground capture avoids hidden stale writers; closing the viewer is unnecessary. One JSON line holds each complete request.
**Use case** - Every local setup-check attempt; use a new `$captureId` each time. Leave this window running and operate controls from the first window.
**Expected output** - A new local `evidence/<captureId>/` folder with `writer.json` and a growing `requests.jsonl`; `finished.json` appears when capture completes. The PID is inside the temporary tools container.
**If not** - An existing output folder is intentionally refused. Transport errors or baseline non-200 responses mean the lab is not ready. Do not inject until at least 60 seconds of healthy capture exist. This capture alternates direct app endpoints; it does not emulate ALB routing.

After 60 seconds of healthy baseline, enable a short 100% hook check:

```powershell
docker compose -f .\local\compose.yaml run --rm --no-deps tools scripts/control.py enable --target local:app-a --fault db_operation_exception --percentage 100 --seconds 20
```

**Where** - `LOCAL PowerShell`, first window, `application-fault-lab`.
**Why** - Publishes a bounded local fault. A 100% setup check makes target isolation directly visible before the later 20% experiment.
**Use case** - A00 hook validation only, after baseline. Save the returned run ID/version and expiry.
**Expected output** - Enabled configuration for `local:app-a`. Within approximately two seconds, both app-a workers log `config_applied`; app-a `/status` returns 503 with simulated-origin request logs. App-b stays 200; both `/health` endpoints stay 200. Injection ends at expiry even without an operator command.
**If not** - If all `/status` responses remain healthy, correlate the selected task, config version, worker acknowledgements and request logs. An active-run rejection means another local control is still active; review it before disabling. Publication alone is not proof the hook fired.

Inspect impact during that short window:

```powershell
curl.exe -i http://127.0.0.1:18081/status
curl.exe -i http://127.0.0.1:18082/status
curl.exe -i http://127.0.0.1:18081/health
curl.exe -i http://127.0.0.1:18082/health
docker compose -f .\local\compose.yaml logs --tail 60 app-a app-b
```

**Where** - `LOCAL PowerShell`, first window, `application-fault-lab`.
**Why** - Checks functional failure, unaffected task and independent health plane together. Response `X-Request-ID` matches the application `request` record.
**Use case** - While the A00 hook is active. These extra manual requests are in server logs, not the separate capture.
**Expected output** - During injection: 503, 200, 200, 200 respectively; simulated DB-origin records only for selected app-a status requests. If the short window has already expired, all four can legitimately return 200.
**If not** - Unexpected 500/transport failures, app-b faults or health failures mean stop and inspect; they are not intended effects.

Explicitly disable and confirm recovery:

```powershell
docker compose -f .\local\compose.yaml run --rm --no-deps tools scripts/control.py disable
Invoke-RestMethod http://127.0.0.1:18081/status
Invoke-RestMethod http://127.0.0.1:18082/status
docker compose -f .\local\compose.yaml logs --tail 60 app-a app-b
```

**Where** - `LOCAL PowerShell`, first window, `application-fault-lab`.
**Why** - Operator disable persists a disabled config even if the previous fault already expired. Workers poll every two seconds; a request immediately after publication can still observe the previous valid snapshot.
**Use case** - After every local check or to abort it. To protect a particular run, the controller also supports `disable --run-id <the returned ID>`; an ownership mismatch is refused.
**Expected output** - Disabled JSON, then all four workers log `config_disabled`; both app instances return healthy DB/Redis checks. Continue capture for at least 120 seconds after the latest disable acknowledgement and affected request completion.
**If not** - Wait for worker acknowledgements and retry checks. Continued injections after expiry/disable are a failure. A quiet log is not recovery proof.

## 5. Preserve and summarize evidence

When the capture finishes, use its second window, which still holds `$captureId`:

```powershell
docker compose -f .\local\compose.yaml logs --no-color --timestamps app-a app-b | Set-Content -LiteralPath ".\evidence\$captureId\application.log" -Encoding utf8
docker compose -f .\local\compose.yaml run --rm --no-deps tools scripts/control.py show | Set-Content -LiteralPath ".\evidence\$captureId\control-final.json" -Encoding utf8
docker compose -f .\local\compose.yaml run --rm --no-deps tools scripts/analyze.py "/evidence/$captureId/requests.jsonl"
```

**Where** - `LOCAL PowerShell`, capture window after completion, `application-fault-lab`.
**Why** - Keeps request records, application logs and final control state together. Use `X-Request-ID` to relate each captured request to a worker and actual injection.
**Use case** - After each local check, before removing containers. Save the enable output/screenshot in the same run folder too.
**Expected output** - HTTP census, per-task counts, first/last timestamps and peak elapsed time. The analyzer explicitly leaves the verdict unassessed; it does not establish timing/selection/cleanup from counts alone.
**If not** - Missing `$captureId` means use the original capture window or recover the exact folder name from `evidence/`; do not guess a different run.

## 6. Stop the local lab

```powershell
docker compose -f .\local\compose.yaml run --rm --no-deps tools scripts/control.py disable
docker compose -f .\local\compose.yaml down
```

**Where** - `LOCAL PowerShell`, `application-fault-lab`, after the finite capture finishes and evidence is saved.
**Why** - Persists disabled controls and stops/removes only this named Compose project's containers/network. Named data/control volumes and local evidence are retained.
**Use case** - End of a local session. Do not use a global Docker prune or T-series process-kill command.
**Expected output** - Lab containers stop; existing AWS resources and original kit files are untouched.
**If not** - An unfinished one-off tools container may still be capturing. Let the finite capture finish and inspect its identity before stopping it.

## Moving to AWS FIS

Local setup validates hooks; it does not prove FIS orchestration. See [AWS setup gates](infrastructure/README.md). The next implementation milestone is the isolated AWS package and control adapter. Do not run the local Compose image against the original `fis-ecs` resources.

The source plan remains the campaign specification: [IMPLEMENTATION-PLAN.md](IMPLEMENTATION-PLAN.md). Current readiness is tracked in [TEST-STATUS.md](docs/TEST-STATUS.md).

Development verification and its limits are recorded in [VALIDATION.md](docs/VALIDATION.md). Twelve automated tests passed, including a real Gunicorn multiworker test with mocked external dependencies. The Docker image build and real PostgreSQL/Redis baseline still need a running Docker engine.

# T08: direct evidence of Secrets Manager unreachability

The app now includes an optional diagnostic GetSecretValue reader. Enable it with
`SECRET_PROBE_ENABLED=true` (enabled in the supplied app task definition).
It runs in each Gunicorn worker, separately from the existing credential refresher,
and does not modify the cached password or the refresher's retries. With two workers
per task it adds approximately four reads per five-second cycle across two tasks.
It retrieves the secret but logs neither its contents nor exception messages.

Each JSON record includes `event=secret_probe`, task ARN, worker PID,
`started_at`, `completed_at`, `elapsed_ms`, `result`, and, on failure,
`error_type` and any AWS `error_code`. Timestamps use UTC.
Connection and read timeouts are two seconds each, with one total SDK attempt.
These are individual timeout settings, not a guaranteed total wall-clock deadline.
Each completed attempt is followed by a five-second pause.

## Prepare the deployment

1. Build and push the updated `kit/app` image using the existing ECR image build
   workflow. Prefer a unique image tag for this rerun so its deployment is identifiable.
2. In ECS > Task definitions > fis-ecs-app > Create new revision, preserve the
   current live task configuration, set the app image to the newly pushed tag,
   and add app environment variable `SECRET_PROBE_ENABLED=true`.
   Do not replace live configuration wholesale with the local sample JSON.
3. In ECS > Clusters > fis-ecs-cluster > Services > app > Update service,
   select that revision and deploy. Wait for two running tasks, a stable deployment,
   and two healthy ALB targets. Record the new task IDs.
4. In CloudWatch > Log groups > /fis-ecs/app, open
   `app/app/<new-task-id>` for each task. Confirm repeated `secret_probe` success
   records from both tasks before starting T08. No records means the new image,
   environment setting, or log delivery has not been verified; do not start yet.

The deployment steps above are user actions. The local code change has not
rebuilt or deployed an image or started an AWS experiment. ECS Exec is not required.

## Capture the rerun

Keep the existing /status probe running with a fresh transcript, preserving the
previous run. Capture at least 60 seconds of healthy baseline. Start T08 only
after both tasks show successful diagnostic reads. Record FIS's resolved task ARNs
and actual action start/end times. Continue capture until both tasks show successful
diagnostic reads again and at least 120 seconds have elapsed after the latest
experiment completion/cleanup and recovery.

CloudWatch ingestion can be delayed during a TCP 443 block. Revisit both streams
after recovery and correlate the JSON timestamps with the FIS action window,
rather than treating delayed log arrival as the request time.

In CloudWatch Logs Insights, select /fis-ecs/app and the complete rerun time range:

```text
fields @timestamp, @logStream, task, pid, started_at, completed_at, result, error_type, error_code, elapsed_ms
| filter event = "secret_probe"
| sort @timestamp asc
```

This is a Logs Insights query, not a shell command. Export the result to the T08
artifact folder and capture screenshots showing success before, network failures
during, and success after the action for both resolved task IDs.

## Interpret the evidence

| Observation | Meaning |
|---|---|
| Success before the fault | The diagnostic can retrieve the configured secret from that task. |
| ConnectTimeoutError, ReadTimeoutError, or another network exception during the action | Direct evidence that this task's request could not complete through the secret retrieval path; correlate with FIS timing and baseline to attribute it to this experiment. |
| AccessDenied / AccessDeniedException | Authorization failure; does not establish T08 network unreachability. |
| Success after the fault on the same task | Secret retrieval recovered without replacing that task. |
| Healthy /status throughout | The app continued checking DB/Redis successfully while retrieval was disrupted. |
| Only successes or missing logs | Unreachability is unproven; investigate targeting, the deployed image, request timing, and logging before closing T08. |

The diagnostic proves retrieval-path availability; it does not prove the original
background refresher assigned a newly fetched password. Do not describe diagnostic
success as a cache update. The TCP 443 action also affects other HTTPS traffic;
this is not a fault isolated solely to Secrets Manager.

After the rerun, disable `SECRET_PROBE_ENABLED` in a new task-definition revision
and deploy when convenient to stop the extra diagnostic API calls.

# Per-Test POC Document Skeleton

Author as `reports/tNN-<slug>/tNN-<slug>.md`. Fill every section; delete guidance comments. Image links: relative, spaces as `%20`. All timeline rows carry both UTC and UTC+8 columns.

```markdown
# TNN — <title> (<one-line theme, e.g. "graceful degradation + self-healing cache tier">)

| | |
|---|---|
| **Test ID** | tNN-<slug> |
| **Date** | <YYYY-MM-DD> (single run / attempt N of M) |
| **Template** | `fis-ecs-tNN-<slug>` — `EXT...` |
| **Action** | `<action-name>` = `<actionId>` <parameters> on <target> |
| **Stop condition** | CloudWatch alarm `fis-ecs-app-down` (<fired? outcome>) |
| **Experiment** | `EXP...` — **Completed/Stopped** |
| **Result** | **PASS / FAIL / PASS with observation** |

## Objective
<What resilience property this fault proves, 1 paragraph. Include the runbook metric this test must produce.>

## Success criteria (declared in the run sheet before Start)
<Adopted from the external PoC template: fix thresholds BEFORE the run, then report actuals against them. Priorities: **Must** = core family signature, **Gate** = a contingency/branch declared in the run sheet, **Estimate** = a pre-run numeric prediction. A falsified Estimate is recorded as **Revised (finding)** with the corrected mechanism — never silently dropped (worked example: t13's 200–250 ms estimate vs the observed 700–947 ms per-round-trip compounding). Sections deliberately NOT adopted from that template: executive-summary duplication, tech stack, resource/time investment, GO/ITERATE/NO-GO gates, transition plan.>

| # | Criterion | Priority | Declared threshold | Actual | Verdict |
|---|---|---|---|---|---|

## Expected behaviour
<numbered mechanism chain: injection -> impact signature -> recovery path (ECS relaunch / DNS TTL / action expiry / Multi-AZ failover) -> end state>
<When the injection path is non-obvious (sidecar faults, hostname resolution), open with a 3-4 line text diagram of the probe -> ALB -> task -> dependency chain marking where the fault inserts.>

## Procedure
<condensed executed steps, including the detached-probe command actually used and the close-capture condition.>

## Execution
Single run: **EXP...**   (multiple runs: one table per run, explain which is primary)

| Event | Time (UTC) | Time (UTC+8) |
|---|---|---|
| Probe capture start / Experiment start / Action start / First impacted probe / Peak or key metric / Action end / Experiment end / Recovery confirmed | ... | ... |

<Key transcript lines verbatim in a text block — at minimum: last baseline probe -> first impacted probe, and last impacted probe -> first clean probe, each JSON line plus its ` http=` line. Values must match the cited log line numbers exactly; this block is the falsifiable core of the timeline.>

## Results
| Claim | Evidence |
|---|---|
<one row per resilience claim; each cites the specific screenshot (relative %20 link) and/or tNN.log line ranges and/or server-side artifact. Claims must be falsifiable statements matched 1:1 to what the artifact shows.>

## Why the infrastructure remained responsive

<Explain the mechanisms that preserved service, contained failure, or enabled recovery in this specific run. Open with the main cause and the actual HTTP/dependency outcome. For 503 cases, state that affected functionality was unavailable even if tasks stayed healthy; for incomplete runs, limit the explanation to observed coverage.>

| Mechanism | Why it preserved service | Supporting evidence |
|---|---|---|
| <Verified mechanism or clearly labelled design/inference> | <Concrete causal link from fault to continued service, controlled failure, or recovery> | <Relative links to the relevant code/configuration and run artifacts> |

<Describe what remained usable, what degraded or failed, and how recovery occurred. Separate source-defined behavior from behavior demonstrated by the run; current source alone does not identify a historical deployed image. Distinguish dependency-independent /health from successful /status or product functionality. A timeout setting is not automatically a total-request deadline. Do not attribute survival to redundancy, failover, caching, retries, DNS, or spare capacity without evidence; label reasonable inferences and unavailable corroboration.>

<State the limits: capture gaps, workload scope, untested failure combinations, credential validity, and any missing capacity or recovery evidence. Preserve the existing verdict and closure status unless new evidence warrants changing them.>

## Metrics
| Metric | Value |
|---|---|
<runbook metric for this test first and bolded, plus: fault onset delay, window span, recovery time, failed-request count (in-window vs whole-capture), HealthyHostCount/alarm status.>

## Evidence inventory
| Artifact | Location |
|---|---|
<every screenshot by filename with what it shows; tNN.log with probe count and span; FIS run log stream /aws/fis/EXP...; container log groups; metrics views.>

## Evidence notes
<bullet each anomaly with its mechanism and scope verdict, e.g.: out-of-window 502 ruled out via empty Target 5XXs + flat HealthyHostCount; DNS/TTL flapping inside window is expected per-task behavior; short in-capture baseline; transcript binary bytes from ALB HTML page (grep -a); task-ID changes caused by pause/resume not the experiment; probe-coverage gaps if any run was repeated.>

## Conclusion
<PASS/FAIL verdict + 2-3 sentence narrative of what the architecture proved, with the headline metric(s). State explicitly what stayed untouched (dependencies, health, alarm) and how recovery happened (self-limiting action / relaunch / failover) with no human intervention.>
```

## Authoring checklist

- [ ] Verdict consistent with console final state AND in-window request census (not whole-capture)
- [ ] Every Results row maps claim → named artifact; no claim without evidence, no evidence unclaimed
- [ ] Fault window bounds pinned from the log past the grep-match cap; log authoritative over screenshot digits
- [ ] Both timezones in every timeline row
- [ ] Anomalies explained with mechanism, not omitted
- [ ] Relative image links resolve from inside the folder
- [ ] Success-criteria matrix present; every Declared threshold traceable to the run sheet (nothing invented after the fact); any falsified Estimate recorded as Revised (finding)
- [ ] Verbatim transcript block present and its values match the cited log line numbers

- [ ] Resilience explanation connects each mechanism to code/configuration and run evidence, distinguishes observed facts from inference, explains HTTP/dependency behavior and recovery, and states limits without changing unsupported verdicts

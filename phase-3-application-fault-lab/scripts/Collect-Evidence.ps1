<#
.SYNOPSIS
  Saves the evidence for one fis-app-lab FIS experiment and prints a per-task summary.
.DESCRIPTION
  Writes to evidence\<template>\<experiment id>\: FIS record, FIS experiment log,
  Automation executions, fault-switch parameter history, app and probe logs
  (from 2 min before start to 3 min after end), and summary.txt.
#>
param([Parameter(Mandatory = $true)][string]$ExperimentId, [string]$Region = 'ap-southeast-1')
. "$PSScriptRoot\LabAws.ps1"
$LabRegion = $Region

function Save-Text([string]$Path, $Lines) { [IO.File]::WriteAllText($Path, (($Lines | Out-String).TrimEnd() + "`n")) }

$raw = Invoke-Aws fis get-experiment --id $ExperimentId --output json
$e = ($raw | Out-String | ConvertFrom-Json).experiment
$name = ("$(Invoke-Aws fis get-experiment-template --id $e.experimentTemplateId --query 'experimentTemplate.tags.Name' --output text)").Trim()
$label = if ($name -match 'fis-app-lab-(A\d\d)$') { $Matches[1].ToLower() } else { 'unknown' }
$out = Join-Path $LabRoot "evidence\$label\$ExperimentId"
New-Item -ItemType Directory -Force -Path $out | Out-Null
Save-Text "$out\fis-experiment.json" $raw

$start = ConvertTo-Utc $e.startTime
$end = if ($e.endTime) { ConvertTo-Utc $e.endTime } else { [DateTimeOffset]::UtcNow }
$from = $start.AddSeconds(-120).ToUnixTimeMilliseconds()
$to = $end.AddSeconds(180).ToUnixTimeMilliseconds()

Write-Step 'Automation executions'
$after = $start.AddSeconds(-30).UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ')
$executions = Invoke-AwsJson ssm describe-automation-executions --filters "Key=DocumentNamePrefix,Values=$LabDocument" "Key=StartTimeAfter,Values=$after"
foreach ($x in $executions.AutomationExecutionMetadataList) {
    $xStart = ConvertTo-Utc $x.ExecutionStartTime
    if ($xStart -gt $end) { continue }
    Save-Text "$out\automation-$($x.AutomationExecutionId).json" (Invoke-Aws ssm get-automation-execution --automation-execution-id $x.AutomationExecutionId --output json)
    Write-Host "  $($x.AutomationExecutionId)  $($x.AutomationExecutionStatus)"
}

Write-Step 'Fault switch history and logs'
Save-Text "$out\parameter-history.json" (Invoke-Aws ssm get-parameter-history --name $LabParameter --output json)
foreach ($pair in @(@('probe/', 'probe.jsonl', $LabLogGroup), @('app/', 'app.jsonl', $LabLogGroup))) {
    $args2 = @('logs', 'filter-log-events', '--log-group-name', $pair[2], '--start-time', $from, '--end-time', $to, '--query', 'events[].message', '--output', 'json')
    if ($pair[0]) { $args2 += @('--log-stream-name-prefix', $pair[0]) }
    $messages = (Invoke-Aws @args2 | Out-String | ConvertFrom-Json)
    Save-Text "$out\$($pair[1])" $messages
    Write-Host "  $($pair[1]): $(@($messages).Count) records"
}

Write-Step 'Summary (probe requests per task and phase)'
$switchRuns = (Get-Content -Raw "$out\parameter-history.json" | ConvertFrom-Json).Parameters |
    ForEach-Object { try { $_.Value | ConvertFrom-Json } catch { } } | Where-Object { $_.enabled }
$targets = @($switchRuns | ForEach-Object { $_.target_task_arn } | Select-Object -Unique)
$rows = foreach ($line in Get-Content "$out\probe.jsonl") {
    try { $p = $line | ConvertFrom-Json } catch { continue }
    $t = ConvertTo-Utc $p.timestamp
    $phase = if ($t -lt $start) { '1-before' } elseif ($t -le $end) { '2-during' } else { '3-after' }
    $outcome = if ($p.transport_error) { 'transport-error' }
        elseif ($p.http_status -eq 503 -and $p.db_origin -eq 'simulated') { '503-simulated' }
        elseif ($p.http_status -eq 503) { '503-REAL' }
        elseif ($p.injected_delay_ms -gt 0) { '200-delayed' } else { "$($p.http_status)" }
    [pscustomobject]@{ Phase = $phase; Task = (Format-ShortTask $p.task)
        Role = $(if ($targets -contains $p.task) { 'target' } else { 'control' }); Outcome = $outcome }
}
$summary = $rows | Group-Object Phase, Task, Role, Outcome | Sort-Object Name |
    ForEach-Object { '{0,-60} {1,5}' -f $_.Name, $_.Count }
$header = @(
    "Experiment $ExperimentId ($name) - $($e.state.status): $($e.state.reason)",
    "FIS window $($start.ToString('o')) to $($end.ToString('o'))",
    "Targeted task(s): $(($targets | ForEach-Object { Format-ShortTask $_ }) -join ', ')",
    'Phase, task, role, outcome                                    count')
Save-Text "$out\summary.txt" ($header + $summary)
Get-Content "$out\summary.txt" | Write-Host
Write-Host ''
Write-Host "Evidence saved to $out" -ForegroundColor Green
Write-Host 'Counts are descriptive. The verdict still needs the pass criteria in IMPLEMENTATION-PLAN.md.'

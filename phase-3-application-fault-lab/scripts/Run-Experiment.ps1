<#
.SYNOPSIS
  Starts a fis-app-lab FIS experiment (A01) and follows it to the end.
.PARAMETER StopAfterSeconds
  Optional: stop the FIS experiment after this many seconds. The Automation's
  cancel path must then turn the fault switch off.
.EXAMPLE
  .\scripts\Run-Experiment.ps1 -Experiment A01
  .\scripts\Run-Experiment.ps1 -Experiment A01 -StopAfterSeconds 30
#>
param(
    [Parameter(Mandatory = $true)][ValidateSet('A01')][string]$Experiment,
    [int]$StopAfterSeconds = 0,
    [string]$Region = 'ap-southeast-1'
)
. "$PSScriptRoot\LabAws.ps1"
$LabRegion = $Region

$templateId = ("$(Invoke-Aws fis list-experiment-templates --query "experimentTemplates[?tags.Name=='fis-app-lab-$Experiment'].id | [0]" --output text)").Trim()
if (-not $templateId -or $templateId -eq 'None') { throw "No fis-app-lab-$Experiment template. Create it first: CONSOLE-DEPLOY.md step 14 (kit\scripts\create-templates.ps1)." }

$switch = Get-FaultSwitch
if ($switch.enabled -and (ConvertTo-Utc $switch.expires_at) -gt [DateTimeOffset]::UtcNow) {
    Write-Warning "Fault switch is already ON (run $($switch.run_id)). This experiment's Automation should refuse to publish (A03 overlap check)."
}

Write-Step "Starting $Experiment from template $templateId"
$started = (Invoke-AwsJson fis start-experiment --experiment-template-id $templateId --tags "Name=fis-app-lab-$Experiment-run").experiment
$experimentId = $started.id
Write-Host "Experiment ID: $experimentId" -ForegroundColor Green
$clock = [Diagnostics.Stopwatch]::StartNew()
$stopSent = $false
$last = ''
do {
    Start-Sleep -Seconds 5
    if ($StopAfterSeconds -gt 0 -and -not $stopSent -and $clock.Elapsed.TotalSeconds -ge $StopAfterSeconds) {
        Write-Host "Stopping the experiment after $StopAfterSeconds s (A03 stop check)" -ForegroundColor Yellow
        Invoke-Aws fis stop-experiment --id $experimentId | Out-Null
        $stopSent = $true
    }
    $e = (Invoke-AwsJson fis get-experiment --id $experimentId).experiment
    $actions = ($e.actions.PSObject.Properties | ForEach-Object { "$($_.Name)=$($_.Value.state.status)" }) -join ', '
    $line = "experiment $($e.state.status) | $actions"
    if ($line -ne $last) {
        Write-Host ("[{0}] {1}" -f (Get-Date).ToString('HH:mm:ss'), $line)
        $last = $line
    }
} while ($e.state.status -in @('pending', 'initiating', 'running', 'stopping'))

Write-Host "Final: $($e.state.status) - $($e.state.reason)" -ForegroundColor $(if ($e.state.status -eq 'completed') { 'Green' } else { 'Yellow' })
$switch = Get-FaultSwitch
Write-Host "Fault switch now: enabled=$($switch.enabled) run=$($switch.run_id)"
Write-Host "Wait about 2 minutes of healthy probes, then: .\scripts\Collect-Evidence.ps1 -ExperimentId $experimentId"

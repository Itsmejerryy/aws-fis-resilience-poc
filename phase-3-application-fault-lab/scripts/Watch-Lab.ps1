<#
.SYNOPSIS
  Live demo view: prints every probe request from both lab tasks and the fault switch state.
.DESCRIPTION
  Polls CloudWatch Logs (stream prefix probe/) and the Parameter Store switch every 2 s.
  Logs arrive with a few seconds of delay. Ctrl+C to stop; it changes nothing in AWS.
#>
param([string]$Region = 'ap-southeast-1', [int]$LookbackSeconds = 20)
. "$PSScriptRoot\LabAws.ps1"
$LabRegion = $Region

$seen = @{}
$lastSwitch = ''
$target = ''
Write-Host 'Watching fis-app-lab probes (Ctrl+C to stop)...' -ForegroundColor Cyan
while ($true) {
    $switch = Get-FaultSwitch
    $switchKey = "$($switch.version)"
    if ($switchKey -ne $lastSwitch) {
        $lastSwitch = $switchKey
        Write-Host ''
        if ($switch.enabled) {
            $target = $switch.target_task_arn
            $detail = if ($switch.fault -eq 'processing_delay') { "$($switch.delay_ms) ms delay" } else { 'DB-operation exception' }
            Write-Host ("### FAULT SWITCH ON  | {0} on {1}% of requests | target task {2} | expires {3} | run {4}" -f `
                $detail, $switch.request_percentage, (Format-ShortTask $target), $switch.expires_at, $switch.run_id) -ForegroundColor Magenta
        } else {
            Write-Host "### FAULT SWITCH OFF | last run $($switch.run_id)" -ForegroundColor Magenta
        }
        Write-Host ''
    }

    $since = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() - ($LookbackSeconds * 1000)
    $result = Invoke-AwsJson logs filter-log-events --log-group-name $LabLogGroup --log-stream-name-prefix 'probe/' --start-time $since
    $fresh = @($result.events | Where-Object { -not $seen.ContainsKey($_.eventId) } | Sort-Object timestamp)
    foreach ($event in $fresh) {
        $seen[$event.eventId] = $event.timestamp
        try { $p = $event.message | ConvertFrom-Json } catch { continue }
        $time = ([DateTimeOffset]::FromUnixTimeMilliseconds($event.timestamp)).ToLocalTime().ToString('HH:mm:ss')
        $role = if ($target -and $p.task -eq $target) { 'TARGET ' } else { 'control' }
        if ($p.transport_error) {
            $text = "transport error $($p.transport_error)"; $color = 'DarkYellow'
        } elseif ($p.http_status -eq 503 -and $p.db_origin -eq 'simulated') {
            $text = '503  simulated DB exception (code-level fault)'; $color = 'Red'
        } elseif ($p.http_status -eq 503) {
            $text = '503  REAL dependency failure - investigate'; $color = 'DarkRed'
        } elseif ($p.injected_delay_ms -gt 0) {
            $text = "200  +$([int]$p.injected_delay_ms) ms injected delay"; $color = 'Yellow'
        } else {
            $text = "$($p.http_status)  ok"; $color = 'Green'
        }
        Write-Host ("{0}  task {1} [{2}]  {3,6} ms  {4}" -f $time, (Format-ShortTask $p.task), $role, [int]$p.elapsed_ms, $text) -ForegroundColor $color
    }
    # Forget ids older than the lookback window.
    foreach ($key in @($seen.Keys)) { if ($seen[$key] -lt $since - 5000) { $seen.Remove($key) } }
    Start-Sleep -Seconds 2
}

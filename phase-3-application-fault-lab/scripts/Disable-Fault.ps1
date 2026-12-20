<#
.SYNOPSIS
  Operator kill switch: turns the fis-app-lab code-level fault off immediately.
.DESCRIPTION
  Overwrites the Parameter Store switch with a disabled control. Workers pick it up
  within about 2 s. Use it if an experiment misbehaves or the switch is stuck on.
  Stopping the FIS experiment itself is separate: aws fis stop-experiment --id <id>
#>
param([string]$Region = 'ap-southeast-1')
. "$PSScriptRoot\LabAws.ps1"
$LabRegion = $Region

$before = Get-FaultSwitch
Set-FaultSwitchOff ('operator-' + [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssZ'))
$after = Get-FaultSwitch
Write-Host "Before: enabled=$($before.enabled) run=$($before.run_id)"
Write-Host "After:  enabled=$($after.enabled) run=$($after.run_id)" -ForegroundColor Green

# Shared settings and helpers for the fis-app-lab AWS scripts. Dot-source it:
#   . "$PSScriptRoot\LabAws.ps1"
# then set $LabRegion. Every name here belongs to the lab only; nothing refers to
# the T-series fis-ecs resources.
$ErrorActionPreference = 'Stop'
$LabRepo = 'fis-app-lab'
$LabCluster = 'fis-app-lab-cluster'
$LabService = 'fis-app-lab-service'
$LabParameter = '/fis-app-lab/control/active-fault'
$LabLogGroup = '/fis-app-lab'
$LabDocument = 'fis-app-lab-control'
$LabRoot = Split-Path -Parent $PSScriptRoot

function Invoke-Aws {
    # Runs the AWS CLI in $LabRegion and throws on a nonzero exit code.
    $output = & aws @args --region $LabRegion
    if ($LASTEXITCODE -ne 0) { throw "aws $($args -join ' ') failed (exit $LASTEXITCODE)" }
    return $output
}

function Invoke-AwsJson {
    $text = Invoke-Aws @args --output json | Out-String
    if (-not $text.Trim()) { return $null }
    return $text | ConvertFrom-Json
}

function Test-Aws {
    # Runs the AWS CLI quietly and returns $true when it exits 0 (for existence checks).
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { & aws @args --region $LabRegion 2>$null | Out-Null; return ($LASTEXITCODE -eq 0) }
    finally { $ErrorActionPreference = $previous }
}

function Write-Step([string]$Text) {
    Write-Host ''
    Write-Host "== $Text" -ForegroundColor Cyan
}

function Get-FaultSwitch {
    $text = Invoke-Aws ssm get-parameter --name $LabParameter --query 'Parameter.Value' --output text | Out-String
    return $text | ConvertFrom-Json
}

function Set-FaultSwitchOff([string]$RunId) {
    # Writes via a temporary UTF-8 file: Windows PowerShell 5.1 mangles quotes in native JSON arguments.
    $value = '{"schema_version":1,"environment":"fis-app-lab-aws","version":"' + $RunId + ':off","run_id":"' + $RunId + '","enabled":false}'
    $file = [IO.Path]::GetTempFileName()
    try {
        [IO.File]::WriteAllText($file, $value)
        Invoke-Aws ssm put-parameter --name $LabParameter --type String --overwrite --value "file://$file" | Out-Null
    } finally { Remove-Item -LiteralPath $file -Force }
}

function Format-ShortTask([string]$Arn) {
    if (-not $Arn) { return '(none)' }
    return '...' + $Arn.Substring([Math]::Max(0, $Arn.Length - 6))
}

function ConvertTo-Utc($Value) {
    # ISO-8601 text (Windows PowerShell 5.1) or DateTime (PowerShell 7 ConvertFrom-Json) to DateTimeOffset.
    if ($Value -is [DateTimeOffset]) { return $Value }
    if ($Value -is [DateTime]) { return [DateTimeOffset]$Value }
    return [DateTimeOffset]::Parse([string]$Value, [Globalization.CultureInfo]::InvariantCulture)
}

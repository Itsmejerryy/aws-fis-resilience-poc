[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$labRoot = Split-Path $PSScriptRoot -Parent
$composePath = Join-Path $labRoot 'local\compose.yaml'

function Invoke-LabCompose {
    & docker compose -f $composePath @args
    if ($LASTEXITCODE -ne 0) { throw "Docker Compose failed; setup stopped." }
}

Get-Command docker -ErrorAction Stop | Out-Null
& docker info --format '{{.ServerVersion}}'
if ($LASTEXITCODE -ne 0) {
    throw 'Start Docker Desktop with Linux containers, wait for Engine running, then retry.'
}
Invoke-LabCompose config --quiet
Invoke-LabCompose build app-a tools
Invoke-LabCompose run --rm --no-deps tools -m unittest discover -s tests -v
$initial = Invoke-LabCompose run --rm --no-deps tools scripts/control.py init
$control = ($initial -join "`n") | ConvertFrom-Json
if ($control.enabled) {
    throw 'Existing control is enabled. Review it and explicitly disable it before setup.'
}
Invoke-LabCompose up -d --wait db redis app-a app-b
foreach ($port in 18081, 18082) {
    $result = Invoke-RestMethod -Uri "http://127.0.0.1:$port/status" -TimeoutSec 5
    if ($result.db -ne 'ok' -or $result.redis -ne 'ok' -or $result.state -ne 'healthy') {
        throw "Baseline failed on port $port. Review the lab container logs."
    }
    $result | ConvertTo-Json -Compress
}
Write-Host 'LOCAL LAB READY: both app instances passed real PostgreSQL/Redis checks.'
Write-Host 'No fault, AWS deployment or FIS experiment was started.'

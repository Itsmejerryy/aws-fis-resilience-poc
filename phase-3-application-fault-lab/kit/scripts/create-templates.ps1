# Creates the FIS experiment template (A01).
# Run AFTER replacing every <ACCOUNT_ID> in fis-templates/*.json.
# Requires the AWS CLI: aws fis create-experiment-template --cli-input-json file://<path>

$ErrorActionPreference = "Stop"
$region = "ap-southeast-1"
$templateDir = Join-Path $PSScriptRoot "..\fis-templates"

Get-ChildItem -Path $templateDir -Filter "*.json" | Sort-Object Name | ForEach-Object {
  if ((Get-Content $_.FullName -Raw) -match "<ACCOUNT_ID>") {
    Write-Warning "$($_.Name) still contains <ACCOUNT_ID>. Skipped."
    return
  }
  Write-Host "Creating $($_.Name) ..." -ForegroundColor Cyan
  aws fis create-experiment-template --region $region --cli-input-json "file://$($_.FullName)"
  if ($LASTEXITCODE -ne 0) {
    Write-Warning "Failed to create $($_.Name). Fix the file and re-run this script."
  }
}

Write-Host ""
Write-Host "Done. Verify in the FIS console > Experiment templates." -ForegroundColor Green

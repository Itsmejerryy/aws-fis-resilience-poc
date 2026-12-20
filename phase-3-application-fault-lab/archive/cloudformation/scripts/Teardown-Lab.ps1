<#
.SYNOPSIS
  Removes everything the lab created: the fis-app-lab stack and the fis-app-lab ECR repository.
.DESCRIPTION
  Without -Yes it only lists what would be deleted. Checks the Project=fis-app-lab tag
  first and never touches T-series fis-ecs resources. Local evidence is kept.
#>
param([string]$Region = 'ap-southeast-1', [switch]$Yes)
. "$PSScriptRoot\LabAws.ps1"
$LabRegion = $Region

$identity = Invoke-AwsJson sts get-caller-identity
Write-Host "Account $($identity.Account) | Region $Region"
$hasStack = Test-LabStack
$hasRepo = Test-Aws ecr describe-repositories --repository-names $LabRepo
Write-Host "Stack $LabStack : $(if ($hasStack) { 'present' } else { 'absent' })"
Write-Host "ECR repository $LabRepo : $(if ($hasRepo) { 'present (all images will be deleted)' } else { 'absent' })"
if (-not $Yes) { Write-Host 'Nothing deleted. Rerun with -Yes to delete the items above.' -ForegroundColor Yellow; return }

if ($hasStack) {
    Write-Step "Deleting stack $LabStack (about 5 minutes)"
    Invoke-Aws cloudformation delete-stack --stack-name $LabStack | Out-Null
    Invoke-Aws cloudformation wait stack-delete-complete --stack-name $LabStack
}
if ($hasRepo) {
    Write-Step "Deleting ECR repository $LabRepo"
    Invoke-Aws ecr delete-repository --repository-name $LabRepo --force | Out-Null
}
Write-Host 'Lab removed. The DB secret is scheduled for deletion by Secrets Manager (default 30-day recovery window).' -ForegroundColor Green

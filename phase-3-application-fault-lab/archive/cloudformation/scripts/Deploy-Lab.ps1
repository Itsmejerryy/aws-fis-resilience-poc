<#
.SYNOPSIS
  Builds the lab image, pushes it to a dedicated ECR repository, and deploys the
  fis-app-lab CloudFormation stack (2 ECS tasks, fault switch, Automation, FIS templates).
.DESCRIPTION
  Run from LOCAL PowerShell with Docker Desktop running and working AWS credentials.
  Uses the default VPC; tasks get a public IP for outbound only and have no inbound rules.
  Safe to rerun: it builds a new image tag and updates the stack.
#>
param([string]$Region = 'ap-southeast-1')
. "$PSScriptRoot\LabAws.ps1"
$LabRegion = $Region

Write-Step 'Checking AWS identity and Docker'
$identity = Invoke-AwsJson sts get-caller-identity
Write-Host "Account $($identity.Account) | Caller $($identity.Arn) | Region $Region"
docker info --format '{{.ServerVersion}}' | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'Docker is not running. Start Docker Desktop (Linux containers) and rerun.' }
$stackExists = Test-LabStack

Write-Step 'Looking up the default VPC'
$vpc = ("$(Invoke-Aws ec2 describe-vpcs --filters 'Name=is-default,Values=true' --query 'Vpcs[0].VpcId' --output text)").Trim()
if (-not $vpc -or $vpc -eq 'None') { throw "No default VPC in $Region. Create one (VPC console > Actions > Create default VPC) or choose another Region." }
$subnets = @(("$(Invoke-Aws ec2 describe-subnets --filters "Name=vpc-id,Values=$vpc" 'Name=default-for-az,Values=true' --query 'Subnets[].SubnetId' --output text)").Trim() -split '\s+' | Where-Object { $_ })
if ($subnets.Count -lt 1) { throw "No default subnets in $vpc." }
Write-Host "VPC $vpc | subnets $($subnets -join ', ')"

Write-Step 'Preparing the ECR repository'
if (-not (Test-Aws ecr describe-repositories --repository-names $LabRepo)) {
    Invoke-Aws ecr create-repository --repository-name $LabRepo --image-scanning-configuration 'scanOnPush=true' --tags 'Key=Project,Value=fis-app-lab' | Out-Null
    Write-Host "Created repository $LabRepo"
}
$repoUri = ("$(Invoke-Aws ecr describe-repositories --repository-names $LabRepo --query 'repositories[0].repositoryUri' --output text)").Trim()
$registry = $repoUri.Split('/')[0]

Write-Step 'Building and pushing the image (linux/amd64)'
$tag = 'lab-' + [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssZ')
docker build --platform linux/amd64 -f "$LabRoot\app\Dockerfile" -t "${repoUri}:$tag" $LabRoot
if ($LASTEXITCODE -ne 0) { throw 'docker build failed' }
Invoke-Aws ecr get-login-password | docker login --username AWS --password-stdin $registry
if ($LASTEXITCODE -ne 0) { throw 'docker login to ECR failed' }
docker push "${repoUri}:$tag"
if ($LASTEXITCODE -ne 0) { throw 'docker push failed' }
$digest = ("$(Invoke-Aws ecr describe-images --repository-name $LabRepo --image-ids "imageTag=$tag" --query 'imageDetails[0].imageDigest' --output text)").Trim()
$imageUri = "$repoUri@$digest"
Write-Host "Image $imageUri"

Write-Step 'Rendering the template (embedding infrastructure\control_steps.py)'
$steps = Get-Content -LiteralPath "$LabRoot\infrastructure\control_steps.py"
if (($steps -join "`n").Contains('{{')) { throw 'control_steps.py must not contain double curly braces (SSM variable syntax).' }
$template = [IO.File]::ReadAllText("$LabRoot\infrastructure\fis-app-lab.yaml")
$evaluator = {
    param($match)
    $indent = $match.Groups[1].Value
    ($steps | ForEach-Object { if ($_.Trim()) { $indent + $_ } else { '' } }) -join "`n"
}
$rendered = [regex]::Replace($template, '(?m)^( *)#__CONTROL_STEPS__\r?$', $evaluator)
if ($rendered.Contains('#__CONTROL_STEPS__')) { throw 'Template placeholder was not replaced.' }
$buildDir = Join-Path $LabRoot 'infrastructure\.build'
New-Item -ItemType Directory -Force -Path $buildDir | Out-Null
$renderedPath = Join-Path $buildDir 'fis-app-lab.rendered.yaml'
[IO.File]::WriteAllText($renderedPath, $rendered)

Write-Step ($(if ($stackExists) { 'Updating' } else { 'Creating' }) + " stack $LabStack (about 5 minutes)")
Invoke-Aws cloudformation deploy --stack-name $LabStack --template-file $renderedPath `
    --capabilities CAPABILITY_NAMED_IAM --no-fail-on-empty-changeset `
    --parameter-overrides "ImageUri=$imageUri" "VpcId=$vpc" "SubnetIds=$($subnets -join ',')" `
    --tags 'Project=fis-app-lab' 'Campaign=application-code'

Write-Step 'Waiting for 2 healthy tasks'
Invoke-Aws ecs wait services-stable --cluster $LabCluster --services $LabService
$tasks = @(("$(Invoke-Aws ecs list-tasks --cluster $LabCluster --desired-status RUNNING --query 'taskArns' --output text)").Trim() -split '\s+' | Where-Object { $_ } | Sort-Object)
Write-Host "Running tasks: $($tasks.Count)"
$tasks | ForEach-Object { Write-Host "  $_" }
Invoke-Aws cloudformation describe-stacks --stack-name $LabStack --query 'Stacks[0].Outputs' --output table

Write-Host ''
Write-Host 'LAB DEPLOYED. Next: .\scripts\Watch-Lab.ps1 in one window, .\scripts\Run-Experiment.ps1 -Experiment A01 in another.' -ForegroundColor Green
Write-Host "'auto' targeting picks the first task by sorted ARN: $(Format-ShortTask $tasks[0])"

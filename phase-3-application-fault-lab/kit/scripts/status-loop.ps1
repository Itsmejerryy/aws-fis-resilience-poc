# Request loop for the code-level lab (equivalent of the first kit's status-loop.ps1).
# There is no ALB here: the probe container inside each task calls /status once per second
# and logs the result. This script follows those probe lines from CloudWatch Logs.
# Usage: .\status-loop.ps1 [-LogFile a01.log]     (Ctrl+C to stop)
param(
  [string]$LogFile = "status.log"
)

$region = "ap-southeast-1"
aws logs tail /fis-app-lab --region $region --follow --since 1m --format short --log-stream-name-prefix probe |
  Tee-Object -FilePath $LogFile -Append

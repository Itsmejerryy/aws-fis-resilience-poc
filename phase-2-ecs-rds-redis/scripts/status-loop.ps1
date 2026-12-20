# Section 14 request loop (Windows equivalent; uses curl.exe which ships with Windows 10+).
# Usage: .\status-loop.ps1 -AlbDns <alb-dns> [-LogFile tNN.log]
param(
  [Parameter(Mandatory = $true)][string]$AlbDns,
  [string]$LogFile = "status.log"
)

# Trust the self-signed ACM cert (CN=fis-ecs.internal).
add-type @"
using System.Net;
using System.Security.Cryptography.X509Certificates;
public class TrustSelfSignedCerts : ICertificatePolicy {
  public bool CheckValidationResult(ServicePoint sp, X509Certificate cert, WebRequest req, int problem) { return true; }
}
"@
[System.Net.ServicePointManager]::CertificatePolicy = New-Object TrustSelfSignedCerts

while ($true) {
  $timestamp = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
  $line = curl.exe -sk -m 5 -w " http=%{http_code} t=%{time_total}" "https://$AlbDns/status"
  "$timestamp $line" | Tee-Object -FilePath $LogFile -Append
  Start-Sleep -Seconds 1
}

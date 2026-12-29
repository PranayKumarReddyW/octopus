<#
.SYNOPSIS
    Example post-extraction deployment helper for the built React static site.

.DESCRIPTION
    When Octopus extracts the react-form-app.<version>.zip package onto a target
    server (IIS, Nginx, Apache, or static hosting root), this script performs a
    sanity check on index.html and verifies the deployed URL responds with HTTP 200
    before Octopus hands off to the Playwright E2E gate step.
#>
[CmdletBinding()]
param(
    [string]$DeployPath = "",
    [string]$TargetUrl  = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

if ($null -ne (Get-Variable -Name "OctopusParameters" -Scope Global -ErrorAction SilentlyContinue) -and $null -ne $OctopusParameters) {
    if ([string]::IsNullOrWhiteSpace($DeployPath)) {
        $DeployPath = $OctopusParameters["Octopus.Action.Package.InstallationDirectoryPath"]
    }
    if ([string]::IsNullOrWhiteSpace($TargetUrl)) {
        $TargetUrl = $OctopusParameters["App.BaseUrl"]
    }
}

$indexPath = Join-Path -Path $DeployPath -ChildPath "index.html"
if (-not (Test-Path -Path $indexPath)) {
    throw "Deployment verification failed: expected '$indexPath' after package extraction."
}
Write-Host "Verified index.html at '$indexPath'."

if (-not [string]::IsNullOrWhiteSpace($TargetUrl)) {
    $maxAttempts = 6
    for ($i = 1; $i -le $maxAttempts; $i++) {
        try {
            $resp = Invoke-WebRequest -Uri $TargetUrl -Method Head -UseBasicParsing -TimeoutSec 10
            if ([int]$resp.StatusCode -in @(200, 301, 302)) {
                Write-Host "Smoke check OK: $TargetUrl returned HTTP $($resp.StatusCode)."
                exit 0
            }
        } catch {
            Write-Host "Attempt $i/$maxAttempts failed for $TargetUrl : $($_.Exception.Message)"
        }
        Start-Sleep -Seconds 5
    }
    throw "Smoke check failed: $TargetUrl did not respond with HTTP 200/301/302."
}

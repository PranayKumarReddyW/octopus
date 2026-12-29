<#
.SYNOPSIS
    Triggers a GitHub Actions Playwright E2E workflow from Octopus Deploy, waits
    until the run completes, reports diagnostics, and fails the Octopus step if
    tests do not succeed.

.DESCRIPTION
    Executes four distinct phases:
      1. DISPATCH (Trigger): Calls GitHub REST API workflow_dispatch with
         return_run_details=true (handles both 200 OK with run ID and legacy
         204 No Content via unique correlation_id matching).
      2. CORRELATE (Fallback): If GitHub returned 204 No Content, polls the
         workflow runs endpoint until the run matching correlation_id appears.
      3. POLL (Wait for completion): Polls the specific run ID until
         status == "completed" or TimeoutSeconds is exceeded.
      4. REPORT & GATE: Logs job/step results and artifact URLs, sets Octopus
         output variables, and exits non-zero if conclusion != "success" to
         block lifecycle promotion.

    Works inside Octopus Deploy (reads $OctopusParameters automatically) and
    can also be executed directly from a developer machine for local testing.
#>
[CmdletBinding()]
param(
    [string]$GitHubOwner,
    [string]$GitHubRepo,
    [string]$GitHubToken,
    [string]$WorkflowFile       = "e2e-playwright.yml",
    [string]$GitHubRef          = "main",
    [string]$GitHubApiBaseUrl   = "https://api.github.com",
    [string]$TargetUrl,
    [string]$EnvironmentName,
    [string]$ReleaseVersion     = "manual",
    [string]$OctopusTaskId      = "",
    [string]$OctopusDeploymentId = "",
    [int]$PollIntervalSeconds   = 15,
    [int]$TimeoutSeconds        = 900,
    [int]$DiscoveryTimeoutSeconds = 120,
    [int]$MaxHttpRetries        = 4,
    [switch]$CancelOnTimeout
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# Ensure TLS 1.2 on older Windows PowerShell 5.1 hosts
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch {
    # PowerShell Core on Linux/macOS manages TLS automatically
}

# ---------------------------------------------------------------------------
# Helpers: Octopus integration & parameter resolution
# ---------------------------------------------------------------------------
$script:IsOctopus = ($null -ne (Get-Variable -Name "OctopusParameters" -Scope Global -ErrorAction SilentlyContinue)) -and ($null -ne $OctopusParameters)

function Get-ConfigValue {
    param(
        [string]$ExplicitValue,
        [string]$OctopusKey,
        [string]$EnvKey,
        [string]$DefaultValue = "",
        [switch]$Required,
        [switch]$Sensitive
    )
    if (-not [string]::IsNullOrWhiteSpace($ExplicitValue)) { return $ExplicitValue }
    if ($script:IsOctopus -and $OctopusParameters.ContainsKey($OctopusKey) -and -not [string]::IsNullOrWhiteSpace($OctopusParameters[$OctopusKey])) {
        return $OctopusParameters[$OctopusKey]
    }
    if (-not [string]::IsNullOrWhiteSpace($EnvKey)) {
        $envVal = [Environment]::GetEnvironmentVariable($EnvKey)
        if (-not [string]::IsNullOrWhiteSpace($envVal)) { return $envVal }
    }
    if (-not [string]::IsNullOrWhiteSpace($DefaultValue)) { return $DefaultValue }
    if ($Required) {
        $label = if ($Sensitive) { "$OctopusKey (sensitive variable)" } else { "$OctopusKey" }
        throw "Required configuration value missing: $label (or parameter / env var '$EnvKey')."
    }
    return ""
}

function Set-OutputVar {
    param([string]$Name, [string]$Value)
    if (Get-Command -Name "Set-OctopusVariable" -ErrorAction SilentlyContinue) {
        Set-OctopusVariable -Name $Name -Value $Value
    }
    Write-Host "[Output] $Name = $Value"
}

function Write-StepLog {
    param([string]$Message, [ValidateSet("INFO", "WARN", "ERROR", "OK")][string]$Level = "INFO")
    $ts = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
    Write-Host "[$ts] [$Level] $Message"
}

function Get-HttpStatusCode {
    param($Exception)
    try {
        if ($null -ne $Exception.Response) {
            return [int]$Exception.Response.StatusCode
        }
    } catch {}
    return 0
}

function Get-ResponseBody {
    param($Exception)
    try {
        if ($null -ne $Exception.ErrorDetails -and -not [string]::IsNullOrWhiteSpace($Exception.ErrorDetails.Message)) {
            return $Exception.ErrorDetails.Message
        }
        if ($null -ne $Exception.Response) {
            $stream = $Exception.Response.GetResponseStream()
            if ($null -ne $stream) {
                $reader = New-Object System.IO.StreamReader($stream)
                $text = $reader.ReadToEnd()
                $reader.Dispose()
                return $text
            }
        }
    } catch {}
    return ""
}

function Invoke-GitHubApi {
    <#
      Calls the GitHub REST API with retry/backoff for transient errors (429/5xx),
      secondary rate-limit handling, and safe error reporting (never logs token).
    #>
    param(
        [Parameter(Mandatory)][ValidateSet("GET", "POST")][string]$Method,
        [Parameter(Mandatory)][string]$Uri,
        [object]$Body = $null
    )

    $jsonBody = if ($null -ne $Body) { $Body | ConvertTo-Json -Depth 6 -Compress } else { $null }

    for ($attempt = 1; $attempt -le $MaxHttpRetries; $attempt++) {
        try {
            $params = @{
                Method          = $Method
                Uri             = $Uri
                Headers         = $script:GitHubHeaders
                UseBasicParsing = $true
                TimeoutSec      = 60
            }
            if ($null -ne $jsonBody) {
                $params["Body"] = $jsonBody
                $params["ContentType"] = "application/json; charset=utf-8"
            }

            $response = Invoke-WebRequest @params
            $content = $response.Content
            $parsed = $null
            if (-not [string]::IsNullOrWhiteSpace($content)) {
                $parsed = $content | ConvertFrom-Json
            }
            return [pscustomobject]@{
                StatusCode = [int]$response.StatusCode
                Data       = $parsed
                Headers    = $response.Headers
            }
        } catch {
            $ex = $_.Exception
            $status = Get-HttpStatusCode -Exception $ex
            $detail = Get-ResponseBody -Exception $ex

            # Parse friendly GitHub error message when JSON is returned
            $ghMessage = ""
            if (-not [string]::IsNullOrWhiteSpace($detail)) {
                try {
                    $errObj = $detail | ConvertFrom-Json
                    if ($errObj.PSObject.Properties["message"]) { $ghMessage = $errObj.message }
                } catch {
                    $ghMessage = $detail.Substring(0, [Math]::Min(300, $detail.Length))
                }
            }

            # Non-retryable client errors (401/403 non-rate-limit/404/422)
            $isRateLimit = ($status -eq 429) -or ($status -eq 403 -and $ghMessage -match "rate limit")
            $isTransient = ($status -eq 0) -or $isRateLimit -or ($status -ge 500 -and $status -le 599)

            if (-not $isTransient -or $attempt -eq $MaxHttpRetries) {
                throw "GitHub API $Method $Uri failed (HTTP $status): $ghMessage | $($ex.Message)"
            }

            # Compute backoff with jitter; honor Retry-After when available
            $sleepSec = [Math]::Min(60, [int][Math]::Pow(2, $attempt) * 2) + (Get-Random -Minimum 1 -Maximum 4)
            try {
                if ($null -ne $ex.Response -and $null -ne $ex.Response.Headers["Retry-After"]) {
                    $retryAfter = [int]$ex.Response.Headers["Retry-After"]
                    $sleepSec = [Math]::Min(120, [Math]::Max($sleepSec, $retryAfter))
                } elseif ($status -eq 403 -and $null -ne $ex.Response -and $null -ne $ex.Response.Headers["X-RateLimit-Reset"]) {
                    $resetEpoch = [long]$ex.Response.Headers["X-RateLimit-Reset"]
                    $nowEpoch = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
                    $waitUntilReset = [int]($resetEpoch - $nowEpoch + 2)
                    if ($waitUntilReset -gt 0 -and $waitUntilReset -le 120) {
                        $sleepSec = $waitUntilReset
                    }
                }
            } catch {}

            Write-StepLog -Level "WARN" "Transient GitHub API error (HTTP $status) on attempt $attempt/$MaxHttpRetries: $ghMessage. Retrying in ${sleepSec}s..."
            Start-Sleep -Seconds $sleepSec
        }
    }
}

# ---------------------------------------------------------------------------
# Resolve & validate configuration (never hardcode tokens!)
# ---------------------------------------------------------------------------
$GitHubOwner         = Get-ConfigValue $GitHubOwner         "GitHub.Owner"              "GITHUB_OWNER"          -Required
$GitHubRepo          = Get-ConfigValue $GitHubRepo          "GitHub.Repo"               "GITHUB_REPO"           -Required
$GitHubToken         = Get-ConfigValue $GitHubToken         "GitHub.Token"              "GITHUB_TOKEN"          -Required -Sensitive
$WorkflowFile        = Get-ConfigValue $WorkflowFile        "GitHub.PlaywrightWorkflow" "GITHUB_WORKFLOW_FILE"  -DefaultValue "e2e-playwright.yml"
$GitHubRef           = Get-ConfigValue $GitHubRef           "GitHub.Branch"             "GITHUB_REF_NAME"       -DefaultValue "main"
$GitHubApiBaseUrl    = (Get-ConfigValue $GitHubApiBaseUrl   "GitHub.ApiBaseUrl"         "GITHUB_API_BASE_URL"   -DefaultValue "https://api.github.com").TrimEnd("/")
$TargetUrl           = (Get-ConfigValue $TargetUrl          "App.BaseUrl"               "APP_BASE_URL"          -Required).TrimEnd("/")
$EnvironmentName     = Get-ConfigValue $EnvironmentName     "Octopus.Environment.Name"  "DEPLOY_ENVIRONMENT"    -Required
$ReleaseVersion      = Get-ConfigValue $ReleaseVersion      "Octopus.Release.Number"    "RELEASE_VERSION"       -DefaultValue "manual"
$OctopusTaskId       = Get-ConfigValue $OctopusTaskId       "Octopus.Task.Id"           "OCTOPUS_TASK_ID"       -DefaultValue ""
$OctopusDeploymentId = Get-ConfigValue $OctopusDeploymentId "Octopus.Deployment.Id"     "OCTOPUS_DEPLOYMENT_ID" -DefaultValue ""

if ($TargetUrl -notmatch '^https?://') {
    throw "Invalid App.BaseUrl '$TargetUrl'. URL must begin with http:// or https://."
}
if ($PollIntervalSeconds -lt 5) {
    $PollIntervalSeconds = 5
}

$script:GitHubHeaders = @{
    "Authorization"        = "Bearer $GitHubToken"
    "Accept"               = "application/vnd.github+json"
    "X-GitHub-Api-Version" = "2022-11-28"
    "User-Agent"           = "OctopusDeploy-PlaywrightGate/1.0"
}

$shortGuid = ([Guid]::NewGuid().ToString("N")).Substring(0, 8)
$correlationId = if (-not [string]::IsNullOrWhiteSpace($OctopusDeploymentId)) {
    "oct-$OctopusDeploymentId-$shortGuid"
} else {
    "oct-$EnvironmentName-$shortGuid"
}
Set-OutputVar -Name "E2ECorrelationId" -Value $correlationId

Write-StepLog "Starting Playwright E2E gate for $EnvironmentName (Release: $ReleaseVersion)"
Write-StepLog "Repository: $GitHubOwner/$GitHubRepo | Workflow: $WorkflowFile | Ref: $GitHubRef"
Write-StepLog "Target URL: $TargetUrl | Correlation ID: $correlationId"

# ---------------------------------------------------------------------------
# PHASE 1: TRIGGER (Dispatch GitHub Actions workflow)
# Note: This phase ONLY starts the workflow; it does NOT wait for tests.
# ---------------------------------------------------------------------------
$dispatchUri = "$GitHubApiBaseUrl/repos/$GitHubOwner/$GitHubRepo/actions/workflows/$WorkflowFile/dispatches"
$dispatchPayload = @{
    ref                = $GitHubRef
    return_run_details = $true
    inputs             = @{
        target_url            = $TargetUrl
        environment           = $EnvironmentName
        release_version       = $ReleaseVersion
        correlation_id        = $correlationId
        octopus_task_id       = $OctopusTaskId
        octopus_deployment_id = $OctopusDeploymentId
    }
}

$dispatchTimestampUtc = (Get-Date).ToUniversalTime()
Write-StepLog "[Phase 1/4] Dispatching GitHub Actions workflow..."
$dispatchResult = Invoke-GitHubApi -Method "POST" -Uri $dispatchUri -Body $dispatchPayload

$runId = $null
$runHtmlUrl = $null

if ($dispatchResult.StatusCode -eq 200 -and $null -ne $dispatchResult.Data -and $dispatchResult.Data.PSObject.Properties["workflow_run_id"]) {
    $runId = [long]$dispatchResult.Data.workflow_run_id
    $runHtmlUrl = [string]$dispatchResult.Data.html_url
    Write-StepLog -Level "OK" "Workflow dispatched (HTTP 200). Run ID: $runId | URL: $runHtmlUrl"
} elseif ($dispatchResult.StatusCode -eq 204) {
    Write-StepLog "Workflow dispatch accepted (HTTP 204 No Content). Falling back to correlation_id lookup."
} else {
    Write-StepLog -Level "WARN" "Unexpected dispatch status HTTP $($dispatchResult.StatusCode). Falling back to correlation_id lookup."
}

# ---------------------------------------------------------------------------
# PHASE 2: CORRELATE (Fallback lookup when API returns 204 No Content)
# ---------------------------------------------------------------------------
if ($null -eq $runId) {
    Write-StepLog "[Phase 2/4] Locating workflow run matching correlation ID '$correlationId'..."
    $runsListUri = "$GitHubApiBaseUrl/repos/$GitHubOwner/$GitHubRepo/actions/workflows/$WorkflowFile/runs?event=workflow_dispatch&branch=$([Uri]::EscapeDataString($GitHubRef))&per_page=20"
    $discoveryDeadline = (Get-Date).AddSeconds($DiscoveryTimeoutSeconds)

    while ((Get-Date) -lt $discoveryDeadline) {
        Start-Sleep -Seconds 5
        $listResp = Invoke-GitHubApi -Method "GET" -Uri $runsListUri
        $runs = @($listResp.Data.workflow_runs)

        foreach ($r in $runs) {
            $title = [string]$r.display_title
            $name = [string]$r.name
            $createdAt = ([DateTime]$r.created_at).ToUniversalTime()

            if (($title -like "*$correlationId*" -or $name -like "*$correlationId*") -and ($createdAt -ge $dispatchTimestampUtc.AddMinutes(-2))) {
                $runId = [long]$r.id
                $runHtmlUrl = [string]$r.html_url
                break
            }
        }

        if ($null -ne $runId) {
            Write-StepLog -Level "OK" "Matched workflow run ID $runId | URL: $runHtmlUrl"
            break
        }
        Write-StepLog "Run not yet visible in GitHub Actions API; retrying..."
    }

    if ($null -eq $runId) {
        throw "Timed out after ${DiscoveryTimeoutSeconds}s waiting to discover GitHub Actions run for correlation ID '$correlationId'."
    }
} else {
    Write-StepLog "[Phase 2/4] Skipped correlation polling (run ID returned directly by dispatch API)."
}

Set-OutputVar -Name "E2ERunId" -Value "$runId"
Set-OutputVar -Name "E2ERunUrl" -Value "$runHtmlUrl"

# ---------------------------------------------------------------------------
# PHASE 3: WAIT FOR COMPLETION (Poll workflow run status)
# Octopus blocks here until GitHub reports status == "completed".
# ---------------------------------------------------------------------------
Write-StepLog "[Phase 3/4] Polling workflow run $runId every ${PollIntervalSeconds}s (timeout: ${TimeoutSeconds}s)..."
$runUri = "$GitHubApiBaseUrl/repos/$GitHubOwner/$GitHubRepo/actions/runs/$runId"
$deadline = (Get-Date).AddSeconds($TimeoutSeconds)
$startTime = Get-Date
$lastReportedStatus = ""
$finalRun = $null

while ((Get-Date) -lt $deadline) {
    $runResp = Invoke-GitHubApi -Method "GET" -Uri $runUri
    $run = $runResp.Data
    $status = [string]$run.status
    $conclusion = [string]$run.conclusion
    $elapsed = [int]((Get-Date) - $startTime).TotalSeconds

    if ($status -eq "completed") {
        $finalRun = $run
        Write-StepLog -Level "OK" "Workflow run $runId completed in ${elapsed}s with conclusion: '$conclusion'."
        break
    }

    if ($status -ne $lastReportedStatus -or ($elapsed % 60 -lt $PollIntervalSeconds)) {
        Write-StepLog "Status: '$status' | Elapsed: ${elapsed}s / ${TimeoutSeconds}s | $runHtmlUrl"
        $lastReportedStatus = $status
    }

    Start-Sleep -Seconds $PollIntervalSeconds
}

if ($null -eq $finalRun) {
    if ($CancelOnTimeout) {
        try {
            Write-StepLog -Level "WARN" "Timeout reached. Requesting cancellation of workflow run $runId..."
            $cancelUri = "$GitHubApiBaseUrl/repos/$GitHubOwner/$GitHubRepo/actions/runs/$runId/cancel"
            $null = Invoke-GitHubApi -Method "POST" -Uri $cancelUri
        } catch {
            Write-StepLog -Level "WARN" "Failed to cancel timed-out run: $($_.Exception.Message)"
        }
    }
    Set-OutputVar -Name "E2EConclusion" -Value "timed_out_polling"
    throw "Timed out after ${TimeoutSeconds}s waiting for Playwright E2E workflow run $runId to complete. Inspect: $runHtmlUrl"
}

$finalConclusion = [string]$finalRun.conclusion
Set-OutputVar -Name "E2EConclusion" -Value $finalConclusion

# ---------------------------------------------------------------------------
# PHASE 4: REPORT DIAGNOSTICS & ENFORCE DEPLOYMENT GATE
# ---------------------------------------------------------------------------
Write-StepLog "[Phase 4/4] Fetching job diagnostics and artifact metadata..."

try {
    $jobsResp = Invoke-GitHubApi -Method "GET" -Uri "$runUri/jobs?per_page=100"
    foreach ($job in @($jobsResp.Data.jobs)) {
        Write-StepLog "  Job: '$($job.name)' -> $($job.status) / $($job.conclusion)"
        foreach ($step in @($job.steps)) {
            if ($step.conclusion -and $step.conclusion -notin @("success", "skipped")) {
                Write-StepLog -Level "ERROR" "    Failed step: '$($step.name)' -> $($step.conclusion)"
            }
        }
    }
} catch {
    Write-StepLog -Level "WARN" "Could not retrieve job details: $($_.Exception.Message)"
}

try {
    $artifactsResp = Invoke-GitHubApi -Method "GET" -Uri "$runUri/artifacts?per_page=50"
    $artifacts = @($artifactsResp.Data.artifacts)
    if ($artifacts.Count -gt 0) {
        Write-StepLog "  Playwright Artifacts available on GitHub Actions:"
        foreach ($artifact in $artifacts) {
            $sizeKb = [Math]::Round($artifact.size_in_bytes / 1024, 1)
            Write-StepLog "    - $($artifact.name) (${sizeKb} KB, expires $($artifact.expires_at))"
        }
    } else {
        Write-StepLog -Level "WARN" "  No artifacts were uploaded by workflow run $runId."
    }
} catch {
    Write-StepLog -Level "WARN" "Could not retrieve artifact metadata: $($_.Exception.Message)"
}

if ($finalConclusion -ne "success") {
    Write-StepLog -Level "ERROR" "================================================================="
    Write-StepLog -Level "ERROR" "PLAYWRIGHT E2E GATE FAILED (conclusion: '$finalConclusion')."
    Write-StepLog -Level "ERROR" "Promotion to the next environment is BLOCKED."
    Write-StepLog -Level "ERROR" "Report & logs: $runHtmlUrl"
    Write-StepLog -Level "ERROR" "================================================================="
    exit 1
}

Write-StepLog -Level "OK" "================================================================="
Write-StepLog -Level "OK" "PLAYWRIGHT E2E GATE PASSED (conclusion: 'success')."
Write-StepLog -Level "OK" "Release $ReleaseVersion is verified on $EnvironmentName and eligible for promotion."
Write-StepLog -Level "OK" "Report & logs: $runHtmlUrl"
Write-StepLog -Level "OK" "================================================================="
exit 0

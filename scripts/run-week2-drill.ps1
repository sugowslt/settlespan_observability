param(
    [string]$BaseUrl = "http://localhost:8080",
    [string]$PrometheusUrl = "http://localhost:19090",
    [string]$OutFile = "",
    [int]$LatencySeconds = 120,
    [int]$LatencyConcurrency = 30,
    [int]$LatencyDelayMs = 600,
    [int]$ErrorSeconds = 90,
    [int]$ErrorConcurrency = 20,
    [int]$ErrorDelayMs = 0,
    [int]$QueryTimeoutSec = 240,
    [int]$PollSec = 5
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$projectRoot = Split-Path -Parent $scriptRoot
if ([string]::IsNullOrWhiteSpace($OutFile)) {
    $OutFile = Join-Path $projectRoot "week2-drill-result.json"
}

if ($PollSec -lt 1 -or $QueryTimeoutSec -lt 1 -or $LatencyConcurrency -lt 1 -or $ErrorConcurrency -lt 1) {
    throw "Poll and timeout seconds and both worker counts must be positive."
}

. (Join-Path $scriptRoot "drill-observations.ps1")

function Wait-ConditionTrue {
    param([string]$Query)

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $QueryTimeoutSec) {
        $remaining = $QueryTimeoutSec - $sw.Elapsed.TotalSeconds
        $timeout = [int][math]::Max(1, [math]::Min(5, [math]::Ceiling($remaining)))
        try {
            $positive = Test-ConditionPositive -PrometheusUrl $PrometheusUrl -Query $Query -RequestTimeoutSec $timeout
        }
        catch [System.Net.WebException], [System.Net.Http.HttpRequestException], [System.TimeoutException], [System.OperationCanceledException], [System.IO.InvalidDataException] {
            Write-Warning "Prometheus query failed. No detection time was recorded."
            return $null
        }
        if ($sw.Elapsed.TotalSeconds -ge $QueryTimeoutSec) { break }
        if ($positive) { return [math]::Round($sw.Elapsed.TotalSeconds, 2) }
        $remainingMs = [math]::Ceiling(($QueryTimeoutSec - $sw.Elapsed.TotalSeconds) * 1000)
        if ($remainingMs -gt 0) { Start-Sleep -Milliseconds ([int][math]::Min($PollSec * 1000.0, $remainingMs)) }
    }
    return -1
}

function Invoke-DrillStage {
    param(
        [int]$Seconds,
        [int]$Concurrency,
        [string]$Mode,
        [int]$DelayMs,
        [bool]$ForceError,
        [string]$Query
    )

    $workerTimeouts = Get-DrillHttpTimeouts 10
    $jobs = @()
    try {
        for ($worker = 1; $worker -le $Concurrency; $worker++) {
            $jobs += Start-Job -ScriptBlock {
                param($Seconds, $BaseUrl, $Worker, $Mode, $DelayMs, $ForceError, $HttpTimeouts)
                $endAt = [DateTime]::UtcNow.AddSeconds($Seconds)
                while ([DateTime]::UtcNow -lt $endAt) {
                    $bodyObj = @{
                        eventType = if ($Mode -eq "LATENCY") { "LATENCY_DRILL" } else { "ERROR_DRILL" }
                        payload = "drill-payload-$Worker"
                        delayMs = $DelayMs
                        forceError = $ForceError
                    }
                    $body = $bodyObj | ConvertTo-Json -Compress
                    try {
                        $headers = @{ "X-Traffic-Type" = "drill" }
                        Invoke-RestMethod -Uri "$BaseUrl/api/v1/ops/events" -Method Post -ContentType "application/json" -Headers $headers -Body $body @HttpTimeouts | Out-Null
                    }
                    catch {
                    }
                }
            } -ArgumentList $Seconds, $BaseUrl, $worker, $Mode, $DelayMs, $ForceError, $workerTimeouts
        }
        $secondsToDetect = Wait-ConditionTrue -Query $Query
        if ($null -ne $secondsToDetect -and $secondsToDetect -ge 0) {
            $finished = @(Wait-Job -Job $jobs -Timeout ($Seconds + 15) | Where-Object { $null -ne $_ })
            if ($finished.Count -ne $jobs.Count) {
                Write-Warning "Not all $Mode workers finished within the stage budget. Discarding detection time."
                return $null
            }
            Receive-Job -Job $jobs | Out-Null
        }
        return $secondsToDetect
    }
    finally {
        # Only this stage's handles, including a partially created worker set.
        if ($jobs.Count -gt 0) { Remove-Job -Job $jobs -Force | Out-Null }
    }
}

$scenarios = @()

Write-Host "[Scenario A] Latency spike drill"
$latencyQuery = "histogram_quantile(0.95, sum by (le) (rate(http_server_requests_seconds_bucket{uri='/api/v1/ops/events',method='POST',traffic_type='drill'}[1m]))) > 0.25"
$latencyTtd = Invoke-DrillStage -Seconds $LatencySeconds -Concurrency $LatencyConcurrency -Mode "LATENCY" -DelayMs $LatencyDelayMs -ForceError $false -Query $latencyQuery

$scenarios += [pscustomobject]@{
    scenario = "latency-spike"
    condition = "p95 > 250ms"
    ttdSeconds = $latencyTtd
}

$errorTtd = $null
if ($null -ne $latencyTtd) {
    Start-Sleep -Seconds 10
    Write-Host "[Scenario B] Error spike drill"
    $errorQuery = "(sum(rate(http_server_requests_seconds_count{uri='/api/v1/ops/events',method='POST',traffic_type='drill',status=~'5..'}[1m])) / clamp_min(sum(rate(http_server_requests_seconds_count{uri='/api/v1/ops/events',method='POST',traffic_type='drill'}[1m])), 0.001)) > 0.02"
    $errorTtd = Invoke-DrillStage -Seconds $ErrorSeconds -Concurrency $ErrorConcurrency -Mode "ERROR" -DelayMs $ErrorDelayMs -ForceError $true -Query $errorQuery
}
else {
    Write-Warning "Skipping the error spike because the latency stage could not be measured."
}

$scenarios += [pscustomobject]@{
    scenario = "error-spike"
    condition = "5xx error rate > 2%"
    ttdSeconds = $errorTtd
}

$result = [pscustomobject]@{
    measuredAt = (Get-Date).ToString("o")
    scenarios = $scenarios
}

$result | ConvertTo-Json -Depth 6 | Set-Content -Path $OutFile -Encoding UTF8
Write-Host "Saved: $OutFile"
$scenarios | Format-Table -AutoSize | Out-String | Write-Host

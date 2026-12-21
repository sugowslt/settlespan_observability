param(
    [string]$BaseUrl = "http://localhost:8080",
    [string]$PrometheusUrl = "http://localhost:19090",
    [string]$OutputDir = "",
    [string]$ResultPrefix = "week3-drill",
    [int]$Runs = 3,
    [int]$GapSeconds = 10,
    [int]$CooldownSeconds = 120,
    [int]$BaselineTimeoutSec = 180,
    [int]$BaselineStablePolls = 2,
    [int]$LatencySeconds = 70,
    [int]$LatencyConcurrency = 12,
    [int]$LatencyDelayMs = 500,
    [int]$ErrorSeconds = 60,
    [int]$ErrorConcurrency = 10,
    [int]$ErrorDelayMs = 0,
    [int]$QueryTimeoutSec = 180,
    [int]$PollSec = 5
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$projectRoot = Split-Path -Parent $scriptRoot
if ([string]::IsNullOrWhiteSpace($OutputDir)) {
    $OutputDir = $projectRoot
}

if ($Runs -lt 3) {
    throw "Runs must be at least 3 to compute median reliably."
}

if ($BaselineStablePolls -lt 1) {
    throw "BaselineStablePolls must be at least 1."
}

$week2Script = Join-Path $scriptRoot "run-week2-drill.ps1"
if (-not (Test-Path $week2Script)) {
    throw "Missing script: $week2Script"
}

if ($BaselineTimeoutSec -lt 1 -or $PollSec -lt 1) {
    throw "BaselineTimeoutSec and PollSec must be positive."
}

. (Join-Path $scriptRoot "drill-observations.ps1")

$results = @()

$latencyQuery = "histogram_quantile(0.95, sum by (le) (rate(http_server_requests_seconds_bucket{uri='/api/v1/ops/events',method='POST',traffic_type='drill'}[1m]))) > 0.25"
$errorQuery = "(sum(rate(http_server_requests_seconds_count{uri='/api/v1/ops/events',method='POST',traffic_type='drill',status=~'5..'}[1m])) / clamp_min(sum(rate(http_server_requests_seconds_count{uri='/api/v1/ops/events',method='POST',traffic_type='drill'}[1m])), 0.001)) > 0.02"

for ($i = 1; $i -le $Runs; $i++) {
    $runOutFile = Join-Path $OutputDir ("{0}-run-{1}.json" -f $ResultPrefix, $i)
    Write-Host "[Week3 Drill] Run $i/$Runs"

    if ($i -gt 1 -and $CooldownSeconds -gt 0) {
        Write-Host "[Week3 Drill] Cooldown ${CooldownSeconds}s before next run"
        Start-Sleep -Seconds $CooldownSeconds
    }

    if ($GapSeconds -gt 0) {
        Start-Sleep -Seconds $GapSeconds
    }

    $baseline = Wait-BaselineRecovery -PrometheusUrl $PrometheusUrl -Queries @($latencyQuery, $errorQuery) -TimeoutSec $BaselineTimeoutSec -PollSec $PollSec -StablePolls $BaselineStablePolls
    if (-not $baseline.recovered) {
        Write-Warning "No verified baseline within ${BaselineTimeoutSec}s. Skipping run $i."
        $results += New-DrillRun -Run $i -Baseline $baseline
        continue
    }
    Write-Host "[Week3 Drill] Baseline recovered in $($baseline.waitedSeconds)s"

    & $week2Script -BaseUrl $BaseUrl -PrometheusUrl $PrometheusUrl -OutFile $runOutFile `
        -LatencySeconds $LatencySeconds -LatencyConcurrency $LatencyConcurrency -LatencyDelayMs $LatencyDelayMs `
        -ErrorSeconds $ErrorSeconds -ErrorConcurrency $ErrorConcurrency -ErrorDelayMs $ErrorDelayMs `
        -QueryTimeoutSec $QueryTimeoutSec -PollSec $PollSec

    if (-not (Test-Path $runOutFile)) {
        throw "Run output not found: $runOutFile"
    }

    $json = Get-Content -Path $runOutFile -Raw | ConvertFrom-Json
    $results += New-DrillRun -Run $i -Baseline $baseline -Report $json -Source $runOutFile
}

$latency = Get-DrillMetric -Results $results -Field "latencyTtdSeconds"
$errors = Get-DrillMetric -Results $results -Field "errorTtdSeconds"
$completed = @($results | Where-Object { $_.status -eq "complete" }).Count

$summary = [pscustomobject]@{
    measuredAt = (Get-Date).ToString("o")
    runs = $Runs
    config = [pscustomobject]@{
        cooldownSeconds = $CooldownSeconds
        baselineTimeoutSec = $BaselineTimeoutSec
        baselineStablePolls = $BaselineStablePolls
        gapSeconds = $GapSeconds
    }
    complete = $completed -eq $Runs
    completedRuns = $completed
    latencySamples = $latency.count
    errorSamples = $errors.count
    latencyMedianTtdSeconds = $latency.median
    errorMedianTtdSeconds = $errors.median
    runResults = $results
}

$summaryFile = Join-Path $OutputDir ("{0}-series-result.json" -f $ResultPrefix)
$summary | ConvertTo-Json -Depth 8 | Set-Content -Path $summaryFile -Encoding UTF8

Write-Host "Saved summary: $summaryFile"
$results | Format-Table -AutoSize | Out-String | Write-Host
foreach ($measurement in @{ Latency = $latency; Error = $errors }.GetEnumerator()) {
    $value = if ($null -eq $measurement.Value.median) { "n/a" } else { "$($measurement.Value.median)s" }
    Write-Host "$($measurement.Key) median TTD: $value ($($measurement.Value.count) valid samples)"
}
if (-not $summary.complete) {
    throw "Incomplete drill series: $completed of $Runs runs completed. See $summaryFile."
}

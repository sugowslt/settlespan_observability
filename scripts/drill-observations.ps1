# Read-only checks shared by the drill series and its offline fixtures.
function Get-DrillHttpTimeouts([int]$RequestTimeoutSec) {
    $timeouts = @{ TimeoutSec = $RequestTimeoutSec }
    # PowerShell 7.4+ uses TimeoutSec for connection setup only.
    if ((Get-Command Invoke-RestMethod).Parameters.ContainsKey("OperationTimeoutSeconds")) {
        $timeouts.OperationTimeoutSeconds = $RequestTimeoutSec
    }
    return $timeouts
}

function Test-ConditionPositive {
    param([string]$PrometheusUrl, [string]$Query, [int]$RequestTimeoutSec = 5)

    $encoded = [System.Uri]::EscapeDataString($Query)
    $timeouts = Get-DrillHttpTimeouts $RequestTimeoutSec
    $response = Invoke-RestMethod -Uri "$PrometheusUrl/api/v1/query?query=$encoded" -Method Get @timeouts
    if ($response.status -ne "success" -or $response.data.resultType -ne "vector") {
        throw [System.IO.InvalidDataException]::new("Expected a Prometheus instant vector.")
    }

    foreach ($sample in $response.data.result) {
        $value = 0.0
        if (@($sample.value).Count -ne 2 -or
            -not [double]::TryParse([string]$sample.value[1], [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$value) -or
            [double]::IsNaN($value) -or [double]::IsInfinity($value)) {
            throw [System.IO.InvalidDataException]::new("Invalid Prometheus sample.")
        }
        if ($value -gt 0) { return $true }
    }
    return $false
}

function Test-DrillBaseline {
    param([string]$PrometheusUrl, [string[]]$Queries)

    # Absent threshold results can mean either no breach or no telemetry. Require a
    # successful, non-empty scrape within three of this project's 15-second intervals.
    $readyQuery = 'min(up{job="project3-app"}) == 1 and min(scrape_samples_scraped{job="project3-app"}) > 0 and (time() - min(timestamp(up{job="project3-app"}))) <= 45'
    if (-not (Test-ConditionPositive -PrometheusUrl $PrometheusUrl -Query $readyQuery)) {
        return $false
    }
    foreach ($query in $Queries) {
        if (Test-ConditionPositive -PrometheusUrl $PrometheusUrl -Query $query) {
            return $false
        }
    }
    return $true
}

function Wait-BaselineRecovery {
    param(
        [string]$PrometheusUrl,
        [string[]]$Queries,
        [int]$TimeoutSec,
        [int]$PollSec,
        [int]$StablePolls
    )

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $stableCount = 0
    while ($sw.Elapsed.TotalSeconds -lt $TimeoutSec) {
        try {
            $clear = Test-DrillBaseline -PrometheusUrl $PrometheusUrl -Queries $Queries
        }
        catch [System.Net.WebException], [System.Net.Http.HttpRequestException], [System.TimeoutException], [System.OperationCanceledException], [System.IO.InvalidDataException] {
            # A failed query cannot establish a clean baseline.
            $clear = $false
        }
        if ($clear) { $stableCount++ } else { $stableCount = 0 }
        if ($sw.Elapsed.TotalSeconds -ge $TimeoutSec) { break }
        if ($stableCount -ge $StablePolls) {
            return [pscustomobject]@{ recovered = $true; waitedSeconds = [math]::Round($sw.Elapsed.TotalSeconds, 2) }
        }
        Start-Sleep -Seconds $PollSec
    }
    return [pscustomobject]@{ recovered = $false; waitedSeconds = [math]::Round($sw.Elapsed.TotalSeconds, 2) }
}

function Get-ScenarioTtd {
    param([object[]]$Scenarios, [string]$Name)

    $rows = @($Scenarios | Where-Object { $_.scenario -eq $Name })
    if ($rows.Count -ne 1 -or $null -eq $rows[0].PSObject.Properties["ttdSeconds"]) { return $null }
    # Week 2 writes -1 for timeout. Casting $null to [double] would fabricate a zero.
    $seconds = $rows[0].ttdSeconds
    if ($seconds -isnot [int] -and $seconds -isnot [long] -and $seconds -isnot [double] -and $seconds -isnot [decimal]) {
        return $null
    }
    if ($seconds -lt 0 -or [double]::IsNaN($seconds) -or [double]::IsInfinity($seconds)) { return $null }
    return [double]$seconds
}

function New-DrillRun {
    param([int]$Run, [object]$Baseline, [object]$Report, [string]$Source)

    $row = [pscustomobject]@{
        run = $Run
        measuredAt = $null
        baselineRecovered = [bool]$Baseline.recovered
        baselineWaitSeconds = [double]$Baseline.waitedSeconds
        latencyTtdSeconds = $null
        errorTtdSeconds = $null
        source = $null
        status = "baseline_timeout"
    }
    if (-not $row.baselineRecovered) { return $row }

    $row.measuredAt = $Report.measuredAt
    $row.source = $Source
    $row.latencyTtdSeconds = Get-ScenarioTtd -Scenarios $Report.scenarios -Name "latency-spike"
    $row.errorTtdSeconds = Get-ScenarioTtd -Scenarios $Report.scenarios -Name "error-spike"
    $row.status = if ($null -ne $row.latencyTtdSeconds -and $null -ne $row.errorTtdSeconds) { "complete" } else { "incomplete" }
    return $row
}

function Get-DrillMetric {
    param([object[]]$Results, [string]$Field)

    $values = @($Results | Where-Object { $_.baselineRecovered -and $null -ne $_.$Field } |
        ForEach-Object { $_.$Field } | Sort-Object)
    $count = $values.Count
    $median = $null
    if ($count -ge 3) {
        $middle = [int][math]::Floor($count / 2)
        $median = if ($count % 2 -eq 1) { $values[$middle] } else { ($values[$middle - 1] + $values[$middle]) / 2.0 }
        $median = [math]::Round($median, 2)
    }
    return [pscustomobject]@{ count = $count; median = $median }
}

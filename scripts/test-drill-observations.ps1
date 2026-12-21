# Offline only: no service, driver, background job or external module.
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "drill-observations.ps1")

$checks = 0
function Assert-Check([bool]$Condition, [string]$Description) {
    if (-not $Condition) { throw "Failed: $Description" }
    $script:checks++
}

$fixture = @{}
function Invoke-RestMethod {
    param([string]$Uri, [string]$Method, [int]$TimeoutSec)

    $query = [System.Uri]::UnescapeDataString(($Uri -split "\?query=", 2)[1])
    if ($query -like 'min(up*') {
        if ($query -notlike '*scrape_samples_scraped*' -or $query -notlike '*timestamp(up*') {
            throw "Missing scrape health or freshness condition."
        }
        $query = "ready"
    }
    $sample = $fixture[$query]
    $items = @()
    if ($null -ne $sample) { $items += [pscustomobject]@{ value = @(1000, $sample) } }
    return [pscustomobject]@{ status = "success"; data = @{ resultType = "vector"; result = $items } }
}

$baselineArgs = @{ PrometheusUrl = "http://fixture.invalid"; Queries = @("latency", "error") }
Assert-Check (-not (Test-DrillBaseline @baselineArgs)) "missing target is not recovery"
$fixture.ready = "0"
Assert-Check (-not (Test-DrillBaseline @baselineArgs)) "down target is not recovery"
$fixture.ready = "1"
Assert-Check (Test-DrillBaseline @baselineArgs) "fresh scrape and empty threshold vectors are a clean baseline"
$fixture.latency = "0.3"
Assert-Check (-not (Test-DrillBaseline @baselineArgs)) "latency breach delays recovery"
$fixture = @{ ready = "1"; error = "0.12" }
Assert-Check (-not (Test-DrillBaseline @baselineArgs)) "error breach delays recovery"
$fixture = @{ ready = "1" }
$ready = Wait-BaselineRecovery @baselineArgs -TimeoutSec 5 -PollSec 1 -StablePolls 1
$timeout = Wait-BaselineRecovery @baselineArgs -TimeoutSec 0 -PollSec 1 -StablePolls 1
Assert-Check ($ready.recovered -and -not $timeout.recovered) "baseline timeout is explicit"

function New-FixtureRun($Run, $Latency, $ErrorSeconds) {
    $report = [pscustomobject]@{
        measuredAt = "fixture"
        scenarios = @(
            [pscustomobject]@{ scenario = "latency-spike"; ttdSeconds = $Latency },
            [pscustomobject]@{ scenario = "error-spike"; ttdSeconds = $ErrorSeconds }
        )
    }
    return New-DrillRun -Run $Run -Baseline $ready -Report $report -Source "run-$Run.json"
}

$skipped = New-DrillRun -Run 1 -Baseline $timeout
Assert-Check ($skipped.status -eq "baseline_timeout" -and $null -eq $skipped.source -and $null -eq $skipped.measuredAt) "skipped runs do not cite stale files"
foreach ($invalid in @(-1, $null, [double]::NaN, [double]::PositiveInfinity, [double]::NegativeInfinity, "0", $false)) {
    $run = New-FixtureRun 1 $invalid 7
    Assert-Check ($run.status -eq "incomplete" -and $null -eq $run.latencyTtdSeconds -and $run.errorTtdSeconds -eq 7) "exclude invalid TTD: $invalid"
}

$missing = [pscustomobject]@{ scenario = "latency-spike" }
$duplicate = [pscustomobject]@{ scenario = "latency-spike"; ttdSeconds = 4 }
Assert-Check ($null -eq (Get-ScenarioTtd -Scenarios @($missing) -Name "latency-spike")) "missing TTD"
Assert-Check ($null -eq (Get-ScenarioTtd -Scenarios @($duplicate, $duplicate) -Name "latency-spike")) "duplicate scenario"

$rows = @(
    $skipped
    New-FixtureRun 2 -1 5
    New-FixtureRun 3 10 20
    New-FixtureRun 4 20 10
)
$latency = Get-DrillMetric -Results $rows -Field "latencyTtdSeconds"
$errors = Get-DrillMetric -Results $rows -Field "errorTtdSeconds"
Assert-Check ($latency.count -eq 2 -and $null -eq $latency.median) "fewer than three valid samples have no median"
Assert-Check ($errors.count -eq 3 -and $errors.median -eq 10) "each metric counts its own valid results"
$rows += New-FixtureRun 5 0 -1
$rows += New-FixtureRun 6 25 -1
$latency = Get-DrillMetric -Results $rows -Field "latencyTtdSeconds"
Assert-Check ($latency.count -eq 4 -and $latency.median -eq 15) "zero is a valid observation; timeout is not"
$none = Get-DrillMetric -Results @($skipped) -Field "latencyTtdSeconds"
Assert-Check ($none.count -eq 0 -and $null -eq $none.median) "no measurements must not become zero or -1"
Write-Host "Passed $checks offline drill checks."

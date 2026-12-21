# Standalone fixture: never start background workers or issue a real HTTP call.
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$driver = Join-Path $PSScriptRoot "run-week2-drill.ps1"

function Invoke-Fixture([string]$Mode) {
    $state = @{
        created = @(); waited = @(); received = @(); removed = @()
        polls = 0; report = $null; launchFailed = $false
    }
    function Start-Job {
        param([scriptblock]$ScriptBlock, [object[]]$ArgumentList)
        if ($fixtureMode -eq "launch-failure" -and $state.created.Count -eq 1) { throw "synthetic launch failure" }
        $timeouts = $ArgumentList[-1]
        if ($timeouts.TimeoutSec -ne 10 -or $timeouts.OperationTimeoutSeconds -ne 10) {
            throw "Worker requests must bound both connection and operation time."
        }
        $handle = [pscustomobject]@{ id = $state.created.Count + 1; duration = $ArgumentList[0] }
        $state.created += $handle
        return $handle
    }
    function Wait-Job([object[]]$Job, [int]$Timeout) {
        if ($Timeout -ne $Job[0].duration + 15) { throw "Missing stage deadline." }
        $state.waited += $Job
        if ($fixtureMode -eq "stuck") { return $Job[0] }
        return $Job
    }
    function Receive-Job([object[]]$Job) { $state.received += $Job }
    function Remove-Job([object[]]$Job, [switch]$Force) {
        if (-not $Force) { throw "Missing forced cleanup." }
        $state.removed += $Job
    }
    function Start-Sleep([int]$Seconds, [int]$Milliseconds) {}
    function Invoke-RestMethod([string]$Uri, [string]$Method, [int]$TimeoutSec, [int]$OperationTimeoutSeconds) {
        $state.polls++
        if ($Method -ne "Get" -or $TimeoutSec -ne 1 -or $OperationTimeoutSeconds -ne 1) { throw "Unexpected query or missing deadline." }
        if ($fixtureMode -eq "offline" -or ($fixtureMode -eq "lost-after-latency" -and $state.polls -eq 2)) {
            throw [System.TimeoutException]::new("synthetic telemetry timeout")
        }
        if ($fixtureMode -eq "late" -and $state.polls -eq 1) { [System.Threading.Thread]::Sleep(1050) }
        $value = if ($fixtureMode -eq "invalid") { "not-a-number" } else { "0.27" }
        $row = [pscustomobject]@{ value = @(1000, $value) }
        return [pscustomobject]@{ status = "success"; data = @{ resultType = "vector"; result = @($row) } }
    }
    function Set-Content {
        param([Parameter(ValueFromPipeline)]$Value, [string]$Path, [string]$Encoding)
        process {
            if ($Path -ne "fixture://result") { throw "Unexpected output path." }
            $state.report = $Value | ConvertFrom-Json
        }
    }

    $fixtureMode = $Mode
    foreach ($name in @("Start-Job", "Wait-Job", "Receive-Job", "Remove-Job", "Invoke-RestMethod", "Set-Content", "Start-Sleep")) {
        if ((Get-Command $name).CommandType -ne "Function") { throw "Missing fixture: $name" }
    }
    try {
        & $driver -BaseUrl "fixture://app" -PrometheusUrl "fixture://metrics" -OutFile "fixture://result" `
            -LatencyConcurrency 2 -ErrorConcurrency 1 -QueryTimeoutSec 1 -PollSec 1 3>$null 6>$null
    }
    catch {
        if ($fixtureMode -ne "launch-failure" -or $_.Exception.Message -ne "synthetic launch failure") { throw }
        $state.launchFailed = $true
    }
    if ($state.created.Count -ne $state.removed.Count) { throw "Leaked fixture jobs: $Mode" }
    for ($i = 0; $i -lt $state.created.Count; $i++) {
        if (-not [object]::ReferenceEquals($state.created[$i], $state.removed[$i])) { throw "Cleaned unrelated job." }
    }
    return $state
}

$pass = Invoke-Fixture "success"
if ($pass.created.Count -ne 3 -or $pass.waited.Count -ne 3 -or $pass.received.Count -ne 3 -or $pass.polls -ne 2) {
    throw "Successful drill did not await both stages."
}
foreach ($stage in $pass.report.scenarios) {
    if ($null -eq $stage.ttdSeconds -or $stage.ttdSeconds -lt 0) { throw "Missing successful detection." }
}
$lost = Invoke-Fixture "offline"
if ($lost.created.Count -ne 2 -or $lost.waited.Count -ne 0 -or $lost.polls -ne 1 -or
    $null -ne $lost.report.scenarios[0].ttdSeconds -or $null -ne $lost.report.scenarios[1].ttdSeconds) {
    throw "Unavailable telemetry should cancel this stage and skip further load."
}
$invalid = Invoke-Fixture "invalid"
if ($invalid.created.Count -ne 2 -or $null -ne $invalid.report.scenarios[0].ttdSeconds) {
    throw "An invalid sample cannot establish detection."
}
$partial = Invoke-Fixture "lost-after-latency"
if ($null -eq $partial.report.scenarios[0].ttdSeconds -or $null -ne $partial.report.scenarios[1].ttdSeconds -or $partial.waited.Count -ne 2) {
    throw "Lost telemetry should preserve the earlier valid detection."
}
$late = Invoke-Fixture "late"
if ($late.report.scenarios[0].ttdSeconds -ne -1 -or $late.waited.Count -ne 1) {
    throw "A late response was counted as a detection."
}
$stuck = Invoke-Fixture "stuck"
if ($stuck.created.Count -ne 2 -or $stuck.received.Count -ne 0 -or $null -ne $stuck.report.scenarios[0].ttdSeconds) {
    throw "A stuck worker must invalidate its stage and stop further load."
}
$failed = Invoke-Fixture "launch-failure"
if (-not $failed.launchFailed -or $failed.created.Count -ne 1 -or $failed.polls -ne 0) {
    throw "Partial worker launch must clean up and propagate the failure."
}
Write-Host "Passed 7 offline worker lifecycle scenarios."

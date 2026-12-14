<# Serial, isolated baseline for files, native UI, and a negative control. #>
[CmdletBinding()]
param([string]$Base)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $PSCommandPath)
if (-not $Base) { $Base = Join-Path $env:TEMP ('desktop-tree-baseline-' + (Get-Date -Format 'yyyyMMdd-HHmmss')) }
$Base = [IO.Path]::GetFullPath($Base)
if (Test-Path -LiteralPath $Base) { throw "基线目录已存在，为避免覆盖而退出：$Base" }
New-Item -ItemType Directory -Path $Base -Force | Out-Null
$counterPath = [string][char]92 + 'Processor(_Total)' + [char]92 + '% Processor Time'
function Get-CpuSamples([int]$Count = 3) {
  try { return @((Get-Counter -Counter $counterPath -SampleInterval 1 -MaxSamples $Count -ErrorAction Stop).CounterSamples | ForEach-Object { [math]::Round($_.CookedValue, 1) }) }
  catch { return @() }
}
$records = [Collections.Generic.List[object]]::new()
foreach ($mode in @('files', 'ui', 'recover', 'rebuild', 'mcp', 'decision', 'profile', 'failure-profile')) {
  $cpuBefore = @(Get-CpuSamples)
  $sw = [Diagnostics.Stopwatch]::StartNew()
  if ($mode -eq 'recover') {
    & pwsh -NoProfile -File (Join-Path $root 'bench/drill_recover.ps1') -Base $Base
  } elseif ($mode -eq 'rebuild') {
    & pwsh -NoProfile -File (Join-Path $root 'bench/drill_rebuild.ps1') -Base $Base
  } elseif ($mode -eq 'mcp') {
    & pwsh -NoProfile -File (Join-Path $root 'bench/mcp_smoke.ps1') -Base $Base
  } elseif ($mode -eq 'decision') {
    & pwsh -NoProfile -File (Join-Path $root 'bench/decision_smoke.ps1') -Base $Base
  } elseif ($mode -eq 'profile') {
    & pwsh -NoProfile -File (Join-Path $root 'bench/profile_mark_use_smoke.ps1') -Base (Join-Path $Base 'profile-governance')
  } elseif ($mode -eq 'failure-profile') {
    & pwsh -NoProfile -File (Join-Path $root 'bench/drive_profile_failure_smoke.ps1') -Base (Join-Path $Base 'drive-profile-failure')
  } else {
    & pwsh -NoProfile -File (Join-Path $root 'bench/drill_drive.ps1') -Mode $mode -Base $Base
  }
  $exitCode = $LASTEXITCODE
  $sw.Stop()
  $reportPath = switch ($mode) { 'mcp' {Join-Path $Base 'mcp-smoke.json'} 'decision' {Join-Path $Base 'decision-smoke.json'} 'profile' {Join-Path $Base 'profile-governance/profile-mark-use-smoke.json'} 'failure-profile' {Join-Path $Base 'drive-profile-failure/drive-profile-failure-smoke.json'} default {Join-Path $Base ("report-$mode.json")} }
  if ($exitCode -ne 0 -or -not (Test-Path -LiteralPath $reportPath)) { throw "$mode 基线执行失败，exit=$exitCode" }
  $state = Get-Content -LiteralPath $reportPath -Raw -Encoding UTF8 | ConvertFrom-Json
  if ($mode -eq 'mcp') {
    if ($state.positive -ne '3/3 independently verified' -or $state.mcpToolEvents -ne 6 -or $state.lostReplyReadback.attempts -ne 1) { throw 'MCP smoke 独立读回失败' }
    $records.Add([pscustomobject]@{mode=$mode;outcome='positive_lost_reply_and_unsafe_rejection';steps=3;passed=3;p_hat=1.0;taskMs=$null;wallMs=$sw.ElapsedMilliseconds;cpuBeforePercent=$cpuBefore;report=$reportPath})
  } elseif ($mode -eq 'decision') {
    if ($state.fixtures -ne 4 -or $state.modelEscalationRecommendations -ne 2 -or -not $state.unknownCodeRejected -or $state.modelWasCalled) { throw 'decision routing smoke readback failed' }
    $records.Add([pscustomobject]@{mode=$mode;outcome='4 policy fixtures, 2 model recommendations, unknown code rejected, no API call';steps=4;passed=4;p_hat=1.0;taskMs=$null;wallMs=$sw.ElapsedMilliseconds;cpuBeforePercent=$cpuBefore;report=$reportPath})
  } elseif ($mode -eq 'profile') {
    if ($state.assertions -ne 22 -or $state.assertionsPassed -ne 22 -or $state.freshExit -ne 0 -or $state.freshVerdict -ne 'FRESH' -or $state.staleExit -ne 3 -or $state.staleVerdict -ne 'STALE' -or $state.rebuildExit -ne 0 -or $state.rebuildSchema -ne 1 -or $state.rebuildUses -ne 5 -or $state.rebuildFailures -ne 0 -or $state.freshAfterRebuildExit -ne 0 -or $state.freshAfterRebuildVerdict -ne 'FRESH' -or $state.backupCount -ne 4 -or $state.distinctBackupNames -ne 4 -or $state.auditLines -ne 4 -or $state.rollbackMarkUseUses -ne 6 -or $state.mergeRollbackFailures -ne 0 -or $state.mergeRollbackQuirks -ne 0 -or $state.parallelWriters -ne 8 -or @($state.parallelExitCodes | Where-Object {$_ -ne 0}).Count -ne 0 -or $state.parallelUses -ne 11 -or $state.parallelFailures -ne 4 -or $state.parallelQuirks -ne 0 -or $state.parallelBackupCount -ne 12 -or $state.parallelDistinctBackupCount -ne 12 -or $state.parallelAuditLines -ne 12 -or $state.windowVisible) { throw 'profile governance smoke readback failed' }
    $records.Add([pscustomobject]@{mode=$mode;outcome='profile_governance_assertions';steps=$state.assertions;passed=$state.assertionsPassed;p_hat=$null;metricKind='assertions_not_task_success_rate';taskMs=$null;wallMs=$sw.ElapsedMilliseconds;cpuBeforePercent=$cpuBefore;report=$reportPath})
  } elseif ($mode -eq 'failure-profile') {
    if ($state.assertions -ne 31 -or $state.assertionsPassed -ne 31 -or $state.failureCode -ne 'LOCATE_NOT_FOUND' -or $state.profileFailuresAfter -ne 6 -or $state.backupFailures -ne 5 -or $state.noProfileStatus -ne 'SKIPPED_NO_PROFILE' -or $state.noProfileCreated -or $state.disabledWritebacks -ne 0 -or $state.disabledProfileFailures -ne 5 -or $state.destroyedWindowStatus -ne 'SKIPPED_NO_LIVE_WINDOW_PROCESS' -or $state.destroyedProfileFailures -ne 5 -or $state.destroyedHwndSurvived -or $state.aggregateSteps -ne 2 -or $state.aggregateFailures -ne 2 -or $state.aggregateWritebacks -ne 1 -or $state.aggregateWritebackCount -ne 2 -or $state.aggregateProfileFailures -ne 7 -or $state.aggregateBackupFailures -ne 5 -or $state.aggregateBackupFiles -ne 2 -or $state.aggregateAuditLines -ne 2 -or $state.aggregateHwndSurvived -or $state.parallelWriters -ne 8 -or @($state.parallelExitCodes | Where-Object {$_ -ne 0}).Count -ne 0 -or $state.parallelProfileFailures -ne 15 -or $state.parallelBackupFiles -ne 10 -or $state.parallelAuditLines -ne 10 -or $state.auditFailureStatus -ne 'WRITE_FAILED' -or $state.auditFailureProfileFailures -ne 15 -or $state.auditFailureAuditLines -ne 10) { throw 'drive failure profile writeback smoke readback failed' }
    $records.Add([pscustomobject]@{mode=$mode;outcome='expected_failure_with_profile_stats_writeback';steps=3;passed=0;p_hat=0.0;taskMs=$state.driveWallMs;wallMs=$sw.ElapsedMilliseconds;cpuBeforePercent=$cpuBefore;failureCode=$state.failureCode;profileWritebackStatus='RECORDED';destroyedWindowStatus=$state.destroyedWindowStatus;aggregateWritebackCount=$state.aggregateWritebackCount;parallelWriters=$state.parallelWriters;parallelProfileFailures=$state.parallelProfileFailures;auditFailureStatus=$state.auditFailureStatus;report=$reportPath})
  } else {
    if ($state.steps -lt 1 -or $state.passed -ne $state.steps -or $state.p_hat -ne 1.0 -or $state.failures.Count -ne 0) { throw "$mode 基线判据失败：$($state.passed)/$($state.steps), p_hat=$($state.p_hat)" }
    $records.Add([pscustomobject]@{ mode=$mode; outcome='positive'; steps=$state.steps; passed=$state.passed; p_hat=$state.p_hat; taskMs=$state.totalMs; wallMs=$sw.ElapsedMilliseconds; cpuBeforePercent=$cpuBefore; report=$reportPath })
  }
}
$cpuBefore = @(Get-CpuSamples)
$sw = [Diagnostics.Stopwatch]::StartNew()
& pwsh -NoProfile -File (Join-Path $root 'bench/run_neg.ps1') -Base $Base
$exitCode = $LASTEXITCODE
$sw.Stop()
$negativePath = Join-Path $Base 'report-neg.json'
if ($exitCode -ne 0 -or -not (Test-Path -LiteralPath $negativePath)) { throw "负向对照执行失败，exit=$exitCode" }
$negative = Get-Content -LiteralPath $negativePath -Raw -Encoding UTF8 | ConvertFrom-Json
$negativeMeasurements=Get-Content -LiteralPath (Join-Path $Base 'negative-suite-summary.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$mainNegativeMeasurement=$negativeMeasurements.measurements|Where-Object label -eq 'negative'|Select-Object -First 1
$negativeFailure = @($negative.failures | Where-Object { $_.id -eq 'n1-ghost' })
if ($negative.steps -ne 1 -or $negative.passed -ne 0 -or $negative.p_hat -ne 0.0 -or $negativeFailure.Count -ne 1 -or $negativeFailure[0].failure.code -ne 'LOCATE_NOT_FOUND' -or $negativeFailure[0].failure.evidence.attempts -ne 3) { throw '负向对照读回判据不符' }
$records.Add([pscustomobject]@{ mode='negative'; outcome='expected_failure'; steps=$negative.steps; passed=$negative.passed; p_hat=$negative.p_hat; taskMs=$negative.totalMs; wallMs=$sw.ElapsedMilliseconds; cpuBeforePercent=$mainNegativeMeasurement.cpuBeforePercent; failureCode=$negativeFailure[0].failure.code; attempts=$negativeFailure[0].failure.evidence.attempts; report=$negativePath })
foreach ($case in @('state-neg','missing-directory','directory-as-file','stale-log','budget')) {
  $path = Join-Path $Base ("report-$case.json")
  $result = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
  $expected = if ($case -eq 'budget') { 'BUDGET_EXCEEDED' } else { 'VERIFY_FAIL' }
  $measurement=$negativeMeasurements.measurements|Where-Object label -eq $case|Select-Object -First 1
  if (($case -eq 'budget' -and ($result.failures.Count -ne 2 -or $result.passed -ne 0 -or $result.p_hat -ne 0 -or -not $result.rows[0].verifiedAfterDeadline)) -or ($case -ne 'budget' -and ($result.failures.Count -ne 1 -or $result.failures[0].failure.code -ne $expected -or $result.p_hat -ge 1))) { throw "附加负向读回不符 $case" }
  $records.Add([pscustomobject]@{mode=$case;outcome='expected_failure';steps=$result.steps;passed=$result.passed;p_hat=$result.p_hat;taskMs=$result.totalMs;wallMs=$measurement.wallMs;cpuBeforePercent=$measurement.cpuBeforePercent;report=$path;failureCode=$expected})
}
$summary = [ordered]@{ schemaVersion=2; timestamp=(Get-Date).ToString('o'); powershell=$PSVersionTable.PSVersion.ToString(); computer=$env:COMPUTERNAME; base=$Base; serial=$true; cpuCounter=$counterPath; runs=@($records); allCriteriaPassed=$true }
$summaryPath = Join-Path $Base 'baseline-summary.json'
$summary | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $summaryPath -Encoding UTF8
$readback = Get-Content -LiteralPath $summaryPath -Raw -Encoding UTF8 | ConvertFrom-Json
if ($readback.schemaVersion -ne 2 -or $readback.runs.Count -ne 14 -or -not $readback.allCriteriaPassed) { throw '汇总文件复读判据不符' }
Write-Output "BASELINE_PASS summary=$summaryPath base=$Base"
foreach ($run in $readback.runs) { Write-Output ("{0}: {1} {2}/{3} p_hat={4} taskMs={5} wallMs={6} CPU={7}" -f $run.mode,$run.outcome,$run.passed,$run.steps,$run.p_hat,$run.taskMs,$run.wallMs,($run.cpuBeforePercent -join ',')) }

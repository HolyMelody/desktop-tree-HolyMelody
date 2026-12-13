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
foreach ($mode in @('files', 'ui', 'recover')) {
  $cpuBefore = @(Get-CpuSamples)
  $sw = [Diagnostics.Stopwatch]::StartNew()
  if ($mode -eq 'recover') {
    & pwsh -NoProfile -File (Join-Path $root 'bench/drill_recover.ps1') -Base $Base
  } else {
    & pwsh -NoProfile -File (Join-Path $root 'bench/drill_drive.ps1') -Mode $mode -Base $Base
  }
  $exitCode = $LASTEXITCODE
  $sw.Stop()
  $reportPath = Join-Path $Base ("report-$mode.json")
  if ($exitCode -ne 0 -or -not (Test-Path -LiteralPath $reportPath)) { throw "$mode 基线执行失败，exit=$exitCode" }
  $state = Get-Content -LiteralPath $reportPath -Raw -Encoding UTF8 | ConvertFrom-Json
  if ($state.steps -lt 1 -or $state.passed -ne $state.steps -or $state.p_hat -ne 1.0 -or $state.failures.Count -ne 0) { throw "$mode 基线判据失败：$($state.passed)/$($state.steps), p_hat=$($state.p_hat)" }
  $records.Add([pscustomobject]@{ mode=$mode; outcome='positive'; steps=$state.steps; passed=$state.passed; p_hat=$state.p_hat; taskMs=$state.totalMs; wallMs=$sw.ElapsedMilliseconds; cpuBeforePercent=$cpuBefore; report=$reportPath })
}
$cpuBefore = @(Get-CpuSamples)
$sw = [Diagnostics.Stopwatch]::StartNew()
& pwsh -NoProfile -File (Join-Path $root 'bench/run_neg.ps1') -Base $Base
$exitCode = $LASTEXITCODE
$sw.Stop()
$negativePath = Join-Path $Base 'report-neg.json'
if ($exitCode -ne 0 -or -not (Test-Path -LiteralPath $negativePath)) { throw "负向对照执行失败，exit=$exitCode" }
$negative = Get-Content -LiteralPath $negativePath -Raw -Encoding UTF8 | ConvertFrom-Json
$negativeFailure = @($negative.failures | Where-Object { $_.id -eq 'n1-ghost' })
if ($negative.steps -ne 1 -or $negative.passed -ne 0 -or $negative.p_hat -ne 0.0 -or $negativeFailure.Count -ne 1 -or $negativeFailure[0].failure.code -ne 'LOCATE_NOT_FOUND' -or $negativeFailure[0].failure.evidence.attempts -ne 3) { throw '负向对照读回判据不符' }
$records.Add([pscustomobject]@{ mode='negative'; outcome='expected_failure'; steps=$negative.steps; passed=$negative.passed; p_hat=$negative.p_hat; taskMs=$negative.totalMs; wallMs=$sw.ElapsedMilliseconds; cpuBeforePercent=$cpuBefore; failureCode=$negativeFailure[0].failure.code; attempts=$negativeFailure[0].failure.evidence.attempts; report=$negativePath })
$summary = [ordered]@{ schemaVersion=1; timestamp=(Get-Date).ToString('o'); powershell=$PSVersionTable.PSVersion.ToString(); computer=$env:COMPUTERNAME; base=$Base; serial=$true; cpuCounter=$counterPath; runs=@($records); allCriteriaPassed=$true }
$summaryPath = Join-Path $Base 'baseline-summary.json'
$summary | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $summaryPath -Encoding UTF8
$readback = Get-Content -LiteralPath $summaryPath -Raw -Encoding UTF8 | ConvertFrom-Json
if ($readback.runs.Count -ne 4 -or -not $readback.allCriteriaPassed) { throw '汇总文件复读判据不符' }
Write-Output "BASELINE_PASS summary=$summaryPath base=$Base"
foreach ($run in $readback.runs) { Write-Output ("{0}: {1} {2}/{3} p_hat={4} taskMs={5} wallMs={6} CPU={7}" -f $run.mode,$run.outcome,$run.passed,$run.steps,$run.p_hat,$run.taskMs,$run.wallMs,($run.cpuBeforePercent -join ',')) }
